//! Post bodies on the write path: references (`shared/src/body-references.ts`), wake lists
//! (`server/src/buddies/mentions.ts`), owner-facing previews, and channel-media canonicalization
//! (`server/src/buddies/channel-media.ts`).
//!
//! Lengths are UTF-16 code units, as the TS server measured `body.length`: the client compares
//! `clippedFrom` against the same numbers. A cut never splits a character.

use regex::{Captures, Regex};
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::path::{Component, Path, PathBuf};
use std::sync::LazyLock;
use unleashd_buddies::types::{
    Actor, BuddyStatus, Channel, ChannelKind, FollowedThread, FollowedThreads, Post, PostKind,
    ThreadTail,
};
use unleashd_buddies::{CoreError, Store};

pub const REQUEST_PREVIEW_CHARS: usize = 600;
pub const CHANNEL_MEDIA_MAX_BYTES: u64 = 50 * 1024 * 1024;

// ---- previews --------------------------------------------------------------------------------

pub fn utf16_len(text: &str) -> usize {
    text.encode_utf16().count()
}

/// The first `REQUEST_PREVIEW_CHARS` UTF-16 units plus `…`; a surrogate pair at the cut is dropped
/// whole (the TS route stripped a lone trailing high surrogate).
pub fn preview_body(body: &str) -> String {
    if utf16_len(body) <= REQUEST_PREVIEW_CHARS {
        return body.to_string();
    }
    let (mut units, mut end) = (0, 0);
    for (at, ch) in body.char_indices() {
        units += ch.len_utf16();
        if units > REQUEST_PREVIEW_CHARS {
            break;
        }
        end = at + ch.len_utf8();
    }
    format!("{}…", &body[..end])
}

pub fn post_preview(mut post: Post) -> Post {
    post.body = preview_body(&post.body);
    post
}

/// Every post body of the Threads cards clipped (fix-guard: they sent whole bodies, 144 KB a page).
pub fn clip_followed_threads(followed: FollowedThreads) -> FollowedThreads {
    let clip = |tail: ThreadTail| match tail {
        ThreadTail::Unread { hidden, posts } => {
            ThreadTail::Unread { hidden, posts: posts.into_iter().map(post_preview).collect() }
        }
        ThreadTail::CaughtUp { hidden, posts } => {
            ThreadTail::CaughtUp { hidden, posts: posts.into_iter().map(post_preview).collect() }
        }
    };
    let threads = followed
        .threads
        .into_iter()
        .map(|t| FollowedThread { root: post_preview(t.root), tail: clip(t.tail), ..t })
        .collect();
    FollowedThreads { threads, ..followed }
}

/// `clip_followed_threads` as the wire sends it: a clipped post also carries `clippedFrom` (its
/// full length), which the client's "Show full message" reads. `Post` has no such field.
pub fn followed_threads_json(followed: &FollowedThreads) -> serde_json::Result<Value> {
    let mut value = serde_json::to_value(followed)?;
    for thread in value["threads"].as_array_mut().into_iter().flatten() {
        clip_post_value(&mut thread["root"]);
        for post in thread["tail"]["posts"].as_array_mut().into_iter().flatten() {
            clip_post_value(post);
        }
    }
    Ok(value)
}

fn clip_post_value(post: &mut Value) {
    let Some(body) = post.get("body").and_then(Value::as_str) else { return };
    let preview = preview_body(body);
    if preview == body {
        return;
    }
    let full = utf16_len(body);
    post["body"] = Value::String(preview);
    post["clippedFrom"] = full.into();
}

// ---- references ------------------------------------------------------------------------------

