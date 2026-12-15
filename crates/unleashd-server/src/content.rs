//! Transcript bodies: the typed `MessageBody` the client pages and the live tool frames, decoded
//! once on the server. Port of `server/src/ingest/content.ts`, `shared/src/legacy-content.ts`
//! and the receipt parsers of `shared/src/buddy.ts`.
//!
//! The client parses every page with a strict zod schema and one invalid part rejects the whole
//! page, so the chat cannot open. Every non-text part is therefore deserialized into a typed
//! struct that mirrors its zod schema and re-serialized from it; anything that does not fit
//! falls back to a plain tool part or is dropped, never sent as-is.

// Pattern: parse-dont-validate (docs/patterns.md#parse-dont-validate)

use regex::Regex;
use serde::de::Error as _;
use serde::{Deserialize, Deserializer, Serialize};
use serde_json::{Value, json};
use std::sync::LazyLock;
use unleashd_ingest::model::{Message, Provider, Role};

/// A string zod's `.min(1)` accepts.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(transparent)]
struct NonEmpty(String);

impl<'de> Deserialize<'de> for NonEmpty {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let value = String::deserialize(deserializer)?;
        match value.is_empty() {
            true => Err(D::Error::custom("empty string")),
            false => Ok(Self(value)),
        }
    }
}

// ── AskUserQuestionSchema (shared/src/content-schema.ts) ──

