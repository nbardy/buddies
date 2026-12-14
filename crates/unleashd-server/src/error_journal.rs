//! The durable error journal behind `GET /api/diagnostics/errors`. Port of
//! `observability/error-journal.ts`: occurrences and acknowledgements are appended as JSONL
//! (`<data>/observability/errors.jsonl`, mode 0600, rotated at 5 MiB, four rotated files kept)
//! and folded into one group per fingerprint. The file format and group fields are the Node
//! journal's, so `pnpm errors:list` (tools/error-log.ts) and existing journals keep working.
//!
//! Fix-guard (2026-12-14): the first Rust port kept `{source, acknowledged, details}` groups in a
//! HashMap, so every restart lost them and `errors:list` read other field names. Guard: `tests`.

use crate::error::{ApiError, ApiResult};
use regex::Regex;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::LazyLock;

const MAX_BYTES: u64 = 5 * 1024 * 1024;
const MAX_ROTATED_FILES: usize = 4;
const MAX_MESSAGE_CHARACTERS: usize = 8_000;
const MAX_STACK_CHARACTERS: usize = 16_000;
const MAX_NOTE_CHARACTERS: usize = 2_000;
const MAX_QUERY_LIMIT: usize = 1_000;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Severity {
    Error,
    Warn,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Status {
    Unresolved,
    Acknowledged,
}

/// What `?status=` asks for; anything unrecognised is `Unresolved`, as before.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StatusFilter {
    Unresolved,
    Acknowledged,
    All,
}