static SPAN: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(```[\s\S]*?```|~~~[\s\S]*?~~~|`[^`\n]*`)|\[([^\]]*)\]\(([^)]*)\)").unwrap()
});
static SCHEME: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"^(buddy|task):([A-Za-z0-9_-]+)$").unwrap());
// `@` at the start or after a character that cannot make it part of an e-mail/word/path. ASCII
// classes: JS `\w` is ASCII, Rust's is Unicode.
static AT: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(^|[^A-Za-z0-9_@./\-])@").unwrap());

enum Piece<'a> {
    Text(&'a str),
    /// Code, other links and task tokens: never rewritten, never read for names.
    Opaque(&'a str),
    Buddy { raw: &'a str, id: &'a str, label: &'a str },
}

fn body_pieces(body: &str) -> Vec<Piece<'_>> {
    let mut pieces = Vec::new();
    let mut cursor = 0;
    for caps in SPAN.captures_iter(body) {
        let whole = caps.get(0).expect("group 0");
        if whole.start() > cursor {
            pieces.push(Piece::Text(&body[cursor..whole.start()]));
        }
        let raw = whole.as_str();
        pieces.push(match (caps.get(1), caps.get(2), caps.get(3)) {
            (None, Some(label), Some(dest)) => link_piece(raw, label.as_str(), dest.as_str()),
            _ => Piece::Opaque(raw),
        });
        cursor = whole.end();
    }
    if cursor < body.len() {
        pieces.push(Piece::Text(&body[cursor..]));
    }
    pieces
}

fn link_piece<'a>(raw: &'a str, label: &'a str, dest: &'a str) -> Piece<'a> {
    match SCHEME.captures(dest) {
        Some(s) if &s[1] == "buddy" && label.len() > 1 && label.starts_with('@') => {
            Piece::Buddy { raw, id: s.get(2).expect("id").as_str(), label: &label[1..] }
        }
        _ => Piece::Opaque(raw),
    }
}

/// The Buddies a body's tokens mention, by id, in order of first mention.
pub fn mentioned_ids(body: &str) -> Vec<String> {
    let mut ids: Vec<String> = Vec::new();
    for piece in body_pieces(body) {
        if let Piece::Buddy { id, .. } = piece {
            if !ids.iter().any(|known| known == id) {
                ids.push(id.to_string());
            }
        }
    }
    ids
}

fn reference_token(id: &str, name: &str) -> String {
    format!("[@{}](buddy:{id})", name.replace(['[', ']'], ""))
}

/// Bytes of `rest` that equal `name` case-insensitively, char for char.
fn prefix_ci(rest: &str, name: &str) -> Option<usize> {
    let mut chars = rest.char_indices();
    let mut end = 0;
    for want in name.chars() {
        let (at, got) = chars.next()?;
        if !got.to_lowercase().eq(want.to_lowercase()) {
            return None;
        }
        end = at + got.len_utf8();
    }
    Some(end)
}

/// `(start, end, roster index)` of each `@Name` equal to exactly one roster name. `names` is
/// sorted longest first, so `@Wave_sim CEO` never half-matches a shorter `Wave_sim`.
fn find_names(text: &str, names: &[(&str, &str)]) -> Vec<(usize, usize, usize)> {
    let mut hits = Vec::new();
    let mut last = 0;
    for caps in AT.captures_iter(text) {
        let at = caps.get(0).expect("group 0").start() + caps[1].len();
        if at < last {
            continue;
        }
        let rest = &text[at + 1..];
        let quoted = rest.strip_prefix('"').and_then(|r| r.find('"')).map(|i| i + 1);
        let candidate = quoted.map(|q| rest[1..q].to_lowercase());
        let matched = |name: &str| match &candidate {
            Some(c) => (*c == name.to_lowercase()).then(|| quoted.expect("quoted") + 1),
            None => prefix_ci(rest, name).filter(|&len| {
                !rest[len..].starts_with(|c: char| c.is_ascii_alphanumeric() || c == '_')
            }),
        };
        let Some((index, length)) =
            names.iter().enumerate().find_map(|(i, (_, name))| matched(name).map(|len| (i, len)))
        else {
            continue;
        };
        let lower = names[index].1.to_lowercase();
        if names.iter().filter(|(_, n)| n.to_lowercase() == lower).count() > 1 {
            continue; // ambiguous: left as text, the owner must pick
        }
        hits.push((at, at + 1 + length, index));
        last = at + 1 + length;
    }
    hits
}

/// The stored form of a body (`resolveReferences`). `roster` is `(id, name)` of the live Buddies.
pub struct Resolution {
    pub body: String,
    pub mentioned: Vec<String>,
    /// Labels of explicit `buddy:<id>` tokens whose id is off the roster: kept as written, and
    /// writers refuse the post (an explicit id is never retargeted by its label).
    pub rejected: Vec<String>,
}

pub fn resolve_references(body: &str, roster: &[(&str, &str)]) -> Resolution {
    let mut names = roster.to_vec();
    names.sort_by_key(|(_, name)| std::cmp::Reverse(utf16_len(name)));
    let mut out = String::with_capacity(body.len());
    let mut mentioned: Vec<String> = Vec::new();
    let mut rejected: Vec<(String, String)> = Vec::new();
    let mut prose = String::new();
    fn mention(mentioned: &mut Vec<String>, id: &str) {
        if !mentioned.iter().any(|known| known == id) {
            mentioned.push(id.to_string());
        }
    }
    let flush = |prose: &mut String, out: &mut String, mentioned: &mut Vec<String>| {
        let mut cursor = 0;
        for (start, end, index) in find_names(prose, &names) {
            let (id, name) = names[index];
            out.push_str(&prose[cursor..start]);
            out.push_str(&reference_token(id, name));
            mention(mentioned, id);
            cursor = end;
        }
        out.push_str(&prose[cursor..]);
        prose.clear();
    };
    for piece in body_pieces(body) {
        match piece {
            Piece::Text(raw) => prose.push_str(raw),
            Piece::Opaque(raw) => {
                flush(&mut prose, &mut out, &mut mentioned);
                out.push_str(raw);
            }
            Piece::Buddy { raw, id, label } => {
                flush(&mut prose, &mut out, &mut mentioned);
                match roster.iter().find(|(known, _)| *known == id) {
                    Some(&(id, name)) => {
                        mention(&mut mentioned, id);
                        out.push_str(&reference_token(id, name));
                    }
                    None => {
                        if !rejected.iter().any(|(known, _)| known == id) {
                            rejected.push((id.to_string(), label.to_string()));
                        }
                        out.push_str(raw);
                    }
                }
            }
        }
    }
    flush(&mut prose, &mut out, &mut mentioned);
    Resolution { body: out, mentioned, rejected: rejected.into_iter().map(|(_, l)| l).collect() }
}

/// A post body against the workspace's live roster: `(stored body, mentioned Buddy ids)`.
/// A `buddy:<id>` off the roster refuses the post. Guard: `rejects_off_roster_token`.
pub fn resolve_post_mentions(
    store: &Store,
    workspace_id: &str,
    body: &str,
) -> unleashd_buddies::Result<(String, Vec<String>)> {
    let roster = store.list_buddies(workspace_id)?;
    let live: Vec<(&str, &str)> = roster
        .iter()
        .filter(|b| b.status != BuddyStatus::Archived)
        .map(|b| (b.id.as_str(), b.name.as_str()))
        .collect();
    let resolved = resolve_references(body, &live);
    if !resolved.rejected.is_empty() {
        let labels: Vec<String> = resolved.rejected.iter().map(|l| format!("@{l}")).collect();
        return Err(CoreError::Invalid(format!(
            "{} names a Buddy that is not in this workspace (removed, archived, or from elsewhere); \
             nothing was posted. Edit the mention to pick a current Buddy.",
            labels.join(", ")
        )));
    }
    Ok((resolved.body, resolved.mentioned))
}

// Pattern: route-at-send (docs/patterns.md#route-at-send) — a Buddy's DM inform wakes nobody.
/// The Buddies a post wakes. Public/task channels: the body's @mentions (plus `mentioned_ids`),
/// minus a Buddy author itself. Direct channels: only an owner `inform` wakes, and it wakes every
/// Buddy member; a request in a DM is answered through its own run, never a wake.
pub fn compute_wakes(
    channel: &Channel,
    author: &Actor,
    kind: PostKind,
    body: &str,
    mentioned: &[String],
) -> Vec<String> {
    match (&channel.kind, author, kind) {
        (ChannelKind::Direct { members }, Actor::Owner, PostKind::Inform) => {
            members.iter().filter_map(|m| m.buddy_id().map(str::to_string)).collect()
        }
        (ChannelKind::Direct { .. }, _, _) => Vec::new(),
        (ChannelKind::Public { .. } | ChannelKind::Task { .. }, _, _) => {
            let mut ids = mentioned_ids(body);
            for id in mentioned {
                if !ids.contains(id) {
                    ids.push(id.clone());
                }
            }
            ids.retain(|id| author.buddy_id() != Some(id.as_str()));
            ids
        }
    }
}

// ---- channel media ---------------------------------------------------------------------------

const PREVIEW_EXTENSIONS: [&str; 8] = ["png", "jpg", "jpeg", "gif", "webp", "mp4", "webm", "mov"];
static FILE_REFERENCE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r#"(!?)\[([^\]]*)\]\(\s*(<[^>]+>|[^)\s]+)(\s+"[^"]*")?\s*\)"#).unwrap()
});
static APP_PATH: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"^/(?:api|chat|chats|buddies|channels|workers|done|search)(?:[/?#]|$)").unwrap()
});
static CHANNEL_ID: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?i)^[a-z]+_[0-9a-z_-]+$").unwrap());

/// Channel ids are `<kind>_<id>`; anything else never becomes a path segment.
pub fn checked_channel_id(channel_id: &str) -> Result<&str, CoreError> {
    match CHANNEL_ID.is_match(channel_id) {
        true => Ok(channel_id),
        false => Err(CoreError::Invalid(format!("invalid channel id {channel_id:?}"))),
    }
}

pub fn is_preview_file(path: &Path) -> bool {
    path.extension()
        .and_then(|e| e.to_str())
        .is_some_and(|e| PREVIEW_EXTENSIONS.contains(&e.to_ascii_lowercase().as_str()))
}

pub fn sanitize_file_name(name: &str) -> String {
    name.chars()
        .map(|c| if c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-') { c } else { '_' })
        .collect()
}

fn local_target(target: &str) -> Option<PathBuf> {
    if target.starts_with("file://") {
        return url::Url::parse(target).ok().map(|u| PathBuf::from(u.path()));
    }
    if let Some(rest) = target.strip_prefix("~/") {
        return std::env::var_os("HOME").map(|home| PathBuf::from(home).join(rest));
    }
    let local = target.starts_with('/') && target != "/" && !APP_PATH.is_match(target);
    local.then(|| PathBuf::from(target))
}

/// `path.resolve` for an absolute path: `.` and `..` folded lexically.
fn normalize(path: &Path) -> PathBuf {
    let mut out = PathBuf::new();
    for part in path.components() {
        match part {
            Component::ParentDir => {
                out.pop();
            }
            Component::CurDir => {}
            other => out.push(other),
        }
    }
    out
}

fn copy_into_channel(source: &Path, directory: &Path) -> Result<PathBuf, &'static str> {
    let meta = std::fs::metadata(source).map_err(|_| "missing")?;
    if !meta.is_file() {
        return Err("not a file");
    }
    if meta.len() > CHANNEL_MEDIA_MAX_BYTES {
        return Err("too large");
    }
    let bytes = std::fs::read(source).map_err(|_| "missing")?;
    let digest: String = Sha256::digest(&bytes).iter().take(16).map(|b| format!("{b:02x}")).collect();
    let name = match is_preview_file(source) {
        true => {
            let ext = source.extension().and_then(|e| e.to_str()).unwrap_or("").to_ascii_lowercase();
            format!("{digest}.{ext}")
        }
        false => {
            let base = source.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
            format!("{digest}_{}", sanitize_file_name(&base))
        }
    };
    let destination = directory.join(name);
    if !destination.exists() {
        std::fs::create_dir_all(directory).map_err(|_| "missing")?;
        std::fs::write(&destination, &bytes).map_err(|_| "missing")?;
    }
    Ok(destination)
}

// Pattern: one-write-path (docs/patterns.md#one-write-path)
/// Copies every local file a body links into the channel's media directory (content-addressed,
/// so a replayed post rewrites to the identical body) and points the link at the copy. Worktree
/// files vanish; channel copies do not. Any unreadable reference refuses the post.
pub fn require_canonical_post_media(body: &str, directory: &Path) -> Result<String, CoreError> {
    let mut problems: Vec<String> = Vec::new();
    let rewritten = FILE_REFERENCE.replace_all(body, |caps: &Captures| {
        let whole = caps[0].to_string();
        let raw = &caps[3];
        let target = raw.strip_prefix('<').and_then(|t| t.strip_suffix('>')).unwrap_or(raw);
        let Some(local) = local_target(target) else { return whole };
        let absolute = normalize(&local);
        if absolute.starts_with(directory) {
            return whole;
        }
        match copy_into_channel(&absolute, directory) {
            Err(reason) => {
                problems.push(format!("{target} ({reason})"));
                whole
            }
            Ok(copy) => {
                let bang = if !caps[1].is_empty() && is_preview_file(&copy) { "!" } else { "" };
                let title = caps.get(4).map_or("", |m| m.as_str());
                format!("{bang}[{}]({}{title})", &caps[2], copy.display())
            }
        }
    });
    if !problems.is_empty() {
        return Err(CoreError::Invalid(format!(
            "Post media could not be attached: {}. Attach files up to 50 MB with [name](/absolute/path); \
             images and videos may use ![alt](/absolute/path).",
            problems.join(", ")
        )));
    }
    Ok(rewritten.into_owned())
}

#[cfg(test)]
mod tests {
    use super::*;
    use unleashd_buddies::types::Channel;

    fn channel(kind: ChannelKind) -> Channel {
        Channel {
            archived_at: None,
            id: "list_1".into(),
            workspace_id: "ws".into(),
            kind,
            created_by: Actor::Owner,
            created_at: "now".into(),
        }
    }
    const ROSTER: [(&str, &str); 3] =
        [("b_lead", "Lead"), ("b_ceo", "Wave_sim CEO"), ("b_wave", "Wave_sim")];

    #[test]
    fn preview_cuts_on_utf16_units_without_splitting_a_character() {
        assert_eq!(preview_body("short"), "short");
        let ascii = "a".repeat(601);
        assert_eq!(preview_body(&ascii), format!("{}…", "a".repeat(600)));
        // 599 units then a surrogate pair: the pair would straddle the cut, so it is dropped whole.
        let astral = format!("{}😀tail", "a".repeat(599));
        assert_eq!(preview_body(&astral), format!("{}…", "a".repeat(599)));
        let multibyte = "é".repeat(700);
        assert_eq!(preview_body(&multibyte).chars().count(), 601);
    }

    #[test]
    fn plain_names_become_tokens_longest_first_and_code_is_never_read() {
        let r = resolve_references("hi @wave_sim ceo and @Lead, not `@Lead` or a@Lead.com", &ROSTER);
        assert_eq!(
            r.body,
            "hi [@Wave_sim CEO](buddy:b_ceo) and [@Lead](buddy:b_lead), not `@Lead` or a@Lead.com"
        );
        assert_eq!(r.mentioned, vec!["b_ceo", "b_lead"]);
        assert!(r.rejected.is_empty());
        // Idempotent, and a token is renamed to the roster's current name.
        assert_eq!(resolve_references(&r.body, &ROSTER).body, r.body);
        let renamed = resolve_references("[@Old](buddy:b_lead) @\"Wave_sim\"", &ROSTER);
        assert_eq!(renamed.body, "[@Lead](buddy:b_lead) [@Wave_sim](buddy:b_wave)");
        assert_eq!(mentioned_ids(&renamed.body), vec!["b_lead", "b_wave"]);
    }

    #[test]
    fn rejects_off_roster_token() {
        let r = resolve_references("ask [@Lead](buddy:b_gone) and @Nobody", &ROSTER);
        assert_eq!(r.body, "ask [@Lead](buddy:b_gone) and @Nobody");
        assert_eq!(r.rejected, vec!["Lead"]);
        assert!(r.mentioned.is_empty());
    }

    #[test]
    fn wakes_follow_channel_kind_author_and_post_kind() {
        let body = "[@Lead](buddy:b_lead) [@Wave_sim](buddy:b_wave)";
        let public = channel(ChannelKind::Public { name: "x".into(), purpose: "y".into() });
        let me = Actor::Buddy { id: "b_lead".into() };
        assert_eq!(compute_wakes(&public, &Actor::Owner, PostKind::Inform, body, &[]), ["b_lead", "b_wave"]);
        assert_eq!(compute_wakes(&public, &me, PostKind::Request, body, &[]), ["b_wave"]);
        let dm = channel(ChannelKind::Direct { members: vec![Actor::Owner, me.clone()] });
        assert_eq!(compute_wakes(&dm, &Actor::Owner, PostKind::Inform, "hi", &[]), ["b_lead"]);
        assert!(compute_wakes(&dm, &Actor::Owner, PostKind::Request, "hi", &[]).is_empty());
        assert!(compute_wakes(&dm, &me, PostKind::Inform, body, &[]).is_empty());
    }

    #[test]
    fn local_media_is_copied_and_remote_links_pass_through() {
        let dir = tempfile::tempdir().unwrap();
        let source = dir.path().join("shot.PNG");
        std::fs::write(&source, b"png").unwrap();
        let media = dir.path().join("media");
        let body = format!("see ![s]({}) and [w](https://x.dev/a.png)", source.display());
        let out = require_canonical_post_media(&body, &media).unwrap();
        assert!(out.starts_with(&format!("see ![s]({}/", media.display())));
        assert!(out.ends_with(".png) and [w](https://x.dev/a.png)"));
        assert_eq!(require_canonical_post_media(&out, &media).unwrap(), out);
        assert!(require_canonical_post_media("[x](/nope/missing.txt)", &media).is_err());
        assert_eq!(require_canonical_post_media("[c](/chat/abc)", &media).unwrap(), "[c](/chat/abc)");
    }
}