#[derive(Debug, Clone, Serialize, Deserialize)]
struct AskUserQuestion {
    questions: Vec<Question>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Question {
    question: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    header: Option<String>,
    options: Vec<QuestionOption>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    multi_select: Option<bool>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct QuestionOption {
    label: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    description: Option<String>,
}

// ── Buddy receipts (shared/src/buddy.ts, shared/src/buddy-team.ts) ──
// Field names are the schemas' own: snake_case Buddy rows, camelCase envelopes.

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct BuddyWorkerThread {
    parent_run_id: NonEmpty,
    request_id: NonEmpty,
    label: NonEmpty,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct BuddySummary {
    id: NonEmpty,
    project_id: NonEmpty,
    slug: NonEmpty,
    name: NonEmpty,
    role: NonEmpty,
    status: NonEmpty,
    provider: Option<Provider>,
    model: Option<NonEmpty>,
    reasoning_effort: Option<NonEmpty>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct BuddyWorkspaceSummary {
    id: NonEmpty,
    slug: NonEmpty,
    name: NonEmpty,
    root_path: NonEmpty,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    assignment_role: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct BuddyBuilderProject {
    id: NonEmpty,
    buddy_id: NonEmpty,
    workspace_id: NonEmpty,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    parent_project_id: Option<NonEmpty>,
    title: NonEmpty,
    objective: Option<String>,
    definition_of_done: NonEmpty,
    status: NonEmpty,
    blocked_reason: Option<String>,
    next_action: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
enum BuddyEmployment {
    TopLevel,
    DirectReport {
        #[serde(rename = "managerId")]
        manager_id: String,
    },
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct BuddyTeamMember {
    id: String,
    name: String,
    role: String,
    status: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct BuddyHiring {
    quota: u64,
    held: u64,
    available: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct BuddyTeamState {
    employment: BuddyEmployment,
    manager: Option<BuddyTeamMember>,
    team: Vec<BuddyTeamMember>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    hiring: Option<BuddyHiring>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct BuddyRelationship {
    id: String,
    from_buddy_id: String,
    to_buddy_id: String,
    kind: String,
}

fn default_creation_key() -> NonEmpty {
    NonEmpty("default".into())
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct BuddyBuilderResult {
    conversation_id: NonEmpty,
    #[serde(default = "default_creation_key")]
    creation_key: NonEmpty,
    buddy: BuddySummary,
    home_workspace: BuddyWorkspaceSummary,
    workspaces: Vec<BuddyWorkspaceSummary>,
    #[serde(default)]
    follow_up_questions: Vec<NonEmpty>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    team_state: Option<BuddyTeamState>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    projects: Option<Vec<BuddyBuilderProject>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    relationships: Option<Vec<BuddyRelationship>>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "action", rename_all = "snake_case")]
enum BuddyBuilderEvent {
    Created { result: BuddyBuilderResult },
    Updated { result: BuddyBuilderResult, revision: u64 },
    WorkCreated { result: BuddyBuilderResult, project: BuddyBuilderProject },
}

fn parse<T: for<'de> Deserialize<'de>>(value: &Value) -> Option<T> {
    T::deserialize(value).ok()
}

/// JavaScript truthiness of an object field (`record.isError || …`).
fn truthy(value: Option<&Value>) -> bool {
    match value {
        None | Some(Value::Null) => false,
        Some(Value::Bool(b)) => *b,
        Some(Value::Number(n)) => n.as_f64().is_some_and(|f| f != 0.0),
        Some(Value::String(s)) => !s.is_empty(),
        Some(Value::Array(_) | Value::Object(_)) => true,
    }
}

fn failed_result(record: &serde_json::Map<String, Value>) -> bool {
    ["isError", "is_error", "error"].iter().any(|key| truthy(record.get(*key)))
}

/// `parseBuddyWorkerToolResult`: every launch receipt in a tool result, by request id.
fn worker_threads(output: &Value) -> Vec<BuddyWorkerThread> {
    fn visit(value: &Value, depth: u32, threads: &mut Vec<BuddyWorkerThread>) {
        if depth > 10 {
            return;
        }
        match value {
            Value::String(text) => {
                if let Ok(parsed) = serde_json::from_str::<Value>(text) {
                    visit(&parsed, depth + 1, threads);
                }
            }
            Value::Array(items) => items.iter().for_each(|item| visit(item, depth + 1, threads)),
            Value::Object(record) => {
                if failed_result(record) || truthy(record.get("preview")) {
                    return;
                }
                if let Some(thread) = record.get("buddyWorkerThread").and_then(parse::<BuddyWorkerThread>) {
                    // A Map keyed by request id: a repeat replaces the value in place.
                    match threads.iter_mut().find(|t| t.request_id == thread.request_id) {
                        Some(slot) => *slot = thread,
                        None => threads.push(thread),
                    }
                }
                for key in ["structuredContent", "content", "text", "result", "data"] {
                    if let Some(nested) = record.get(key) {
                        visit(nested, depth + 1, threads);
                    }
                }
            }
            _ => {}
        }
    }
    let mut threads = Vec::new();
    visit(output, 0, &mut threads);
    threads
}

/// The ids of the expeditions a tool result proposed (`{buddyExpedition: {id}}`, the `expedition`
/// tool's receipt): the owner's chip in the Buddy's transcript, the way a launch is a worker card.
fn expedition_ids(output: &Value) -> Vec<String> {
    fn visit(value: &Value, depth: u32, ids: &mut Vec<String>) {
        if depth > 10 {
            return;
        }
        match value {
            Value::String(text) => {
                if let Ok(parsed) = serde_json::from_str::<Value>(text) {
                    visit(&parsed, depth + 1, ids);
                }
            }
            Value::Array(items) => items.iter().for_each(|item| visit(item, depth + 1, ids)),
            Value::Object(record) => {
                if failed_result(record) || truthy(record.get("preview")) {
                    return;
                }
                if let Some(id) = record.get("buddyExpedition").and_then(|e| e["id"].as_str()).filter(|id| !id.is_empty()) {
                    if !ids.iter().any(|seen| seen == id) {
                        ids.push(id.to_string());
                    }
                }
                for key in ["structuredContent", "content", "text", "result", "data"] {
                    if let Some(nested) = record.get(key) {
                        visit(nested, depth + 1, ids);
                    }
                }
            }
            _ => {}
        }
    }
    let mut ids = Vec::new();
    visit(output, 0, &mut ids);
    ids
}

/// `parseBuddyBuilderToolResult`: unwrap provider/MCP envelopes; a failed tool is never a card.
fn builder_event(value: &Value, depth: u32) -> Option<BuddyBuilderEvent> {
    if depth > 6 {
        return None;
    }
    match value {
        Value::String(text) => builder_event(&serde_json::from_str(text).ok()?, depth + 1),
        Value::Array(items) => items.iter().find_map(|item| builder_event(item, depth + 1)),
        Value::Object(record) => {
            if failed_result(record) {
                return None;
            }
            if let Some(event) = record.get("buddyBuilderEvent") {
                return parse(event);
            }
            // Creation results from older Builder transcripts already contain this projection.
            if let Some(result) = parse::<BuddyBuilderResult>(value) {
                return Some(BuddyBuilderEvent::Created { result });
            }
            ["structuredContent", "content", "text", "result"]
                .iter()
                .find_map(|key| record.get(*key).and_then(|nested| builder_event(nested, depth + 1)))
        }
        _ => None,
    }
}

/// `receiptParts`: the cards a Buddy tool result carries (a stored `raw_result` part).
fn receipt_parts(output: &Value) -> Vec<Value> {
    let threads = worker_threads(output);
    if !threads.is_empty() {
        return threads.into_iter().map(|thread| json!({ "t": "buddy_worker_thread", "thread": thread })).collect();
    }
    let expeditions = expedition_ids(output);
    if !expeditions.is_empty() {
        return expeditions.into_iter().map(|id| json!({ "t": "expedition", "id": id })).collect();
    }
    builder_event(output, 0).map(|event| json!({ "t": "buddy_builder_result", "event": event })).into_iter().collect()
}

/// `toolContentPart` with the AskUserQuestion classification of the live runner and of
/// `nativeBody`: a question whose input does not fit `AskUserQuestionSchema` stays a tool part.
pub fn tool_part(name: &str, input: Option<&Value>, status: Option<&str>) -> Value {
    if name == "AskUserQuestion"
        && let Some(question) = input.and_then(parse::<AskUserQuestion>)
    {
        return json!({ "t": "question", "question": question });
    }
    let mut part = json!({ "t": "tool", "name": name });
    if let Some(input) = input {
        part["input"] = input.clone();
    }
    if let Some(status) = status {
        part["status"] = json!(status);
    }
    part
}

/// Text parts collapse to a text body; no part is an empty text body (`MessageBodySchema`
/// rejects an empty `parts`).
fn body(parts: Vec<Value>) -> Value {
    if parts.is_empty() {
        return json!({ "t": "text", "text": "" });
    }
    if parts.iter().all(|p| p["t"] == "text") {
        let text: String = parts.iter().filter_map(|p| p["text"].as_str()).collect();
        return json!({ "t": "text", "text": text });
    }
    json!({ "t": "parts", "parts": parts })
}

/// `nativeBody`: the stored `parts_json` of the ingest crate.
fn native_body(parts_json: &str, content: &str) -> Value {
    let Ok(Value::Array(raw)) = serde_json::from_str::<Value>(parts_json) else { return legacy_body(content) };
    let mut parts = Vec::new();
    for part in &raw {
        match (part["t"].as_str(), part["name"].as_str()) {
            (Some("text"), _) => {
                if let Some(text) = part["text"].as_str() {
                    parts.push(json!({ "t": "text", "text": text }));
                }
            }
            (Some("tool"), Some(name)) => parts.push(tool_part(name, part.get("input"), part["status"].as_str())),
            (Some("raw_result"), _) => parts.extend(receipt_parts(&part["output"])),
            _ => {}
        }
    }
    body(parts)
}

/// A message's body (`toMessage` in the old server/src/ingest/history.ts).
pub fn body_of(message: &Message) -> Value {
    match (&message.parts_json, &message.tool_call) {
        (Some(parts), _) => native_body(parts, &message.content),
        (None, Some(call)) => {
            let input = call.input.as_deref().map(|i| serde_json::from_str(i).unwrap_or_else(|_| json!(i)));
            json!({ "t": "parts", "parts": [tool_part(&call.name, input.as_ref(), None)] })
        }
        (None, None) if message.role == Role::Assistant => legacy_body(&message.content),
        (None, None) => json!({ "t": "text", "text": message.content }),
    }
}

// ── Historical marker and emoji transcripts (shared/src/legacy-content.ts) ──

// `R`: a line ends at `\r` too, as a JavaScript multiline `^`/`$` does.
static MARKER: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(concat!(
        r"(?msR)(?:^[ \t]*🔧[ \t]+mcp_tool[ \t]*\r?\n\s*)?",
        r"<!--\s*(ask_user_question|buddy_builder_result|buddy_worker_thread|buddy_team_configuration)\s*:(.*?)\s*-->",
        r"|<!-- unleashd:buddy-review-result -->.*?<!-- /unleashd:buddy-review-result -->",
    ))
    .expect("valid regex")
});
static TOOL_LINE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?mR)^(?:📖|✍️|✏️|⚡|💻|📂|🔍|🌐|📓|📝|🔧|▶️|📦|🔀|📁|🔒|🗑️|❌)[ \t]+(\S+)(?:[ \t]+([^\n]*))?$").expect("valid regex")
});
// JavaScript's `.` stops at every line terminator, so a `\r`-ended line is no fence there.
static FENCE: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"^ {0,3}(`{3,}|~{3,})([^\r\n\u{2028}\u{2029}]*)$").expect("valid regex"));

/// Byte ranges of fenced code blocks, fence lines included.
fn fenced_ranges(content: &str) -> Vec<(usize, usize)> {
    let mut ranges = Vec::new();
    let mut fence: Option<(u8, usize)> = None;
    let mut offset = 0;
    for line in content.split('\n') {
        let was_fenced = fence.is_some();
        if let Some(marker) = FENCE.captures(line) {
            let (run, rest) = (&marker[1], &marker[2]);
            match fence {
                None => fence = Some((run.as_bytes()[0], run.len())),
                Some((ch, len)) if run.as_bytes()[0] == ch && run.len() >= len && rest.trim().is_empty() => fence = None,
                Some(_) => {}
            }
        }
        if was_fenced || fence.is_some() {
            ranges.push((offset, offset + line.len() + 1));
        }
        offset += line.len() + 1;
    }
    ranges
}

/// `decodeURIComponent`; `None` where JavaScript throws.
fn decode_uri_component(text: &str) -> Option<String> {
    let bytes = text.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' {
            let hex = bytes.get(i + 1..i + 3).filter(|h| h.iter().all(u8::is_ascii_hexdigit))?;
            out.push(u8::from_str_radix(std::str::from_utf8(hex).ok()?, 16).ok()?);
            i += 3;
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    String::from_utf8(out).ok()
}

/// A malformed historical marker stays hidden; it never becomes a live affordance.
fn decode_marker(kind: Option<&str>, payload: &str) -> Option<Value> {
    let uri_json = || decode_uri_component(payload).and_then(|text| serde_json::from_str::<Value>(&text).ok());
    match kind? {
        "ask_user_question" => {
            let question = parse::<AskUserQuestion>(&serde_json::from_str(payload).ok()?)?;
            Some(json!({ "t": "question", "question": question }))
        }
        "buddy_builder_result" => {
            let event = parse::<BuddyBuilderEvent>(&uri_json()?)?;
            Some(json!({ "t": "buddy_builder_result", "event": event }))
        }
        "buddy_worker_thread" => {
            let thread = parse::<BuddyWorkerThread>(&uri_json()?)?;
            Some(json!({ "t": "buddy_worker_thread", "thread": thread }))
        }
        _ => None,
    }
}

/// `legacyBody`: old marker and emoji transcripts, read once when they leave the ingest store.
pub fn legacy_body(content: &str) -> Value {
    let fences = fenced_ranges(content);
    let in_fence = |ranges: &[(usize, usize)], at: usize| ranges.iter().any(|&(start, end)| at >= start && at < end);
    let mut parts: Vec<Value> = Vec::new();
    let text = |parts: &mut Vec<Value>, text: &str| {
        if !text.is_empty() {
            parts.push(json!({ "t": "text", "text": text }));
        }
    };
    let mut cursor = 0;
    for marker in MARKER.captures_iter(content) {
        let whole = marker.get(0).expect("group 0");
        if in_fence(&fences, whole.start()) {
            continue;
        }
        text(&mut parts, &content[cursor..whole.start()]);
        parts.extend(decode_marker(marker.get(1).map(|g| g.as_str()), marker.get(2).map_or("", |g| g.as_str())));
        cursor = whole.end();
    }
    text(&mut parts, &content[cursor..]);
    let mut typed = Vec::new();
    for part in parts {
        let Some(prose) = part["text"].as_str().filter(|_| part["t"] == "text") else {
            typed.push(part);
            continue;
        };
        let prose_fences = fenced_ranges(prose);
        let mut start = 0;
        for line in TOOL_LINE.captures_iter(prose) {
            let whole = line.get(0).expect("group 0");
            if in_fence(&prose_fences, whole.start()) {
                continue;
            }
            text(&mut typed, &prose[start..whole.start()]);
            let display = line.get(2).map_or("", |g| g.as_str());
            typed.push(json!({ "t": "tool", "name": &line[1], "displayText": display }));
            start = whole.end();
        }
        text(&mut typed, &prose[start..]);
    }
    match typed.as_slice() {
        [only] if only["t"] == "text" => json!({ "t": "text", "text": only["text"] }),
        [] => json!({ "t": "text", "text": "" }),
        _ => json!({ "t": "parts", "parts": typed }),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use unleashd_ingest::model::ToolCall;

    fn message(role: Role, content: &str, parts: Option<&str>) -> Message {
        Message {
            seq: 0,
            role,
            at: Some(0.0),
            completed_at: None,
            content: content.into(),
            tool_call: None,
            parts_json: parts.map(str::to_owned),
        }
    }

    fn assistant(parts: &str) -> Value {
        body_of(&message(Role::Assistant, "fallback", Some(parts)))
    }

    #[test]
    fn native_parts_become_typed_bodies() {
        assert_eq!(assistant(r#"[{"t":"text","text":"a"},{"t":"text","text":"b"}]"#), json!({ "t": "text", "text": "ab" }));
        let tool = assistant(r#"[{"t":"text","text":"a"},{"t":"tool","name":"Bash","input":{"c":1}}]"#);
        assert_eq!(tool["parts"][1], json!({ "t": "tool", "name": "Bash", "input": { "c": 1 } }));
        assert_eq!(assistant("[]"), json!({ "t": "text", "text": "" }));
    }

    /// Fix-guard: the port checked only `questions` was an array and sent the input verbatim, so
    /// one item without `options` (or with a non-string label) failed the client's
    /// MessagePageSchema and the whole chat could not open. Such an input is a tool part.
    #[test]
    fn an_invalid_ask_user_question_falls_back_to_a_tool_part() {
        let valid = r#"[{"t":"tool","name":"AskUserQuestion","input":{"questions":[
            {"question":"Q?","header":"H","options":[{"label":"A","description":"d"},{"label":"B"}],"extra":1}]}}]"#;
        assert_eq!(
            assistant(valid)["parts"][0],
            json!({ "t": "question", "question": { "questions": [
                { "question": "Q?", "header": "H", "options": [{ "label": "A", "description": "d" }, { "label": "B" }] },
            ]}}),
            "a valid question is typed, unknown keys stripped as zod strips them"
        );
        for input in [
            r#"{"questions":[{"question":"Q?"}]}"#,
            r#"{"questions":[{"question":"Q?","options":[{"label":7}]}]}"#,
            r#"{"questions":"nope"}"#,
        ] {
            let parts = format!(r#"[{{"t":"tool","name":"AskUserQuestion","input":{input}}}]"#);
            let part = &assistant(&parts)["parts"][0];
            assert_eq!(part["t"], "tool", "{input} must not become a question part");
            assert_eq!(part["input"], serde_json::from_str::<Value>(input).unwrap());
        }
    }

    fn receipt_output() -> Value {
        let thread = json!({ "buddyWorkerThread": { "parentRunId": "run1", "requestId": "post1", "label": "Fix it" } });
        json!([{ "type": "text", "text": thread.to_string() }])
    }

    fn builder_result() -> Value {
        json!({
            "conversationId": "c1",
            "buddy": { "id": "b1", "project_id": "p1", "slug": "s", "name": "N", "role": "R", "status": "active",
                       "provider": "claude", "model": null, "reasoning_effort": null },
            "homeWorkspace": { "id": "w1", "slug": "w", "name": "W", "root_path": "/w" },
            "workspaces": [],
        })
    }

    /// Fix-guard: the port returned nothing for a stored `raw_result` part, so Buddy worker and
    /// Builder receipt cards vanished from every hydrated transcript.
    #[test]
    fn raw_result_receipts_become_cards() {
        let parts = json!([{ "t": "raw_result", "output": receipt_output() }]).to_string();
        assert_eq!(
            assistant(&parts),
            json!({ "t": "parts", "parts": [{ "t": "buddy_worker_thread",
                "thread": { "parentRunId": "run1", "requestId": "post1", "label": "Fix it" } }] })
        );
        let output = json!({ "content": [{ "text": json!({ "buddyBuilderEvent": { "action": "created", "result": builder_result() } }).to_string() }] });
        let card = &assistant(&json!([{ "t": "raw_result", "output": output }]).to_string())["parts"][0];
        assert_eq!(card["t"], "buddy_builder_result");
        assert_eq!(card["event"]["result"]["creationKey"], "default", "zod's default is applied");
        assert_eq!(card["event"]["result"]["followUpQuestions"], json!([]));
        let failed = json!({ "isError": true, "content": [{ "text": receipt_output().to_string() }] });
        assert_eq!(assistant(&json!([{ "t": "raw_result", "output": failed }]).to_string()), json!({ "t": "text", "text": "" }));
        let mut bad = builder_result();
        bad["buddy"]["slug"] = json!("");
        let output = json!({ "buddyBuilderEvent": { "action": "created", "result": bad } });
        assert_eq!(receipt_parts(&output), Vec::<Value>::new(), "a receipt zod would reject is dropped, never sent");
    }

    #[test]
    fn an_expedition_proposal_receipt_becomes_the_owners_chip() {
        let receipt = json!({ "id": "exp_1", "goal": "g", "buddyExpedition": { "id": "exp_1" } });
        let output = json!([{ "type": "text", "text": receipt.to_string() }]);
        assert_eq!(receipt_parts(&output), vec![json!({ "t": "expedition", "id": "exp_1" })]);
        let failed = json!({ "isError": true, "content": output });
        assert_eq!(receipt_parts(&failed), Vec::<Value>::new(), "a refused proposal is no chip");
    }

    /// Fix-guard: without `parts_json` the port sent the raw content, so old transcripts showed
    /// their marker comments and emoji tool lines as prose.
    #[test]
    fn legacy_markers_and_tool_lines_are_typed() {
        let thread = json!({ "parentRunId": "r", "requestId": "q", "label": "L" }).to_string();
        let encoded: String = thread.bytes().map(|b| format!("%{b:02X}")).collect();
        let content = format!(
            "Before\n<!-- buddy_worker_thread:{encoded} -->\n🔧 Bash ls -la\n```\n🔧 Bash inside\n```\n<!-- ask_user_question:{{\"bad\":1}} -->"
        );
        let decoded = body_of(&message(Role::Assistant, &content, None));
        assert_eq!(
            decoded["parts"],
            json!([
                { "t": "text", "text": "Before\n" },
                { "t": "buddy_worker_thread", "thread": { "parentRunId": "r", "requestId": "q", "label": "L" } },
                { "t": "text", "text": "\n" },
                { "t": "tool", "name": "Bash", "displayText": "ls -la" },
                { "t": "text", "text": "\n```\n🔧 Bash inside\n```\n" },
            ])
        );
        let user = body_of(&message(Role::User, "🔧 Bash ls", None));
        assert_eq!(user, json!({ "t": "text", "text": "🔧 Bash ls" }), "only assistant prose is legacy-decoded");
        assert_eq!(legacy_body("plain"), json!({ "t": "text", "text": "plain" }));
    }

    #[test]
    fn tool_call_rows_classify_their_input() {
        let mut row = message(Role::Assistant, "", None);
        row.tool_call = Some(ToolCall { name: "Bash".into(), input: Some("not json".into()) });
        assert_eq!(body_of(&row)["parts"][0], json!({ "t": "tool", "name": "Bash", "input": "not json" }));
    }

    #[test]
    fn decode_uri_component_matches_javascript() {
        assert_eq!(decode_uri_component("a%20b%C3%A9").as_deref(), Some("a bé"));
        assert_eq!(decode_uri_component("%+f"), None);
        assert_eq!(decode_uri_component("%C3"), None, "invalid UTF-8 throws in JavaScript");
    }
}
