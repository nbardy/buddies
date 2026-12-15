//! Custom colour palettes: `GET/DELETE /api/custom-palettes` and `POST /api/generate-palette`.
//! Port of `palettes/{palette-service,prompt}.ts`.
//!
//! Storage is the Node layout, one file per palette: `<data>/palettes/palette_N.json` (the 14
//! colours, a name and the description it was made from), served under the key `custom_N`. Fix-guard
//! (2026-12-14): the first Rust port read one `custom-palettes.json` map, so every palette made
//! under Node vanished from Settings; the directory is the only store. Guard: `tests` below.

use crate::error::{ApiError, ApiResult};
use crate::state::AppState;
use crate::turns::{Ephemeral, run_ephemeral_cli_prompt};
use axum::extract::{Path as UrlPath, Query, State};
use axum::routing::{delete, get, post};
use axum::{Json, Router};
use serde_json::{Map, Value, json};
use std::collections::HashMap;
use std::path::Path;
use std::time::Duration;
use unleashd_ingest::model::Provider;

/// `PALETTE_GENERATION_TIMEOUT_MS`.
const GENERATION_TIMEOUT: Duration = Duration::from_secs(90);
const KEYS: [&str; 14] = [
    "bgCanvas",
    "bgSurface",
    "textMuted",
    "textSubtle",
    "textBody",
    "textBright",
    "primary",
    "user",
    "ai",
    "success",
    "warning",
    "queue",
    "danger",
    "meta",
];

/// One writer at a time: numbering scans the directory, and delete/write must not interleave.
static PALETTES_LOCK: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

pub fn router() -> Router<AppState> {
    Router::new()
        .route("/api/custom-palettes", get(list))
        .route("/api/custom-palettes/{key}", delete(remove))
        .route("/api/generate-palette", post(generate))
}

/// `palette_12.json` → 12.
fn file_number(name: &str) -> Option<u64> {
    name.strip_prefix("palette_")?.strip_suffix(".json")?.parse().ok()
}

fn key_number(key: &str) -> Option<u64> {
    key.strip_prefix("custom_")?.parse().ok()
}

/// What the client reads of a stored palette: the name and the 14 colours, nothing else.
fn served(stored: &Value) -> Value {
    let mut palette = Map::new();
    palette.insert("name".into(), stored["name"].clone());
    for key in KEYS {
        palette.insert(key.into(), stored[key].clone());
    }
    Value::Object(palette)
}

/// Every readable `palette_N.json`, keyed `custom_N`, and the highest N (0 when none).
/// An unparseable file is skipped, as the Node cache did.
async fn read_all(dir: &Path) -> ApiResult<(Map<String, Value>, u64)> {
    let mut entries = match tokio::fs::read_dir(dir).await {
        Ok(entries) => entries,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok((Map::new(), 0)),
        Err(e) => return Err(e.into()),
    };
    let mut found: Vec<(u64, Value)> = Vec::new();
    while let Some(entry) = entries.next_entry().await? {
        let Some(number) = file_number(&entry.file_name().to_string_lossy()) else { continue };
        let parsed = tokio::fs::read(entry.path()).await.ok().and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok());
        match parsed {
            Some(stored) => found.push((number, served(&stored))),
            None => tracing::warn!(number, "palette file does not parse; skipped"),
        }
    }
    found.sort_by_key(|(number, _)| *number);
    let highest = found.last().map_or(0, |(number, _)| *number);
    Ok((found.into_iter().map(|(number, palette)| (format!("custom_{number}"), palette)).collect(), highest))
}

async fn list(State(state): State<AppState>) -> ApiResult<Json<Value>> {
    Ok(Json(Value::Object(read_all(&state.config.palettes_dir()).await?.0)))
}

async fn remove(State(state): State<AppState>, UrlPath(key): UrlPath<String>) -> ApiResult<Json<Value>> {
    let _serial = PALETTES_LOCK.lock().await;
    let dir = state.config.palettes_dir();
    let Some(number) = key_number(&key) else { return Err(ApiError::not_found("Palette not found")) };
    match tokio::fs::remove_file(dir.join(format!("palette_{number}.json"))).await {
        Ok(()) => Ok(Json(json!({ "ok": true }))),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Err(ApiError::not_found("Palette not found")),
        Err(e) => Err(e.into()),
    }
}

