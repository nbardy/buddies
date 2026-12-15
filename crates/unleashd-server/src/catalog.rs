//! The provider & model catalog, read from the same generated module the TypeScript side imports
//! (`shared/src/generated/catalog.ts`), so the two servers share one source. Port of
//! `shared/src/model-catalog.ts` and `server/src/providers/catalog-service.ts`.

// Pattern: one-type-source (docs/patterns.md#one-type-source)

use regex::Regex;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::sync::LazyLock;

/// The generated module: a header, `... CatalogProvider[] = [`, a JSON array, then `];`.
const SOURCE: &str = include_str!("../../../shared/src/generated/catalog.ts");

/// `ProviderSchema.options` order: the wire lists providers in this order, not the file's.
const PROVIDER_ORDER: [&str; 7] = ["claude", "codex", "opencode", "gemini", "cursor", "muse", "pi"];

/// "provider/model" ids for providers that accept ad-hoc models (`DYNAMIC_MODEL_ID_REGEX`).
static DYNAMIC_MODEL_ID: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?i)^[a-z0-9][a-z0-9._-]*(?:/[a-z0-9][a-z0-9._:+-]*)+$").expect("valid regex"));

// Field order is the TS key order: the revision hashes this serialization, and it matches the TS
// server's `JSON.stringify` byte for byte only while the order does.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Reasoning {
    pub levels: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_effort: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CatalogModel {
    pub id: String,
    pub display_name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reasoning: Option<Reasoning>,
}

/// One provider as `catalog.jsonc` writes it. Serializes as the wire's `ProviderCatalogEntry`
/// minus `supportsRequiredMcp`: aliases are a server-side lookup, never sent.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CatalogProvider {
    pub id: String,
    pub display_name: String,
    pub short_name: String,
    pub models: Vec<CatalogModel>,
    pub default_model_id: String,
    #[serde(default)]
    pub supports_dynamic_models: bool,
    /// Retired / shorthand id → current catalog id.
    #[serde(default, skip_serializing)]
    pub aliases: HashMap<String, String>,
}

/// The array literal of the generated module. Its first `[` is in the type annotation
/// (`CatalogProvider[]`), so the array starts at `= [`.
fn parse(source: &str) -> Result<Vec<CatalogProvider>, String> {
    let start = source.find("= [").ok_or("catalog.ts: no `= [`")? + 2;
    let end = source.rfind(']').filter(|&end| end > start).ok_or("catalog.ts: no closing `]`")? + 1;
    let mut providers: Vec<CatalogProvider> = serde_json::from_str(&source[start..end]).map_err(|e| format!("catalog.ts: {e}"))?;
    let rank = |id: &str| PROVIDER_ORDER.iter().position(|p| *p == id).unwrap_or(PROVIDER_ORDER.len());
    providers.sort_by_key(|p| rank(p.id.as_str()));
    Ok(providers)
}

static CATALOG: LazyLock<Vec<CatalogProvider>> =
    LazyLock::new(|| parse(SOURCE).expect("the generated catalog parses (guard: catalog::tests)"));

/// Every provider, in `ProviderSchema` order.
pub fn catalog() -> &'static [CatalogProvider] {
    &CATALOG
}

pub fn provider_entry(provider: &str) -> Option<&'static CatalogProvider> {
    catalog().iter().find(|p| p.id == provider)
}

pub fn default_model(provider: &str) -> Option<&'static str> {
    provider_entry(provider).map(|p| p.default_model_id.as_str())
}

/// Collapse a retired/shorthand id onto the current catalog id.
pub fn normalize_model_id(provider: &str, model: &str) -> String {
    provider_entry(provider).and_then(|p| p.aliases.get(model)).map_or_else(|| model.to_string(), String::clone)
}

/// `isModelIdValidForProvider`: an empty id is "no choice" (valid); an unknown provider is not.
pub fn is_model_valid(provider: &str, model: &str) -> bool {
    let Some(entry) = provider_entry(provider) else { return false };
    if model.is_empty() {
        return true;
    }
    let canonical = entry.aliases.get(model).map_or(model, String::as_str);
    if entry.supports_dynamic_models {
        return DYNAMIC_MODEL_ID.is_match(canonical);
    }
    entry.models.iter().any(|m| m.id == canonical)
}

// Pattern: model-family (docs/patterns.md#model-family)
/// A model id's family and version: its dash-separated segments with each run of numeric segments
/// (`6.3`, `5-5`) replaced by `#`, and those numbers in order. `None` for an id with no version.
/// `gpt-6.3-astra` and `gpt-6-astra` are `gpt-#-astra`; `claude-opus-5-5` is `claude-opus-#`.
/// THE one definition of "family" (the picker's latest-only list, Buddy auto-latest); the client
/// reads it off the wire (`supersededBy`). Fix-guard: the picker's codex-only regex was a second,
/// narrower copy, and nothing moved a Buddy pinned to gpt-6.2-astra when 6.3 shipped (the owner
/// re-pinned 36 Buddies by hand, 2026-12-15). Guard: tests::families_roll_to_the_newest_member.
fn family_of(model_id: &str) -> Option<(String, Vec<u64>)> {
    let numeric = |s: &str| !s.is_empty() && s.split('.').all(|p| !p.is_empty() && p.bytes().all(|b| b.is_ascii_digit()));
    let (mut key, mut version, mut in_version) = (Vec::new(), Vec::new(), false);
    for segment in model_id.split('-') {
        if numeric(segment) {
            version.extend(segment.split('.').map(|p| p.parse::<u64>().unwrap_or(u64::MAX)));
            if !in_version {
                key.push("#");
            }
            in_version = true;
        } else {
            key.push(segment);
            in_version = false;
        }
    }
    (!version.is_empty()).then(|| (key.join("-"), version))
}