impl StatusFilter {
    pub fn parse(value: Option<&str>) -> Self {
        match value {
            Some("all") => Self::All,
            Some("acknowledged") => Self::Acknowledged,
            _ => Self::Unresolved,
        }
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Context {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub conversation_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub attempt_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub provider_session_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub origin: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub route: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ErrorGroup {
    pub fingerprint: String,
    pub severity: Severity,
    pub component: String,
    pub message: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub stack: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub context: Option<Context>,
    pub first_seen_at: String,
    pub last_seen_at: String,
    pub count: u64,
    pub status: Status,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub acknowledged_at: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub acknowledgement_note: Option<String>,
}

/// One JSONL line. `schemaVersion` 1 only: an unknown version is skipped, never guessed at.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", rename_all_fields = "camelCase")]
enum Event {
    ErrorOccurrence {
        schema_version: u8,
        event_id: String,
        timestamp: String,
        server_boot_id: String,
        fingerprint: String,
        severity: Severity,
        component: String,
        message: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        stack: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        context: Option<Context>,
    },
    ErrorAcknowledged {
        schema_version: u8,
        event_id: String,
        timestamp: String,
        server_boot_id: String,
        fingerprint: String,
        note: String,
    },
}

pub struct ErrorJournal {
    /// `None`: nothing is persisted (a test store that wants only the grouping).
    file: Option<PathBuf>,
    boot_id: String,
    groups: HashMap<String, ErrorGroup>,
}

impl ErrorJournal {
    /// Open `<directory>/errors.jsonl` and fold it, and its rotated files, oldest first. An
    /// unreadable file or an unparseable line is skipped: the journal is diagnostics.
    pub fn open(directory: &Path, boot_id: &str) -> Self {
        let file = directory.join("errors.jsonl");
        let mut journal = Self { file: Some(file.clone()), boot_id: boot_id.to_string(), groups: HashMap::new() };
        if let Err(error) = std::fs::create_dir_all(directory) {
            tracing::warn!(%error, "error journal directory could not be created");
        }
        for path in journal.files_oldest_first() {
            let Ok(content) = std::fs::read_to_string(&path) else { continue };
            for event in content.lines().filter_map(|line| serde_json::from_str::<Event>(line).ok()) {
                journal.apply(&event);
            }
        }
        journal
    }

    pub fn boot_id(&self) -> &str {
        &self.boot_id
    }

    fn files_oldest_first(&self) -> Vec<PathBuf> {
        let Some(file) = &self.file else { return Vec::new() };
        let rotated = (1..=MAX_ROTATED_FILES).rev().map(|n| PathBuf::from(format!("{}.{n}", file.display())));
        rotated.chain([file.clone()]).collect()
    }

    /// Record one occurrence. `component` defaults to the message's leading `[tag]`.
    pub fn capture(
        &mut self,
        severity: Severity,
        component: Option<&str>,
        message: &str,
        stack: Option<&str>,
        context: Option<Context>,
    ) -> ApiResult<ErrorGroup> {
        let message = redact_and_bound(message, MAX_MESSAGE_CHARACTERS);
        if message.is_empty() {
            return Err(ApiError::bad_request("Error journal message is required"));
        }
        let stack = stack.map(|s| redact_and_bound(s, MAX_STACK_CHARACTERS)).filter(|s| !s.is_empty());
        let component = normalize_component(component.map_or_else(|| infer_component(&message), str::to_string).as_str());
        let fingerprint = fingerprint_error(&component, &message, stack.as_deref());
        let event = Event::ErrorOccurrence {
            schema_version: 1,
            event_id: uuid::Uuid::new_v4().to_string(),
            timestamp: now(),
            server_boot_id: self.boot_id.clone(),
            fingerprint: fingerprint.clone(),
            severity,
            component,
            message,
            stack,
            context: context.and_then(normalize_context),
        };
        self.append(&event)?;
        Ok(self.groups[&fingerprint].clone())
    }

    /// Groups matching the filter, newest first.
    pub fn query(&self, status: StatusFilter, since: Option<&str>, limit: usize) -> Vec<ErrorGroup> {
        let mut found: Vec<&ErrorGroup> = self
            .groups
            .values()
            .filter(|g| match status {
                StatusFilter::All => true,
                StatusFilter::Acknowledged => g.status == Status::Acknowledged,
                StatusFilter::Unresolved => g.status == Status::Unresolved,
            })
            .filter(|g| since.is_none_or(|s| g.last_seen_at.as_str() >= s))
            .collect();
        found.sort_by(|a, b| b.last_seen_at.cmp(&a.last_seen_at).then_with(|| b.fingerprint.cmp(&a.fingerprint)));
        found.into_iter().take(limit.clamp(1, MAX_QUERY_LIMIT)).cloned().collect()
    }

    pub fn acknowledge(&mut self, fingerprint: &str, note: &str) -> ApiResult<ErrorGroup> {
        if !self.groups.contains_key(fingerprint) {
            return Err(ApiError::not_found(format!("Error group not found: {fingerprint}")));
        }
        let note = redact_and_bound(note, MAX_NOTE_CHARACTERS);
        if note.is_empty() {
            return Err(ApiError::bad_request("Acknowledgement note is required"));
        }
        let event = Event::ErrorAcknowledged {
            schema_version: 1,
            event_id: uuid::Uuid::new_v4().to_string(),
            timestamp: now(),
            server_boot_id: self.boot_id.clone(),
            fingerprint: fingerprint.to_string(),
            note,
        };
        self.append(&event)?;
        Ok(self.groups[fingerprint].clone())
    }

    /// Persist first, then fold: a failed write leaves the groups as the file will replay them.
    fn append(&mut self, event: &Event) -> ApiResult<()> {
        if let Some(file) = self.file.clone() {
            let line = format!("{}\n", serde_json::to_string(event)?);
            self.write_line(&file, &line)?;
        }
        self.apply(event);
        Ok(())
    }

    fn write_line(&self, file: &Path, line: &str) -> std::io::Result<()> {
        use std::os::unix::fs::OpenOptionsExt;
        let size = std::fs::metadata(file).map_or(0, |m| m.len());
        if size > 0 && size + line.len() as u64 > MAX_BYTES {
            self.rotate(file)?;
        }
        let mut handle = std::fs::OpenOptions::new().create(true).read(true).append(true).mode(0o600).open(file)?;
        // A crash mid-write can leave an unterminated last line: end it, so this one parses.
        if handle.metadata()?.len() > 0 {
            let mut last = [0u8; 1];
            let mut reader = std::fs::File::open(file)?;
            std::io::Seek::seek(&mut reader, std::io::SeekFrom::End(-1))?;
            reader.read_exact(&mut last)?;
            if last[0] != b'\n' {
                handle.write_all(b"\n")?;
            }
        }
        handle.write_all(line.as_bytes())
    }

    fn rotate(&self, file: &Path) -> std::io::Result<()> {
        let numbered = |n: usize| PathBuf::from(format!("{}.{n}", file.display()));
        match std::fs::remove_file(numbered(MAX_ROTATED_FILES)) {
            Err(e) if e.kind() != std::io::ErrorKind::NotFound => return Err(e),
            _ => {}
        }
        for n in (1..MAX_ROTATED_FILES).rev() {
            match std::fs::rename(numbered(n), numbered(n + 1)) {
                Err(e) if e.kind() != std::io::ErrorKind::NotFound => return Err(e),
                _ => {}
            }
        }
        std::fs::rename(file, numbered(1))
    }

    fn apply(&mut self, event: &Event) {
        match event {
            Event::ErrorAcknowledged { schema_version: 1, timestamp, fingerprint, note, .. } => {
                if let Some(group) = self.groups.get_mut(fingerprint) {
                    group.status = Status::Acknowledged;
                    group.acknowledged_at = Some(timestamp.clone());
                    group.acknowledgement_note = Some(note.clone());
                }
            }
            Event::ErrorOccurrence { schema_version: 1, timestamp, fingerprint, severity, component, message, stack, context, .. } => {
                match self.groups.get_mut(fingerprint) {
                    None => {
                        self.groups.insert(
                            fingerprint.clone(),
                            ErrorGroup {
                                fingerprint: fingerprint.clone(),
                                severity: *severity,
                                component: component.clone(),
                                message: message.clone(),
                                stack: stack.clone(),
                                context: context.clone(),
                                first_seen_at: timestamp.clone(),
                                last_seen_at: timestamp.clone(),
                                count: 1,
                                status: Status::Unresolved,
                                acknowledged_at: None,
                                acknowledgement_note: None,
                            },
                        );
                    }
                    Some(group) => {
                        group.severity = if group.severity == Severity::Error { Severity::Error } else { *severity };
                        group.message = message.clone();
                        group.stack = stack.clone().or(group.stack.take());
                        group.context = context.clone().or(group.context.take());
                        group.last_seen_at = timestamp.clone();
                        group.count += 1;
                        // A later occurrence reopens an acknowledged group.
                        group.status = Status::Unresolved;
                        group.acknowledged_at = None;
                        group.acknowledgement_note = None;
                    }
                }
            }
            // An unknown schema version is skipped, never guessed at.
            _ => {}
        }
    }
}

fn now() -> String {
    chrono::Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Millis, true)
}

fn regex(pattern: &str) -> Regex {
    Regex::new(pattern).expect("a fixed pattern")
}

/// Bearer credentials and token/secret/password/authorization/api-key assignments never reach disk.
pub fn redact_and_bound(value: &str, maximum: usize) -> String {
    static BEARER: LazyLock<Regex> = LazyLock::new(|| regex(r"(?i)\bBearer\s+[^\s,;]+"));
    static ASSIGNED: LazyLock<Regex> =
        LazyLock::new(|| regex(r"(?i)\b(token|secret|password|authorization|api[-_]?key)(\s*[=:]\s*)[^\s,;]+"));
    static QUERY: LazyLock<Regex> = LazyLock::new(|| regex(r"(?i)([?&](?:token|secret|password|key)=)[^&#\s]+"));
    let redacted = BEARER.replace_all(value, "Bearer [REDACTED]");
    let redacted = ASSIGNED.replace_all(&redacted, "${1}${2}[REDACTED]");
    let redacted = QUERY.replace_all(&redacted, "${1}[REDACTED]");
    let redacted = redacted.trim();
    if redacted.chars().count() <= maximum {
        return redacted.to_string();
    }
    let kept: String = redacted.chars().take(maximum.saturating_sub(32)).collect();
    format!("{kept}\n… [truncated by error journal]")
}

// Pattern: fix-guards (docs/patterns.md#fix-guards)
// Run ids in component names split identical capacity failures into seven live groups, so volatile
// ids, numbers and positions are normalized before hashing. Guard: `volatile_text_shares_a_group`.
fn fingerprint_error(component: &str, message: &str, stack: Option<&str>) -> String {
    let top_frame =
        stack.and_then(|s| s.lines().find(|line| line.trim_start().starts_with("at ") && !line.contains("error-journal"))).unwrap_or("");
    let normalized = [component, message, top_frame].map(normalize_volatile_text).join("\n").to_lowercase();
    let digest = Sha256::digest(normalized.as_bytes());
    digest.iter().take(12).map(|b| format!("{b:02x}")).collect()
}

fn normalize_volatile_text(value: &str) -> String {
    static UUID: LazyLock<Regex> = LazyLock::new(|| regex(r"(?i)[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}"));
    static LONG_ID: LazyLock<Regex> = LazyLock::new(|| regex(r"(?i)(?-u:\b)(?:0x)?[0-9a-f]{16,}(?-u:\b)"));
    static POSITION: LazyLock<Regex> = LazyLock::new(|| regex(r":\d+:\d+\)?"));
    static NUMBER: LazyLock<Regex> = LazyLock::new(|| regex(r"(?i)(?-u:\b)\d+(?:\.\d+)?(?:ms|s|bytes)?(?-u:\b)"));
    static SPACE: LazyLock<Regex> = LazyLock::new(|| regex(r"\s+"));
    let value = UUID.replace_all(value, "<uuid>");
    let value = LONG_ID.replace_all(&value, "<id>");
    let value = POSITION.replace_all(&value, ":<line>:<column>");
    let value = NUMBER.replace_all(&value, "<number>");
    SPACE.replace_all(&value, " ").trim().to_string()
}

/// `[tag] …` names its component; a bare uuid tag is a conversation runtime.
fn infer_component(message: &str) -> String {
    static TAG: LazyLock<Regex> = LazyLock::new(|| regex(r"^\[([^\]]+)\]"));
    static UUID_TAG: LazyLock<Regex> = LazyLock::new(|| regex(r"(?i)^[0-9a-f-]{36}$"));
    match TAG.captures(message).map(|c| c[1].to_string()) {
        Some(tag) if UUID_TAG.is_match(&tag) => "conversation-runtime".into(),
        Some(tag) => tag,
        None => "server".into(),
    }
}

fn normalize_component(value: &str) -> String {
    static OTHER: LazyLock<Regex> = LazyLock::new(|| regex(r"[^a-z0-9_.-]+"));
    let lowered = value.trim().to_lowercase();
    let replaced = OTHER.replace_all(&lowered, "-");
    let bounded: String = replaced.chars().take(80).collect();
    if bounded.is_empty() { "server".into() } else { bounded }
}

fn normalize_context(context: Context) -> Option<Context> {
    let bound = |v: Option<String>, max| v.map(|s| redact_and_bound(&s, max)).filter(|s| !s.is_empty());
    let normalized = Context {
        conversation_id: bound(context.conversation_id, 200),
        attempt_id: bound(context.attempt_id, 200),
        provider_session_id: bound(context.provider_session_id, 200),
        origin: bound(context.origin, 200),
        route: bound(context.route, 500),
    };
    (normalized != Context::default()).then_some(normalized)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn open(dir: &tempfile::TempDir) -> ErrorJournal {
        ErrorJournal::open(&dir.path().join("observability"), "boot-1")
    }

    #[test]
    fn volatile_text_shares_a_group_and_credentials_never_reach_disk() {
        let dir = tempfile::tempdir().unwrap();
        let mut journal = open(&dir);
        let first = journal
            .capture(Severity::Error, None, "[run-1] capacity 429 after 30s for 0a1b2c3d-0000-4000-8000-000000000001", None, None)
            .unwrap();
        let second = journal
            .capture(Severity::Error, None, "[run-2] capacity 500 after 45s for 0a1b2c3d-0000-4000-8000-000000000002", None, None)
            .unwrap();
        assert_eq!(first.component, "run-1");
        assert_eq!((first.fingerprint.clone(), second.count), (second.fingerprint, 2), "run ids and numbers normalize to one group");
        let a = journal
            .capture(Severity::Warn, Some("client.browser-error"), "boom at 12ms id 0a1b2c3d-0000-4000-8000-000000000001", None, None)
            .unwrap();
        let b = journal
            .capture(Severity::Warn, Some("client.browser-error"), "boom at 99ms id 0a1b2c3d-0000-4000-8000-000000000002", None, None)
            .unwrap();
        assert_eq!((a.fingerprint.clone(), b.count), (b.fingerprint, 2));
        journal.capture(Severity::Error, Some("x"), "failed with Bearer abc123 and token=hunter2 at /a?key=zzz", None, None).unwrap();
        let on_disk = std::fs::read_to_string(dir.path().join("observability/errors.jsonl")).unwrap();
        assert!(!on_disk.contains("abc123") && !on_disk.contains("hunter2") && !on_disk.contains("zzz"));
        assert!(on_disk.contains(r#""schemaVersion":1"#) && on_disk.contains(r#""kind":"error_occurrence""#));
    }

    #[test]
    fn groups_and_acknowledgements_survive_a_restart_and_a_repeat_reopens() {
        let dir = tempfile::tempdir().unwrap();
        let fingerprint = {
            let mut journal = open(&dir);
            let group = journal
                .capture(
                    Severity::Error,
                    Some("client.react-boundary"),
                    "render failed",
                    Some("Error\n    at f (a.js:1:2)"),
                    Some(Context { origin: Some("client".into()), route: Some("/chat".into()), ..Context::default() }),
                )
                .unwrap();
            journal.acknowledge(&group.fingerprint, "fixed in abc").unwrap();
            group.fingerprint
        };
        let mut journal = open(&dir);
        let group = journal.query(StatusFilter::All, None, 100).remove(0);
        assert_eq!((group.status, group.acknowledgement_note.as_deref(), group.count), (Status::Acknowledged, Some("fixed in abc"), 1));
        assert!(journal.query(StatusFilter::Unresolved, None, 100).is_empty());
        let wire = serde_json::to_value(&group).unwrap();
        assert_eq!(
            (wire["component"].clone(), wire["context"]["route"].clone(), wire["status"].clone()),
            ("client.react-boundary".into(), "/chat".into(), "acknowledged".into())
        );
        assert!(wire["stack"].as_str().unwrap().contains("a.js"), "the old ErrorGroup fields");
        journal.capture(Severity::Error, Some("client.react-boundary"), "render failed", Some("Error\n    at f (a.js:9:9)"), None).unwrap();
        let reopened = journal.query(StatusFilter::Unresolved, None, 100);
        assert_eq!((reopened.len(), reopened[0].count, reopened[0].fingerprint.as_str()), (1, 2, fingerprint.as_str()));
        assert!(reopened[0].acknowledged_at.is_none());
    }

    #[test]
    fn acknowledging_an_unknown_group_or_with_a_blank_note_is_refused() {
        let dir = tempfile::tempdir().unwrap();
        let mut journal = open(&dir);
        assert!(matches!(journal.acknowledge("nope", "n"), Err(ApiError::NotFound(_))));
        let group = journal.capture(Severity::Error, None, "m", None, None).unwrap();
        assert!(matches!(journal.acknowledge(&group.fingerprint, "  "), Err(ApiError::BadRequest(_))));
    }

    #[test]
    fn a_torn_last_line_and_an_unknown_schema_do_not_poison_the_replay() {
        let dir = tempfile::tempdir().unwrap();
        let directory = dir.path().join("observability");
        std::fs::create_dir_all(&directory).unwrap();
        let valid = r#"{"schemaVersion":1,"kind":"error_occurrence","eventId":"e","timestamp":"2026-01-01T00:00:00.000Z","serverBootId":"b","fingerprint":"f1","severity":"error","component":"c","message":"m"}"#;
        let future = valid.replace(r#""schemaVersion":1"#, r#""schemaVersion":2"#).replace("f1", "f2");
        std::fs::write(directory.join("errors.jsonl"), format!("{valid}\n{future}\n{{\"schemaVersion\":1,\"kind\":\"err")).unwrap();
        let mut journal = ErrorJournal::open(&directory, "b2");
        assert_eq!(journal.query(StatusFilter::All, None, 10).len(), 1);
        journal.capture(Severity::Error, None, "after the tear", None, None).unwrap();
        assert_eq!(ErrorJournal::open(&directory, "b3").query(StatusFilter::All, None, 10).len(), 2, "the torn line was ended, not merged");
    }
}