/// The 14 colours must each be `#RRGGBB`, and the palette must be named.
fn validate(palette: &Value) -> Result<(), String> {
    if palette["name"].as_str().is_none_or(str::is_empty) {
        return Err("Missing \"name\" field".into());
    }
    for key in KEYS {
        let ok = palette[key].as_str().is_some_and(|c| c.len() == 7 && c.starts_with('#') && c[1..].bytes().all(|b| b.is_ascii_hexdigit()));
        if !ok {
            return Err(format!("Missing or invalid hex for key \"{key}\": {}", palette[key]));
        }
    }
    Ok(())
}

/// The provider's reply as a palette: a bare JSON object, or one inside a markdown fence.
fn parse_reply(reply: &str) -> Result<Value, String> {
    let trimmed = reply.trim();
    let unfenced = trimmed.strip_prefix("```json").or_else(|| trimmed.strip_prefix("```")).unwrap_or(trimmed);
    let unfenced = unfenced.trim_start().strip_suffix("```").unwrap_or(unfenced).trim();
    let palette: Value = serde_json::from_str(unfenced).map_err(|e| e.to_string())?;
    validate(&palette)?;
    Ok(palette)
}

/// A provider with no restricted one-shot mode is the caller's choice (400), not a server fault.
/// Fix-guard: a generation timeout answered 500; it is the model's deadline, so it stays 504.
fn generation_error(e: ApiError) -> ApiError {
    match e {
        ApiError::BadRequest(_) | ApiError::GatewayTimeout(_) => e,
        other => ApiError::Internal(format!("Palette generation failed: {other}")),
    }
}

async fn generate(
    State(state): State<AppState>,
    Query(query): Query<HashMap<String, String>>,
    Json(body): Json<Value>,
) -> ApiResult<Json<Value>> {
    let description = body["description"].as_str().map(str::trim).filter(|d| !d.is_empty());
    let Some(description) = description else { return Err(ApiError::bad_request("description is required")) };
    let name = query.get("provider").map_or("claude", String::as_str);
    let provider = Provider::parse(name).ok_or_else(|| ApiError::bad_request(format!("unknown provider {name}")))?;
    let reply = run_ephemeral_cli_prompt(provider, None, None, build_prompt(description), GENERATION_TIMEOUT, Ephemeral::Gate)
        .await
        .map_err(generation_error)?;
    let palette = parse_reply(&reply).map_err(|e| ApiError::Internal(format!("Failed to parse palette from {name} response: {e}")))?;
    let _serial = PALETTES_LOCK.lock().await;
    let dir = state.config.palettes_dir();
    let number = read_all(&dir).await?.1 + 1;
    let mut stored = palette.clone();
    stored["description"] = json!(description);
    crate::http_core::write_json(&dir.join(format!("palette_{number}.json")), &stored).await?;
    Ok(Json(json!({ "key": format!("custom_{number}"), "palette": served(&palette) })))
}

// ── The prompt (prompt.ts) ───────────────────────────────────────────────────────────────────

const EXAMPLES: &str = r####"
Here are 6 example palettes from our library for reference. Keys are semantic roles, not literal colors.
The system supports BOTH dark and light palettes — the UI auto-adapts based on bgCanvas luminance.

DARK EXAMPLES (bgCanvas is darkest, text is light):

Solarized Dark:
{"name":"Solarized Dark","bgCanvas":"#002b36","bgSurface":"#073642","textMuted":"#586e75","textSubtle":"#657b83","textBody":"#839496","textBright":"#93a1a1","primary":"#6c71c4","user":"#268bd2","ai":"#2aa198","success":"#859900","warning":"#b58900","queue":"#cb4b16","danger":"#dc322f","meta":"#d33682"}