/// Version order with missing parts as 0 (`6` == `6.0` < `6.1`).
fn newer(a: &[u64], b: &[u64]) -> bool {
    let at = |v: &[u64], i: usize| v.get(i).copied().unwrap_or(0);
    (0..a.len().max(b.len())).map(|i| at(a, i).cmp(&at(b, i))).find(|o| o.is_ne()) == Some(std::cmp::Ordering::Greater)
}

/// The newest catalog model of `model_id`'s family, when it is not `model_id` itself. The id need
/// not be in the catalog: a retired family member rolls onto the current one too.
pub fn superseded_by(provider: &str, model_id: &str) -> Option<&'static CatalogModel> {
    let (family, version) = family_of(model_id)?;
    let mut best: Option<(&CatalogModel, Vec<u64>)> = None;
    for model in &provider_entry(provider)?.models {
        let Some((_, v)) = family_of(&model.id).filter(|(f, _)| *f == family) else { continue };
        if best.as_ref().is_none_or(|(_, b)| newer(&v, b)) {
            best = Some((model, v));
        }
    }
    best.filter(|(model, v)| model.id != model_id && newer(v, &version)).map(|(model, _)| model)
}

/// `effort` on `to`: itself when `to` offers it, else the level nearest it along `from`'s levels
/// (lower first on a tie) that `to` offers; `None` when no level is shared (the model's default).
pub fn nearest_effort(from: Option<&CatalogModel>, to: &CatalogModel, effort: &str) -> Option<String> {
    let offered = to.reasoning.as_ref().map(|r| r.levels.as_slice()).unwrap_or_default();
    if offered.iter().any(|l| l == effort) {
        return Some(effort.to_string());
    }
    let ladder = from.and_then(|m| m.reasoning.as_ref()).map(|r| r.levels.as_slice()).unwrap_or_default();
    let at = ladder.iter().position(|l| l == effort)?;
    (1..ladder.len())
        .flat_map(|d| [at.checked_sub(d), Some(at + d)])
        .flatten()
        .filter_map(|i| ladder.get(i))
        .find(|l| offered.contains(l))
        .cloned()
}

pub fn model_entry(provider: &str, model_id: &str) -> Option<&'static CatalogModel> {
    provider_entry(provider)?.models.iter().find(|m| m.id == model_id)
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct WireModel<'a> {
    #[serde(flatten)]
    model: &'a CatalogModel,
    /// The newest model of this one's family, when that is another model (`superseded_by`).
    #[serde(skip_serializing_if = "Option::is_none")]
    superseded_by: Option<&'a str>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct WireEntry<'a> {
    id: &'a str,
    display_name: &'a str,
    short_name: &'a str,
    models: Vec<WireModel<'a>>,
    default_model_id: &'a str,
    supports_dynamic_models: bool,
    supports_required_mcp: bool,
}

