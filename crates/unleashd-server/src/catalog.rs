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

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct WireEntry<'a> {
    #[serde(flatten)]
    provider: &'a CatalogProvider,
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
            .map(|provider| WireEntry { provider, supports_required_mcp: provider.id != "opencode" })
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
    fn wire_catalog_drops_aliases_and_flags_required_mcp() {
        let response = catalog_json_response();
        let providers = response["providers"].as_array().unwrap();
        assert_eq!(providers.len(), PROVIDER_ORDER.len());
        assert_eq!(providers[0]["id"], "claude");
        assert!(providers.iter().all(|p| p.get("aliases").is_none() && p.get("defaultModelId").is_some()));
        let opencode = providers.iter().find(|p| p["id"] == "opencode").unwrap();
        assert_eq!(opencode["supportsRequiredMcp"], false);
        assert_eq!(response["revision"].as_str().unwrap().len(), 16);
    }
}
