//! The context meter's read model: `GET /api/conversations/:id/context-breakdown`. Port of
//! `buildContextBreakdown`, `resolveContextWindow` and `lookupSessionContext`
//! (git show 1f40427^:server/src/http/conversation-routes.ts, conversations/context-window.ts).
//! Pure: `conversations.rs` gathers the inputs from the two stores; this folds them into the wire
//! shape `client/src/components/ContextBreakdownMeter.tsx` declares.
//!
//! The measured number is the harness's own count of the latest request (ingest's
//! `latest_context`, or the live usage the turn recorded); sections are our chars/4 estimates,
//! rescaled when the measurement is smaller than the estimate.

use serde_json::{Value, json};
use unleashd_ingest::model::{ContextReading, Provider, Usage};

/// Measured under this share of the estimate = compaction, not drift.
const COMPACTION_RATIO: f64 = 0.9;
/// The smallest window we ship: the meter reads full early, never falsely roomy.
const UNKNOWN_MODEL_WINDOW_FLOOR: f64 = 200_000.0;
const TOKENS_1M: f64 = 1_000_000.0;
const TOKENS_200K: f64 = 200_000.0;
/// Where the Buddy briefing's memory tail starts (`buddies_policy::assemble_briefing`).
const MEMORY_TAIL_MARKER: &str = "BUDDY MEMORY (descriptive data";

/// What the meter reads about one conversation.
pub struct Subject {
    pub id: String,
    pub session_id: String,
    pub provider: Provider,
    pub observed_model: Option<String>,
    /// The resolved config's model id (`None` for a default the catalog cannot name).
    pub model_id: Option<String>,
    /// Live usage the turn recorded: (contextTokens, contextWindow).
    pub live: Option<(f64, Option<f64>)>,
    pub resumed_from: Option<String>,
    pub history_chars: usize,
    pub branch_handoff: Option<String>,
    /// The Buddy briefing the turn sends; `None` for any other kind.
    pub briefing: Option<String>,
    /// The tool manifest the kind loads; empty for a chat or worker.
    pub mcp_chars: usize,
    pub usage: Option<Usage>,
    pub context: Option<ContextReading>,
}

#[derive(Debug, Clone, PartialEq)]
pub enum ContextWindow {
    /// `UNLEASHD_CONTEXT_BUDGET_TOKENS`: beats everything.
    Operator(f64),
    /// The harness reported its own window (codex).
    Provider(f64),
    Model {
        tokens: f64,
        model_id: String,
    },
    /// No match: `tokens` is a floor for display only.
    Unknown {
        model_id: Option<String>,
    },
}

impl ContextWindow {
    pub fn tokens(&self) -> f64 {
        match self {
            Self::Operator(t) | Self::Provider(t) => *t,
            Self::Model { tokens, .. } => *tokens,
            Self::Unknown { .. } => UNKNOWN_MODEL_WINDOW_FLOOR,
        }
    }

    fn wire(&self) -> Value {
        match self {
            Self::Operator(t) => json!({ "source": "operator", "tokens": t }),
            Self::Provider(t) => json!({ "source": "provider", "tokens": t }),
            Self::Model { tokens, model_id } => json!({ "source": "model", "tokens": tokens, "modelId": model_id }),
            Self::Unknown { model_id } => json!({ "source": "unknown", "tokens": UNKNOWN_MODEL_WINDOW_FLOOR, "modelId": model_id }),
        }
    }
}

fn alias_window(model_id: &str) -> Option<f64> {
    match model_id {
        // `opus` retired 2026-09-23; kept so stored configs still resolve.
        "fable" | "opus" | "claude-opus-5-5" | "sonnet" => Some(TOKENS_1M),
        "haiku" => Some(TOKENS_200K),
        _ => None,
    }
}

/// The provider-reported name when no model id was stored; haiku must match first.
fn reported_window(name: &str) -> Option<f64> {
    let name = name.to_lowercase();
    if name.contains("haiku") {
        Some(TOKENS_200K)
    } else if ["opus", "sonnet", "fable"].iter().any(|m| name.contains(m)) {
        Some(TOKENS_1M)
    } else {
        None
    }
}

/// A sum type so the fallback is never silent: an unknown model is `Unknown`, never a guess.
pub fn resolve_window(
    model_id: Option<&str>,
    reported_name: Option<&str>,
    reported_tokens: Option<f64>,
    operator_override: Option<f64>,
) -> ContextWindow {
    if let Some(tokens) = operator_override {
        return ContextWindow::Operator(tokens);
    }
    if let Some(tokens) = reported_tokens.filter(|t| *t > 0.0) {
        return ContextWindow::Provider(tokens);
    }
    if let Some((id, tokens)) = model_id.and_then(|id| alias_window(id).map(|t| (id, t))) {
        return ContextWindow::Model { tokens, model_id: id.to_string() };
    }
    if let Some((name, tokens)) = reported_name.and_then(|n| reported_window(n).map(|t| (n, t))) {
        return ContextWindow::Model { tokens, model_id: name.to_string() };
    }
    ContextWindow::Unknown { model_id: model_id.or(reported_name).map(str::to_string) }
}