/// `GET /api/provider-catalog`: `{ revision, providers }`, the revision being the first 16 hex
/// digits of the SHA-256 of the providers' JSON, as `catalogRevision` computes it.
pub fn catalog_json_response() -> &'static Value {
    static RESPONSE: LazyLock<Value> = LazyLock::new(|| {
        let providers: Vec<WireEntry> = catalog()
            .iter()
            // agent-cli `mcpCapability`: every harness enforces required MCP except OpenCode
            // (inject only). Keep in step with vendor/agent-cli-tool/src/harnesses/*.ts.
            .map(|provider| WireEntry {
                id: &provider.id,
                display_name: &provider.display_name,
                short_name: &provider.short_name,
                models: provider
                    .models
                    .iter()
                    .map(|model| WireModel { model, superseded_by: superseded_by(&provider.id, &model.id).map(|m| m.id.as_str()) })
                    .collect(),
                default_model_id: &provider.default_model_id,
                supports_dynamic_models: provider.supports_dynamic_models,
                supports_required_mcp: provider.id != "opencode",
            })
            .collect();
        let serialized = serde_json::to_string(&providers).expect("catalog serializes");
        let revision: String = Sha256::digest(serialized.as_bytes()).iter().take(8).map(|b| format!("{b:02x}")).collect();
        json!({ "revision": revision, "providers": providers })
    });
    &RESPONSE
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn generated_module_parses_every_provider_in_schema_order() {
        let ids: Vec<&str> = catalog().iter().map(|p| p.id.as_str()).collect();
        assert_eq!(ids, PROVIDER_ORDER);
        for provider in catalog() {
            assert!(!provider.models.is_empty(), "{} has no models", provider.id);
            assert!(
                provider.models.iter().any(|m| m.id == provider.default_model_id),
                "{}'s default model is not in its list",
                provider.id
            );
            assert_eq!(default_model(&provider.id), Some(provider.default_model_id.as_str()));
        }
        assert!(provider_entry("nope").is_none());
    }

    #[test]
    fn aliases_resolve_to_catalog_ids() {
        assert_eq!(normalize_model_id("claude", "sonnet"), "claude-sonnet-5-5");
        assert_eq!(normalize_model_id("cursor", "composer-2"), "composer-2.5");
        assert_eq!(normalize_model_id("claude", "unaliased"), "unaliased");
        assert!(is_model_valid("claude", "sonnet"));
        assert!(is_model_valid("gemini", "gemini-2.5-pro"));
        assert!(!is_model_valid("claude", "gpt-made-up"));
        assert!(!is_model_valid("unknown", "sonnet"));
        assert!(is_model_valid("claude", ""));
    }

    #[test]
    fn dynamic_providers_accept_path_style_ids_only() {
        assert!(is_model_valid("pi", "openrouter/openai/gpt-5"));
        assert!(is_model_valid("opencode", "Anthropic/Claude:beta+1"));
        assert!(!is_model_valid("pi", "no-slash"));
        assert!(!is_model_valid("pi", "trailing/"));
        assert!(!is_model_valid("opencode", "a/-leading-dash"));
        // A static provider never takes an ad-hoc id, slash or not.
        assert!(!is_model_valid("claude", "anthropic/claude-x"));
    }

    #[test]
    fn families_roll_to_the_newest_member() {
        assert_eq!(family_of("gpt-6.3-astra"), Some(("gpt-#-astra".into(), vec![6, 3])));
        assert_eq!(family_of("gpt-6-astra"), Some(("gpt-#-astra".into(), vec![6])));
        assert_eq!(family_of("claude-opus-5-5"), Some(("claude-opus-#".into(), vec![5, 5])));
        assert_eq!(family_of("opencode/kimi-k2.5-free"), None);
        let latest = |p, m| superseded_by(p, m).map(|m| m.id.as_str());
        for older in ["gpt-6.2-astra", "gpt-6-astra", "gpt-6.1-astra"] {
            assert_eq!(latest("codex", older), Some("gpt-6.3-astra"), "{older}");
        }
        assert_eq!(latest("codex", "gpt-6.3-astra"), None);
        assert_eq!(latest("codex", "gpt-5.4-mini"), None, "a family of one");
        assert_eq!(latest("claude", "claude-fable-5-1"), Some("claude-fable-5-2"));
        assert_eq!(latest("claude", "claude-opus-5-5"), None, "Opus is not Fable");
        // Effort: kept when offered, else the nearest offered level along the old ladder.
        let (old, new) = (model_entry("codex", "gpt-6-astra"), model_entry("codex", "gpt-6.3-astra").unwrap());
        assert_eq!(nearest_effort(old, new, "high").as_deref(), Some("high"));
        assert_eq!(nearest_effort(old, new, "minimal").as_deref(), Some("low"));
        assert_eq!(nearest_effort(None, new, "minimal"), None);
        assert!(newer(&[6, 10], &[6, 3]) && newer(&[6, 1], &[6]) && !newer(&[6], &[6, 0]));
    }

    /// A default that is not its family's newest is listed beside the newest in every picker
    /// (GPT-6.2 Astra beside 6.3, 2026-12-15): a release must move the default too.
    #[test]
    fn every_default_is_its_familys_newest() {
        for provider in catalog() {
            let stale = superseded_by(&provider.id, &provider.default_model_id).map(|m| m.id.as_str());
            assert_eq!(stale, None, "{}'s default {} has a newer family member", provider.id, provider.default_model_id);
        }
    }

    #[test]
    fn wire_catalog_drops_aliases_and_flags_required_mcp() {
        let response = catalog_json_response();
        let providers = response["providers"].as_array().unwrap();
        assert_eq!(providers.len(), PROVIDER_ORDER.len());
        assert_eq!(providers[0]["id"], "claude");
        assert!(providers.iter().all(|p| p.get("aliases").is_none() && p.get("defaultModelId").is_some()));
        let opencode = providers.iter().find(|p| p["id"] == "opencode").unwrap();
        assert_eq!(opencode["supportsRequiredMcp"], false);
        assert_eq!(response["revision"].as_str().unwrap().len(), 16);
        let codex = providers.iter().find(|p| p["id"] == "codex").unwrap();
        let model = |id: &str| codex["models"].as_array().unwrap().iter().find(|m| m["id"] == id).unwrap().clone();
        assert_eq!(model("gpt-6.2-astra")["supersededBy"], "gpt-6.3-astra");
        assert!(model("gpt-6.3-astra").get("supersededBy").is_none());
    }
}