Tokyo Night:
{"name":"Tokyo Night","bgCanvas":"#1a1b26","bgSurface":"#24283b","textMuted":"#414868","textSubtle":"#565f89","textBody":"#a9b1d6","textBright":"#c0caf5","primary":"#7aa2f7","user":"#7dcfff","ai":"#7dcfff","success":"#9ece6a","warning":"#e0af68","queue":"#ff9e64","danger":"#f7768e","meta":"#bb9af7"}

Catppuccin Mocha:
{"name":"Catppuccin Mocha","bgCanvas":"#1e1e2e","bgSurface":"#313244","textMuted":"#45475a","textSubtle":"#6c7086","textBody":"#cdd6f4","textBright":"#bac2de","primary":"#89b4fa","user":"#89dceb","ai":"#94e2d5","success":"#a6e3a1","warning":"#f9e2af","queue":"#fab387","danger":"#f38ba8","meta":"#cba6f7"}

LIGHT EXAMPLES (bgCanvas is lightest, text is dark):

Solarized Light:
{"name":"Solarized Light","bgCanvas":"#fdf6e3","bgSurface":"#eee8d5","textMuted":"#93a1a1","textSubtle":"#839496","textBody":"#586e75","textBright":"#073642","primary":"#6c71c4","user":"#268bd2","ai":"#2aa198","success":"#859900","warning":"#b58900","queue":"#cb4b16","danger":"#dc322f","meta":"#d33682"}

Catppuccin Latte:
{"name":"Catppuccin Latte","bgCanvas":"#eff1f5","bgSurface":"#e6e9ef","textMuted":"#9ca0b0","textSubtle":"#7c7f93","textBody":"#4c4f69","textBright":"#303446","primary":"#7287fd","user":"#209fb5","ai":"#179299","success":"#40a02b","warning":"#df8e1d","queue":"#fe640b","danger":"#d20f39","meta":"#8839ef"}

GitHub Light:
{"name":"GitHub Light","bgCanvas":"#ffffff","bgSurface":"#f6f8fa","textMuted":"#8b949e","textSubtle":"#656d76","textBody":"#1f2328","textBright":"#0d1117","primary":"#0969da","user":"#0550ae","ai":"#1a7f37","success":"#1a7f37","warning":"#9a6700","queue":"#bc4c00","danger":"#cf222e","meta":"#8250df"}"####;
const HEAD: &str = r####"Design a 14-token semantic color palette for a code editor UI based on this description: "{description}"
{examples}

## Color theory guidelines for healthy palettes

These are the default principles for producing readable, balanced palettes.
Apply them unless the user's description explicitly asks for something expressive or extreme.

STRUCTURAL TONES (bgCanvas, bgSurface, textMuted, textSubtle, textBody, textBright):
- These 6 values form a luminance ramp from background to foreground.
- bgCanvas and bgSurface should be close in luminance (delta ~5-10%) for subtle elevation.
- textMuted through textBright should span a wider range for clear hierarchy.
- The ramp should feel even — no large jumps between adjacent steps.

INTENT COLORS (primary, user, ai, success, warning, queue, danger, meta):
- Distribute accents around the hue wheel for maximum distinctness.
  Good starting points: split-complementary, triadic, or tetradic harmony.
- Keep all 8 accents at roughly equal perceived lightness (OKLCH L* ~0.65-0.75 for dark mode, ~0.45-0.55 for light mode).
  This prevents some accents from visually dominating others.
- Saturation should be moderate-high (OKLCH C ~0.12-0.18). Too low = muddy. Too high = fatiguing.
- For monochromatic/analogous themes (e.g. "forest", "ocean"), vary hue within a 60-90° arc
  and use saturation + lightness shifts to maintain distinctness.

LIGHT vs DARK:
- Dark palettes: cool-tinted canvas (blue, teal, purple undertones) reduces eye strain.
  Warm accents pop more against cool backgrounds.
- Light palettes: warm-tinted canvas (cream, ivory, warm gray) feels softer than pure white.
  Use medium-saturated accents (not washed-out pastels) — they need contrast against the light bg.
- In both modes, bgCanvas ↔ textBright should have >= 7:1 contrast ratio (WCAG AAA for body text).
  Intent accents against bgCanvas should be >= 4.5:1 (WCAG AA).

"####;
const WILD: &str = r####"## CREATIVE MODE — rules are suggestions, not constraints

