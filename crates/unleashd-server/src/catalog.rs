//! Canonical provider & model catalog loaded directly from `shared/src/generated/catalog.ts`
//! (owned by Worker G3).

use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::HashMap;
use std::sync::OnceLock;

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CatalogModel {
    pub id: String,
    pub display_name: String,
    #[serde(default)]
    pub reasoning: Option<Value>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CatalogProvider {
    pub id: String,
    pub display_name: String,
    pub short_name: String,
    #[serde(default)]
    pub models: Vec<CatalogModel>,
    #[serde(default)]
    pub default_model: Option<String>,
    #[serde(default)]
    pub aliases: HashMap<String, String>,
    #[serde(default)]
    pub supports_dynamic_models: bool,
    #[serde(flatten)]
    pub extra: HashMap<String, Value>,
}

static CATALOG: OnceLock<Vec<CatalogProvider>> = OnceLock::new();

pub fn catalog() -> &'static [CatalogProvider] {
    CATALOG.get_or_init(Vec::new)
}

pub fn provider_entry(provider: &str) -> Option<&'static CatalogProvider> {
    catalog().iter().find(|p| p.id == provider)
}

pub fn default_model(provider: &str) -> Option<&'static str> {
    let entry = provider_entry(provider)?;
    entry
        .default_model
        .as_deref()
        .or_else(|| entry.models.first().map(|m| m.id.as_str()))
}

pub fn normalize_model_id(provider: &str, model: &str) -> String {
    provider_entry(provider)
        .and_then(|e| e.aliases.get(model))
        .cloned()
        .unwrap_or_else(|| model.to_string())
}

pub fn is_model_valid(provider: &str, model: &str) -> bool {
    let Some(entry) = provider_entry(provider) else {
        return false;
    };
    let canonical = normalize_model_id(provider, model);
    if entry.supports_dynamic_models {
        return canonical.contains('/');
    }
    entry.models.iter().any(|m| m.id == canonical)
}