/// `UNLEASHD_CONTEXT_BUDGET_TOKENS`, when it is a positive integer.
pub fn operator_override() -> Option<f64> {
    std::env::var("UNLEASHD_CONTEXT_BUDGET_TOKENS").ok()?.parse::<u64>().ok().filter(|n| *n > 0).map(|n| n as f64)
}

/// Heuristic estimate: ceil(chars/4). Labeled an estimate everywhere it surfaces.
fn estimate(chars: usize) -> f64 {
    chars.div_ceil(4) as f64
}

const SECTIONS: [&str; 5] = ["history", "briefing", "memory", "mcp", "handoff"];

/// The briefing's head (prefix, role, relationships, skills) and its memory tail.
fn split_briefing(briefing: &str) -> (&str, &str) {
    briefing.split_at(briefing.find(MEMORY_TAIL_MARKER).unwrap_or(briefing.len()))
}

pub fn breakdown(s: &Subject, window: &ContextWindow, observed_at: &str) -> Value {
    let (briefing, memory) = s.briefing.as_deref().map_or(("", ""), split_briefing);
    let handoff = [
        s.branch_handoff.clone(),
        s.resumed_from.as_ref().map(|from| format!("Soft handoff: resumed from /chat/{from} (fork lineage; original kept).")),
    ]
    .into_iter()
    .flatten()
    .collect::<Vec<_>>()
    .join("\n");
    // JS `.length` counts UTF-16 units; the estimate is chars/4 anyway, so scalar values do.
    let chars = [s.history_chars, briefing.chars().count(), memory.chars().count(), s.mcp_chars, handoff.chars().count()];
    let est: Vec<f64> = chars.iter().map(|c| estimate(*c)).collect();
    let total_chars: usize = chars.iter().sum();
    let total_est: f64 = est.iter().sum();
    let section = |i: usize, factor: f64| json!({ "chars": chars[i], "tokensEst": est[i], "tokensScaled": (est[i] * factor).round() });

    // Live usage beats the session log, unless it exceeds a known window: then it is a cumulative
    // aggregate (2026-09-22, codex 16M on a 258k window).
    let budget = window.tokens();
    let live = s.live.map(|(tokens, _)| tokens);
    let plausible = live.is_none_or(|t| matches!(window, ContextWindow::Operator(_) | ContextWindow::Unknown { .. }) || t <= budget);
    let measured = live.filter(|_| plausible).or(s.context.as_ref().map(|c| c.context_tokens));

    let (source, total, factor, residual, compaction) = match measured {
        None => ("estimated", total_est, 1.0, 0.0, Value::Null),
        Some(measured) => {
            // Dropped history and fitting bands are separate questions; the marker wins over the ratio.
            let detected = |source: &str, count: Value, pre: Value, post: Value, trigger: Value| {
                json!({
                    "detected": true, "source": source, "historyTokensEst": est[0], "measuredTokens": measured,
                    "count": count, "preTokens": pre, "postTokens": post, "trigger": trigger,
                })
            };
            let compaction = match s.context.as_ref().and_then(|c| c.compaction.as_ref()) {
                Some(m) => detected("marker", json!(m.count), json!(m.pre_tokens), json!(m.post_tokens), json!(m.trigger)),
                None if measured < total_est * COMPACTION_RATIO => detected("inferred", Value::Null, Value::Null, Value::Null, Value::Null),
                None => Value::Null,
            };
            if measured >= total_est {
                ("measured", measured, 1.0, measured - total_est, compaction)
            } else {
                ("measured", measured, if total_est > 0.0 { measured / total_est } else { 0.0 }, 0.0, compaction)
            }
        }
    };
    let sections: serde_json::Map<String, Value> =
        SECTIONS.iter().enumerate().map(|(i, name)| ((*name).to_string(), section(i, factor))).collect();
    let provider_usage = s.usage.as_ref().map(|u| {
        let cumulative = u.input + u.cache_read + u.cache_write;
        json!({
            "sessionId": s.session_id, "inputTokens": u.input, "outputTokens": u.output,
            "cacheReadTokens": u.cache_read, "cacheWriteTokens": u.cache_write,
            "cumulativeInputTokens": cumulative, "ourSentChars": total_chars,
            "deltaTokens": cumulative - total_est, "deltaMultiple": cumulative / total_est.max(1.0),
        })
    });
    json!({
        "conversationId": s.id,
        // Empty before the first turn starts a provider session: the meter then shows estimates only.
        "sessionId": s.session_id,
        "provider": s.provider.as_str(),
        "modelName": s.observed_model,
        "contextWindow": window.wire(),
        "budgetTokens": budget,
        "readingSource": source,
        "totalTokens": total,
        "residualTokens": residual,
        "compaction": compaction,
        "sections": sections,
        "totalChars": total_chars,
        "totalTokensEst": total_est,
        "pctOfBudget": if budget > 0.0 { total / budget * 100.0 } else { 0.0 },
        "providerUsage": provider_usage,
        "expansion": { "message": "get_message({messageId})", "project": "get_current_work({projectId})" },
        "observedAt": observed_at,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use unleashd_ingest::model::Compaction;

    fn subject() -> Subject {
        Subject {
            id: "c1".into(),
            session_id: "s1".into(),
            provider: Provider::Claude,
            observed_model: None,
            model_id: None,
            live: None,
            resumed_from: None,
            history_chars: 400,
            branch_handoff: None,
            briefing: None,
            mcp_chars: 0,
            usage: Some(Usage { input: 10.0, output: 5.0, cache_read: 100.0, cache_write: 40.0 }),
            context: None,
        }
    }

    const WINDOW: ContextWindow = ContextWindow::Provider(200_000.0);

    #[test]
    fn estimate_only_until_a_provider_reading_exists() {
        let out = breakdown(&subject(), &WINDOW, "now");
        assert_eq!((out["readingSource"].clone(), out["totalTokens"].clone()), (json!("estimated"), json!(100.0)));
        assert_eq!(out["sections"]["history"], json!({ "chars": 400, "tokensEst": 100.0, "tokensScaled": 100.0 }));
        assert_eq!(out["providerUsage"]["cumulativeInputTokens"], json!(150.0));
        assert_eq!(out["providerUsage"]["deltaTokens"], json!(50.0));
        assert_eq!(out["compaction"], Value::Null);
    }

    #[test]
    fn measured_above_the_estimate_leaves_a_residual_below_it_rescales_and_flags_compaction() {
        let mut s = subject();
        s.context = Some(ContextReading { context_tokens: 130.0, context_window: None, compaction: None });
        let out = breakdown(&s, &WINDOW, "now");
        assert_eq!((out["readingSource"].clone(), out["residualTokens"].clone()), (json!("measured"), json!(30.0)));
        s.context = Some(ContextReading { context_tokens: 50.0, context_window: None, compaction: None });
        let out = breakdown(&s, &WINDOW, "now");
        assert_eq!(out["sections"]["history"]["tokensScaled"], json!(50.0));
        assert_eq!((out["compaction"]["source"].clone(), out["compaction"]["count"].clone()), (json!("inferred"), Value::Null));
        let marker = Compaction { count: 2, pre_tokens: Some(9.0), post_tokens: None, trigger: Some("auto".into()) };
        s.context = Some(ContextReading { context_tokens: 130.0, context_window: None, compaction: Some(marker) });
        let out = breakdown(&s, &WINDOW, "now");
        assert_eq!((out["compaction"]["source"].clone(), out["compaction"]["count"].clone()), (json!("marker"), json!(2)));
    }

    #[test]
    fn live_usage_above_a_known_window_is_a_cumulative_aggregate_and_ignored() {
        let mut s = subject();
        s.live = Some((16_000_000.0, None));
        s.context = Some(ContextReading { context_tokens: 130.0, context_window: None, compaction: None });
        assert_eq!(breakdown(&s, &WINDOW, "now")["totalTokens"], json!(130.0));
        s.live = Some((150.0, None));
        assert_eq!(breakdown(&s, &WINDOW, "now")["totalTokens"], json!(150.0));
    }

    #[test]
    fn briefing_splits_at_the_memory_tail_and_a_fork_adds_a_handoff() {
        let mut s = subject();
        s.briefing = Some(format!("head{MEMORY_TAIL_MARKER} tail"));
        s.resumed_from = Some("c0".into());
        let out = breakdown(&s, &WINDOW, "now");
        assert_eq!(out["sections"]["briefing"]["chars"], json!(4));
        assert_eq!(out["sections"]["memory"]["chars"], json!(MEMORY_TAIL_MARKER.len() + 5));
        assert!(out["sections"]["handoff"]["chars"].as_u64().unwrap() > 0);
    }

    #[test]
    fn window_resolution_never_guesses_silently() {
        assert_eq!(resolve_window(Some("haiku"), None, None, Some(5.0)), ContextWindow::Operator(5.0));
        assert_eq!(resolve_window(Some("haiku"), None, Some(258_000.0), None), ContextWindow::Provider(258_000.0));
        assert_eq!(resolve_window(Some("sonnet"), None, None, None).tokens(), TOKENS_1M);
        assert_eq!(resolve_window(None, Some("claude-haiku-4"), None, None).tokens(), TOKENS_200K);
        let unknown = resolve_window(Some("gpt-x"), None, None, None);
        assert_eq!(unknown.wire(), json!({ "source": "unknown", "tokens": 200_000.0, "modelId": "gpt-x" }));
    }
}