The user is asking for something expressive, fun, or extreme. Lean into it hard:
- Colored/tinted backgrounds are encouraged (neon green canvas, deep purple, hot pink — whatever fits).
- Accents can clash, oversaturate, or cluster in hue if that serves the vibe.
- Luminance ramps can be compressed (low contrast) or blown out (extreme contrast).
- Readability is secondary to aesthetics — the user knows what they're asking for.
- bgCanvas can be ANY color. bgSurface should still be visually distinguishable from it.
- Have fun. Be bold. If "rainbow" is requested, actually use the full spectrum, not pastel approximations.
- The only hard rule: all 14 values must be valid #RRGGBB hex and all 8 accents should be visually
  distinguishable from each other (even if they're all neon)."####;
const TAIL: &str = r####"You MUST respond with ONLY a JSON object (no markdown, no explanation) with exactly these 15 keys:
{
  "name": "Palette Name",
  "bgCanvas": "#hex",
  "bgSurface": "#hex",
  "textMuted": "#hex",
  "textSubtle": "#hex",
  "textBody": "#hex",
  "textBright": "#hex",
  "primary": "#hex",
  "user": "#hex",
  "ai": "#hex",
  "success": "#hex",
  "warning": "#hex",
  "queue": "#hex",
  "danger": "#hex",
  "meta": "#hex"
}

Requirements:
- All values must be valid #RRGGBB hex strings.
- bgCanvas is the outermost background. bgSurface is the surface/card background (one step toward text).
- textMuted = muted/comment text. textSubtle = secondary text. textBody = primary body text. textBright = emphasis text.
"####;
const LIGHT: &str = r####"- LIGHT MODE: bgCanvas should be the lightest value. bgSurface slightly darker.
- Monotonic luminance: bgCanvas (lightest) > bgSurface > textMuted > textSubtle > textBody >= textBright (darkest).
- Intent colors should have good contrast (WCAG AA, >= 4.5:1) against the LIGHT bgCanvas background.
  For pastels/light palettes, use medium-saturated accent colors (not washed-out pastels) so text remains readable.
- bgCanvas should be very light (white, cream, or pale tint)."####;
const DARK: &str = r####"- DARK MODE: bgCanvas should be the darkest value. bgSurface slightly lighter.
- Monotonic luminance: bgCanvas (darkest) < bgSurface < textMuted < textSubtle < textBody <= textBright (lightest).
- Intent colors should have good contrast (WCAG AA, >= 4.5:1) against the DARK bgCanvas background.
- bgCanvas should be very dark (suitable for long coding sessions)."####;
const END: &str = r####"- The 8 intent colors (primary, user, ai, success, warning, queue, danger, meta) should be visually distinct."####;

/// Polarity and expressiveness come from the description; the palette system is polarity-agnostic,
/// this only steers the prompt so the model orders luminance and contrast appropriately.
fn build_prompt(description: &str) -> String {
    let lower = description.to_lowercase();
    let has = |words: &[&str]| words.iter().any(|w| lower.split(|c: char| !c.is_alphanumeric()).any(|t| t == *w));
    let light = has(&["light", "bright", "pastel", "white", "cream", "latte", "day", "snow", "paper", "chalk", "morning"]);
    let wild = has(&[
        "rainbow",
        "neon",
        "chaos",
        "wild",
        "crazy",
        "fun",
        "vaporwave",
        "psychedelic",
        "glitch",
        "acid",
        "funky",
        "party",
        "matrix",
        "cyberpunk",
        "retro",
        "80s",
        "90s",
        "unreadable",
    ]);
    let head = HEAD.replace("{description}", description.trim()).replace("{examples}", EXAMPLES);
    let wild = if wild { WILD } else { "" };
    format!("{head}{wild}\n{TAIL}{}\n{END}", if light { LIGHT } else { DARK })
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::http::StatusCode;

    fn stored(name: &str) -> Value {
        let mut palette = json!({ "name": name, "description": "d" });
        for key in KEYS {
            palette[key] = json!("#102030");
        }
        palette
    }

    async fn call(state: &AppState, method: &str, uri: &str, body: &str) -> (StatusCode, Value) {
        crate::test_support::call(router(), state, method, uri, body).await
    }

    #[tokio::test]
    async fn node_era_palette_files_are_listed_and_deleted_under_custom_keys() {
        let dir = tempfile::tempdir().unwrap();
        let state = crate::test_support::state_in(&dir).await;
        let palettes = state.config.palettes_dir();
        std::fs::create_dir_all(&palettes).unwrap();
        std::fs::write(palettes.join("palette_2.json"), stored("Two").to_string()).unwrap();
        std::fs::write(palettes.join("palette_10.json"), stored("Ten").to_string()).unwrap();
        std::fs::write(palettes.join("palette_3.json"), "not json").unwrap();
        std::fs::write(palettes.join("notes.txt"), "x").unwrap();
        let (status, listed) = call(&state, "GET", "/api/custom-palettes", "").await;
        assert_eq!(status, StatusCode::OK);
        let keys: Vec<&String> = listed.as_object().unwrap().keys().collect();
        assert_eq!(keys, ["custom_2", "custom_10"]);
        assert_eq!(listed["custom_10"]["name"], "Ten");
        assert!(listed["custom_10"].get("description").is_none(), "only the 14 colours and the name are served");
        assert_eq!(call(&state, "DELETE", "/api/custom-palettes/custom_2", "").await, (StatusCode::OK, json!({ "ok": true })));
        assert!(!palettes.join("palette_2.json").exists());
        assert_eq!(call(&state, "DELETE", "/api/custom-palettes/custom_2", "").await.0, StatusCode::NOT_FOUND);
        assert_eq!(call(&state, "DELETE", "/api/custom-palettes/..%2Fx", "").await.0, StatusCode::NOT_FOUND);
    }

    #[tokio::test]
    async fn generate_refuses_a_blank_description_and_an_unknown_provider() {
        let dir = tempfile::tempdir().unwrap();
        let state = crate::test_support::state_in(&dir).await;
        assert_eq!(call(&state, "POST", "/api/generate-palette", r#"{"description":"  "}"#).await.0, StatusCode::BAD_REQUEST);
        assert_eq!(call(&state, "POST", "/api/generate-palette", "{}").await.0, StatusCode::BAD_REQUEST);
        let uri = "/api/generate-palette?provider=nope";
        assert_eq!(call(&state, "POST", uri, r#"{"description":"ocean"}"#).await.0, StatusCode::BAD_REQUEST);
    }

    #[test]
    fn a_generation_timeout_is_a_504_and_other_failures_a_500() {
        let status = |e: ApiError| e.status_and_code().0;
        assert_eq!(status(generation_error(ApiError::GatewayTimeout("no answer within 90 s".into()))), StatusCode::GATEWAY_TIMEOUT);
        assert_eq!(status(generation_error(ApiError::bad_request("no one-shot mode"))), StatusCode::BAD_REQUEST);
        assert_eq!(status(generation_error(ApiError::Internal("boom".into()))), StatusCode::INTERNAL_SERVER_ERROR);
    }

    #[test]
    fn a_reply_is_parsed_bare_or_fenced_and_validated() {
        let json = stored("Ocean").to_string();
        assert_eq!(parse_reply(&json).unwrap()["name"], "Ocean");
        assert_eq!(parse_reply(&format!("```json\n{json}\n```")).unwrap()["name"], "Ocean");
        let mut bad = stored("Ocean");
        bad["meta"] = json!("blue");
        assert!(parse_reply(&bad.to_string()).unwrap_err().contains("meta"));
        assert!(parse_reply("here you go").is_err());
    }

    #[test]
    fn the_prompt_follows_the_description_polarity() {
        assert!(build_prompt("pastel morning").contains("LIGHT MODE"));
        assert!(build_prompt("deep ocean").contains("DARK MODE"));
        assert!(build_prompt("neon rainbow").contains("CREATIVE MODE"));
        assert!(!build_prompt("forest").contains("CREATIVE MODE"));
        assert!(build_prompt("a \"quoted\" forest").contains("\"a \"quoted\" forest\""));
    }
}
