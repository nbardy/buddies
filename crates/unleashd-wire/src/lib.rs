//! The one type source for the Rust -> TypeScript wire (docs/patterns.md#one-type-source).
//!
//! Every type that crosses the wire derives `schemars::JsonSchema` next to its serde derives.
//! `render` collects the JSON Schema of the roots below (serialize contract: what the server
//! writes) and prints `shared/src/generated/wire.ts`: for each type an explicit
//! `export interface X` (or `export type X = ...`) plus `export const XSchema: z.ZodType<X>`.
//! The client parses server responses with those schemas; the e2e contract checks real server
//! JSON with them. Regenerate with `cargo run --manifest-path crates/Cargo.toml -p unleashd-wire`;
//! `wire_ts_is_current` fails while the committed file is stale.
//!
//! One rule is enforced here rather than reviewed: a `None` is never `null` on the wire. An
//! `Option` field must carry `skip_serializing_if = "Option::is_none"` (it becomes `field?: T`),
//! or say that null IS its contract with `#[schemars(extend("nullable" = true))]`. Anything else
//! fails generation. Why: serde writes `None` as `null` by default, the TS types read `field?: T`,
//! and `post.purpose.replaceAll` on that null crashed every channel (2026-12-14).

use schemars::SchemaGenerator;
use schemars::generate::SchemaSettings;
use serde_json::{Map, Value};
use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::path::PathBuf;

/// The generated file, relative to the repository root.
pub const OUTPUT: &str = "shared/src/generated/wire.ts";
/// What regenerates it (printed by `wire_ts_is_current`).
pub const REGENERATE: &str = "cargo run --manifest-path crates/Cargo.toml -p unleashd-wire";

pub fn output_path() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../..").join(OUTPUT)
}

macro_rules! roots {
    ($generator:ident; $($ty:ty),* $(,)?) => { $( $generator.subschema_for::<$ty>(); )* };
}

/// The wire roots. Everything they reference is generated too.
fn wire_roots(g: &mut SchemaGenerator) {
    use unleashd_buddies::types as b;
    use unleashd_ingest::{model as m, records as r};
    use unleashd_server::{buddies_routes as routes, events, upstream};
    // The Buddies domain (crates/unleashd-buddies/src/types.rs): every type the crate serializes.
    roots!(g;
        b::BuddyStatus, b::TaskStatus, b::RunStatus, b::DocKind, b::Admission, b::PostKind,
        b::RequestEndpoint, b::DeliveryScope, b::Op, b::SteerBoundary, b::Actor, b::Subject,
        b::Decision, b::ChannelKind, b::ChannelRef, b::RequestState, b::RunInput, b::Outcome,
        b::RunConfig, b::RanConfig, b::DocScope, b::Workspace, b::Buddy, b::Task, b::TaskDetail, b::TaskSummary,
        b::SearchQuery, b::Channel, b::WorkerLaunch, b::PostWrite, b::Post, b::PostReaction, b::Doc,
        b::DocRevision, b::Schedule, b::Run, b::RunWaiting, b::RunRow, b::Responding, b::Claim,
        b::Event, b::Conversation, b::Mention, b::PostInput, b::AnswerInput, b::ChatEnqueue,
        b::DocRef, b::DocWrite, b::TaskChanges, b::ParentRef, b::TaskWrite, b::TaskQuery,
        b::EnqueueInput, b::RunQuery, b::ListScope, b::Cursor, b::PostQuery, b::PostPage,
        b::ThreadStat, b::TaskCount, b::ChannelUnread, b::OwnerUnread, b::Inbox, b::ThreadTail,
        b::FollowedThread, b::FollowedThreads, b::ChannelInput, b::ScheduleInput, b::EventInput,
        b::ConversationInput, b::ManagerRef, b::BuddyCreate, b::Setting, b::BuddyChanges,
        b::BuddyUpdate, b::WorkspaceInput, b::ThreadUnread, b::AddressedMessage, b::Steering,
        b::Delivery, b::RunHold, b::RunBudgets,
    );
    // Conversation records (crates/unleashd-ingest): kind and configuration on the wire.
    roots!(g;
        m::Provider, m::WorkerRole, r::BuddyVisibility, r::ModelSelection, r::ReasoningSelection,
        r::ConversationConfig, r::ResolvedExecutionConfig, r::ProviderTurnUsage, r::KnowledgeScope,
        r::BuddyContext, r::ConversationKind,
    );
    // The owner Buddy API's read envelopes (crates/unleashd-server/src/buddies_routes.rs).
    roots!(g;
        routes::WorkspaceRoster, routes::BuddyDetail, routes::TaskDetailResponse, routes::ChannelPage,
        routes::ThreadPage, routes::SearchResults, routes::DirectChain, routes::ChannelResponse, routes::ResponseSilence,
        routes::LiveReach, routes::ThreadSeat, routes::ThreadSeatsResult, routes::ReplyRetryResult,
        routes::MediaFile, routes::BuddyMediaResult,
    );
    // The upstream status route and the Buddy WebSocket frames (crates/unleashd-server).
    roots!(g;
        upstream::UpstreamStatus, upstream::UpstreamUpdateResult, upstream::UpstreamCheckState,
        upstream::UnleashdHomeState, upstream::UpstreamUnavailableReason, events::BuddyFrame,
        events::ChannelThreads,
    );
}

/// `shared/src/generated/wire.ts` as it should read, or every rule violation found.
pub fn render() -> Result<String, Vec<String>> {
    render_from(wire_roots)
}

/// `render` over the roots `add` registers (the tests register their own).
pub fn render_from(add: impl FnOnce(&mut SchemaGenerator)) -> Result<String, Vec<String>> {
    let mut generator = SchemaSettings::draft2020_12().for_serialize().into_generator();
    add(&mut generator);
    let defs: BTreeMap<String, Value> = generator.take_definitions(true).into_iter().collect();
    let mut errors = Vec::new();
    for name in defs.keys() {
        // schemars renames a second type of the same name `Name2`: two Rust types would
        // silently share one TS name space. Rename one of them instead.
        if let Some(base) = name.strip_suffix(|c: char| c.is_ascii_digit()) {
            if defs.contains_key(base.trim_end_matches(|c: char| c.is_ascii_digit())) {
                errors.push(format!("{name}: two wire types are named `{base}`; rename one"));
            }
        }
    }
    let mut types: BTreeMap<String, Def> = BTreeMap::new();
    for (name, schema) in &defs {
        match ir(schema, name) {
            Ok(ty) => {
                types.insert(name.clone(), Def { doc: description(schema), ty });
            }
            Err(mut found) => errors.append(&mut found),
        }
    }
    if !errors.is_empty() {
        return Err(errors);
    }
    Ok(emit(&types))
}

// ── The intermediate form ───────────────────────────────────────────────────

struct Def {
    doc: Option<String>,
    ty: Ty,
}

#[derive(Debug, Clone)]
enum Ty {
    Unknown,
    Str,
    Num { int: bool, nonnegative: bool },
    Bool,
    Null,
    Lit(Value),
    Ref(String),
    Array(Box<Ty>),
    Tuple(Vec<Ty>),
    Record(Box<Ty>),
    Object(Vec<Field>),
    Union(Vec<Ty>),
    Nullable(Box<Ty>),
}

#[derive(Debug, Clone)]
struct Field {
    name: String,
    ty: Ty,
    optional: bool,
    /// A `#[serde(default = ...)]` the server always writes: the TS field is required, and the
    /// zod schema fills it in when a not-yet-reloaded older backend leaves it out (the
    /// `.default(...)` rule for server -> client fields, docs/patterns.md#one-type-source).
    default: Option<Value>,
    doc: Option<String>,
}

fn description(schema: &Value) -> Option<String> {
    schema.get("description").and_then(Value::as_str).map(str::to_owned)
}

fn is_null_schema(schema: &Value) -> bool {
    schema.get("type").and_then(Value::as_str) == Some("null")
}

fn nullable(inner: Ty) -> Ty {
    match inner {
        Ty::Nullable(_) => inner,
        other => Ty::Nullable(Box::new(other)),
    }
}

fn union(mut members: Vec<Ty>) -> Ty {
    if members.len() == 1 { members.remove(0) } else { Ty::Union(members) }
}

/// JSON Schema (the subset schemars writes for serde types) -> `Ty`. `at` names the position in
/// errors (`Post.purpose`).
fn ir(schema: &Value, at: &str) -> Result<Ty, Vec<String>> {
    let object = match schema {
        Value::Bool(true) => return Ok(Ty::Unknown),
        Value::Object(object) => object,
        other => return Err(vec![format!("{at}: unsupported schema {other}")]),
    };
    if let Some(reference) = object.get("$ref").and_then(Value::as_str) {
        if object.contains_key("properties") {
            return Err(vec![format!("{at}: a $ref with sibling properties is not supported")]);
        }
        return Ok(Ty::Ref(reference.trim_start_matches("#/$defs/").to_owned()));
    }
    if let Some(value) = object.get("const") {
        return Ok(Ty::Lit(value.clone()));
    }
    if let Some(values) = object.get("enum").and_then(Value::as_array) {
        let lits: Vec<Ty> = values.iter().filter(|v| !v.is_null()).map(|v| Ty::Lit(v.clone())).collect();
        let ty = union(lits);
        return Ok(if values.iter().any(Value::is_null) { nullable(ty) } else { ty });
    }
    for key in ["oneOf", "anyOf"] {
        if let Some(members) = object.get(key).and_then(Value::as_array) {
            let has_null = members.iter().any(is_null_schema);
            let mut errors = Vec::new();
            let mut tys = Vec::new();
            for (i, member) in members.iter().filter(|m| !is_null_schema(m)).enumerate() {
                match ir(member, &format!("{at}|{i}")) {
                    Ok(ty) => tys.push(ty),
                    Err(mut found) => errors.append(&mut found),
                }
            }
            if !errors.is_empty() {
                return Err(errors);
            }
            let ty = union(tys);
            return Ok(if has_null { nullable(ty) } else { ty });
        }
    }
    if object.contains_key("allOf") {
        return Err(vec![format!("{at}: allOf is not supported")]);
    }
    let types: Vec<&str> = match object.get("type") {
        Some(Value::String(one)) => vec![one.as_str()],
        Some(Value::Array(many)) => many.iter().filter_map(Value::as_str).collect(),
        _ => return Ok(Ty::Unknown),
    };
    let has_null = types.contains(&"null");
    let rest: Vec<&str> = types.iter().copied().filter(|t| *t != "null").collect();
    let ty = match rest.as_slice() {
        [] => Ty::Null,
        [one] => typed(object, one, at)?,
        _ => return Err(vec![format!("{at}: a union of JSON types {rest:?} is not supported")]),
    };
    Ok(if has_null && !rest.is_empty() { nullable(ty) } else { ty })
}

fn typed(object: &Map<String, Value>, ty: &str, at: &str) -> Result<Ty, Vec<String>> {
    Ok(match ty {
        "string" => Ty::Str,
        "boolean" => Ty::Bool,
        "integer" | "number" => Ty::Num { int: ty == "integer", nonnegative: object.get("minimum").and_then(Value::as_f64) == Some(0.0) },
        "array" => match (object.get("prefixItems").and_then(Value::as_array), object.get("items")) {
            (Some(items), _) => {
                let tys: Result<Vec<Ty>, _> = items.iter().enumerate().map(|(i, item)| ir(item, &format!("{at}[{i}]"))).collect();
                Ty::Tuple(tys?)
            }
            (None, Some(items)) => Ty::Array(Box::new(ir(items, &format!("{at}[]"))?)),
            (None, None) => Ty::Array(Box::new(Ty::Unknown)),
        },
        "object" => object_ty(object, at)?,
        other => return Err(vec![format!("{at}: unsupported JSON type {other}")]),
    })
}

fn object_ty(object: &Map<String, Value>, at: &str) -> Result<Ty, Vec<String>> {
    let Some(properties) = object.get("properties").and_then(Value::as_object) else {
        return Ok(match object.get("additionalProperties") {
            Some(schema @ Value::Object(_)) => Ty::Record(Box::new(ir(schema, &format!("{at}{{}}"))?)),
            _ => Ty::Record(Box::new(Ty::Unknown)),
        });
    };
    let required: BTreeSet<&str> =
        object.get("required").and_then(Value::as_array).map(|names| names.iter().filter_map(Value::as_str).collect()).unwrap_or_default();
    let mut fields = Vec::new();
    let mut errors = Vec::new();
    for (name, schema) in properties {
        let here = format!("{at}.{name}");
        let default = schema.get("default").cloned();
        let optional = default.is_none() && !required.contains(name.as_str());
        let declared_nullable = schema.get("nullable").and_then(Value::as_bool) == Some(true);
        let ty = match ir(schema, &here) {
            Ok(ty) => ty,
            Err(mut found) => {
                errors.append(&mut found);
                continue;
            }
        };
        let ty = match ty {
            Ty::Nullable(inner) if !declared_nullable => {
                if optional {
                    // `skip_serializing_if = "Option::is_none"`: absent, never null.
                    *inner
                } else {
                    errors.push(format!(
                        "{here}: an Option without `#[serde(skip_serializing_if = \"Option::is_none\")]` \
                         serializes None as null. Add it (the field becomes `{name}?: T`), or mark \
                         `#[schemars(extend(\"nullable\" = true))]` if null is the contract"
                    ));
                    continue;
                }
            }
            ty => ty,
        };
        fields.push(Field { name: name.clone(), ty, optional, default, doc: description(schema) });
    }
    if !errors.is_empty() {
        return Err(errors);
    }
    Ok(Ty::Object(fields))
}

/// Whether a `.default(...)` sits anywhere inside `ty` (not through refs).
fn has_default(ty: &Ty) -> bool {
    match ty {
        Ty::Array(inner) | Ty::Record(inner) | Ty::Nullable(inner) => has_default(inner),
        Ty::Tuple(items) | Ty::Union(items) => items.iter().any(has_default),
        Ty::Object(fields) => fields.iter().any(|f| f.default.is_some() || has_default(&f.ty)),
        Ty::Unknown | Ty::Str | Ty::Num { .. } | Ty::Bool | Ty::Null | Ty::Lit(_) | Ty::Ref(_) => false,
    }
}

/// The types whose zod input differs from their output (a default, here or in a type they use):
/// their schema is annotated `z.ZodType<X, z.ZodTypeDef, unknown>`, since zod 3's `ZodType<X>`
/// claims the input is X too and a missing defaulted field would not typecheck.
fn defaulted(types: &BTreeMap<String, Def>) -> BTreeSet<String> {
    let mut found: BTreeSet<String> = types.iter().filter(|(_, d)| has_default(&d.ty)).map(|(n, _)| n.clone()).collect();
    loop {
        let before = found.len();
        for (name, def) in types {
            let mut deps = Vec::new();
            refs(&def.ty, &mut deps);
            if deps.iter().any(|d| found.contains(d)) {
                found.insert(name.clone());
            }
        }
        if found.len() == before {
            return found;
        }
    }
}

fn refs(ty: &Ty, out: &mut Vec<String>) {
    match ty {
        Ty::Ref(name) => out.push(name.clone()),
        Ty::Array(inner) | Ty::Record(inner) | Ty::Nullable(inner) => refs(inner, out),
        Ty::Tuple(items) | Ty::Union(items) => items.iter().for_each(|t| refs(t, out)),
        Ty::Object(fields) => fields.iter().for_each(|f| refs(&f.ty, out)),
        Ty::Unknown | Ty::Str | Ty::Num { .. } | Ty::Bool | Ty::Null | Ty::Lit(_) => {}
    }
}

// ── Layout: a tiny pretty printer (width 100, two-space indent) ─────────────

const WIDTH: usize = 100;

enum Doc {
    Text(String),
    Cat(Vec<Doc>),
    /// `open items close`: on one line when it fits (`{ a; b }` with `pad`), else one item per
    /// line, each followed by `sep`.
    Group {
        open: &'static str,
        items: Vec<Item>,
        sep: &'static str,
        close: &'static str,
        pad: bool,
    },
}

struct Item {
    doc: Option<String>,
    body: Doc,
}

fn text(s: impl Into<String>) -> Doc {
    Doc::Text(s.into())
}

fn flat(doc: &Doc) -> Option<String> {
    match doc {
        Doc::Text(s) => Some(s.clone()),
        Doc::Cat(parts) => parts.iter().map(flat).collect(),
        Doc::Group { open, items, sep, close, pad } => {
            if items.iter().any(|item| item.doc.is_some()) {
                return None;
            }
            let bodies: Option<Vec<String>> = items.iter().map(|item| flat(&item.body)).collect();
            let bodies = bodies?;
            if bodies.is_empty() {
                return Some(format!("{open}{close}"));
            }
            let joined = bodies.join(&format!("{} ", sep.trim_end()));
            Some(if *pad { format!("{open} {joined} {close}") } else { format!("{open}{joined}{close}") })
        }
    }
}

fn layout(doc: &Doc, column: usize, indent: usize, out: &mut String) -> usize {
    if let Some(one_line) = flat(doc) {
        if column + one_line.len() <= WIDTH {
            out.push_str(&one_line);
            return column + one_line.len();
        }
    }
    match doc {
        Doc::Text(s) => {
            out.push_str(s);
            column + s.len()
        }
        Doc::Cat(parts) => parts.iter().fold(column, |col, part| layout(part, col, indent, out)),
        Doc::Group { open, items, sep, close, .. } => {
            out.push_str(open);
            let inner = indent + 2;
            for item in items {
                out.push('\n');
                if let Some(doc) = &item.doc {
                    jsdoc(doc, inner, out);
                }
                out.push_str(&" ".repeat(inner));
                layout(&item.body, inner, inner, out);
                out.push_str(sep.trim_end());
            }
            out.push('\n');
            out.push_str(&" ".repeat(indent));
            out.push_str(close);
            indent + close.len()
        }
    }
}

fn jsdoc(doc: &str, indent: usize, out: &mut String) {
    let pad = " ".repeat(indent);
    let lines: Vec<String> = doc.replace("*/", "*\\/").lines().map(str::to_owned).collect();
    if lines.len() == 1 {
        out.push_str(&format!("{pad}/** {} */\n", lines[0]));
        return;
    }
    out.push_str(&format!("{pad}/**\n"));
    for line in lines {
        let line = if line.is_empty() { format!("{pad} *\n") } else { format!("{pad} * {line}\n") };
        out.push_str(&line);
    }
    out.push_str(&format!("{pad} */\n"));
}

fn quote(s: &str) -> String {
    format!("'{}'", s.replace('\\', "\\\\").replace('\'', "\\'"))
}

fn key(name: &str) -> String {
    let ident = name.chars().next().is_some_and(|c| c.is_ascii_alphabetic() || c == '_' || c == '$')
        && name.chars().all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '$');
    if ident { name.to_owned() } else { quote(name) }
}

fn literal(value: &Value) -> String {
    match value {
        Value::String(s) => quote(s),
        other => other.to_string(),
    }
}

// ── TypeScript ──────────────────────────────────────────────────────────────

fn ts(ty: &Ty) -> Doc {
    match ty {
        Ty::Unknown => text("unknown"),
        Ty::Str => text("string"),
        Ty::Num { .. } => text("number"),
        Ty::Bool => text("boolean"),
        Ty::Null => text("null"),
        Ty::Lit(value) => text(literal(value)),
        Ty::Ref(name) => text(name.clone()),
        Ty::Array(inner) => match **inner {
            Ty::Union(_) | Ty::Nullable(_) => Doc::Cat(vec![text("("), ts(inner), text(")[]")]),
            _ => Doc::Cat(vec![ts(inner), text("[]")]),
        },
        Ty::Tuple(items) => Doc::Group {
            open: "[",
            items: items.iter().map(|t| Item { doc: None, body: ts(t) }).collect(),
            sep: ", ",
            close: "]",
            pad: false,
        },
        Ty::Record(inner) => Doc::Cat(vec![text("Record<string, "), ts(inner), text(">")]),
        Ty::Object(fields) => Doc::Group {
            open: "{",
            items: fields
                .iter()
                .map(|f| Item {
                    doc: f.doc.clone(),
                    body: Doc::Cat(vec![text(format!("{}{}: ", key(&f.name), if f.optional { "?" } else { "" })), ts(&f.ty)]),
                })
                .collect(),
            sep: "; ",
            close: "}",
            pad: true,
        },
        Ty::Union(members) => {
            let mut parts = Vec::new();
            for (i, member) in members.iter().enumerate() {
                if i > 0 {
                    parts.push(text(" | "));
                }
                parts.push(ts(member));
            }
            Doc::Cat(parts)
        }
        Ty::Nullable(inner) => Doc::Cat(vec![ts(inner), text(" | null")]),
    }
}

// ── Zod ─────────────────────────────────────────────────────────────────────

struct Zod<'a> {
    /// Definitions already emitted above the current one; a reference to any other is lazy.
    emitted: &'a BTreeSet<String>,
}

impl Zod<'_> {
    fn call(name: &str, args: Doc) -> Doc {
        Doc::Cat(vec![text(format!("{name}(")), args, text(")")])
    }

    fn list(&self, open: &'static str, close: &'static str, tys: &[Ty]) -> Doc {
        Doc::Group { open, items: tys.iter().map(|t| Item { doc: None, body: self.zod(t) }).collect(), sep: ", ", close, pad: false }
    }

    fn zod(&self, ty: &Ty) -> Doc {
        match ty {
            Ty::Unknown => text("z.unknown()"),
            Ty::Str => text("z.string()"),
            Ty::Num { int, nonnegative } => {
                text(format!("z.number(){}{}", if *int { ".int()" } else { "" }, if *nonnegative { ".nonnegative()" } else { "" }))
            }
            Ty::Bool => text("z.boolean()"),
            Ty::Null => text("z.null()"),
            Ty::Lit(value) => text(format!("z.literal({})", literal(value))),
            Ty::Ref(name) if self.emitted.contains(name) => text(format!("{name}Schema")),
            Ty::Ref(name) => text(format!("z.lazy(() => {name}Schema)")),
            Ty::Array(inner) => Self::call("z.array", self.zod(inner)),
            Ty::Tuple(items) => Self::call("z.tuple", self.list("[", "]", items)),
            Ty::Record(inner) => Self::call("z.record", self.zod(inner)),
            Ty::Object(fields) => Self::call(
                "z.object",
                Doc::Group {
                    open: "{",
                    items: fields
                        .iter()
                        .map(|f| {
                            let mut parts = vec![text(format!("{}: ", key(&f.name))), self.zod(&f.ty)];
                            if f.optional {
                                parts.push(text(".optional()"));
                            }
                            if let Some(value) = &f.default {
                                parts.push(text(format!(".default({})", literal(value))));
                            }
                            Item { doc: None, body: Doc::Cat(parts) }
                        })
                        .collect(),
                    sep: ", ",
                    close: "}",
                    pad: true,
                },
            ),
            Ty::Union(members) => {
                let strings: Option<Vec<&str>> = members
                    .iter()
                    .map(|m| match m {
                        Ty::Lit(Value::String(s)) => Some(s.as_str()),
                        _ => None,
                    })
                    .collect();
                if let Some(strings) = strings {
                    let tys: Vec<Ty> = strings.iter().map(|s| Ty::Lit(Value::String((*s).to_owned()))).collect();
                    let items = Doc::Group {
                        open: "[",
                        items: tys.iter().map(|t| Item { doc: None, body: ts(t) }).collect(),
                        sep: ", ",
                        close: "]",
                        pad: false,
                    };
                    return Self::call("z.enum", items);
                }
                match discriminant(members) {
                    Some(tag) => {
                        Doc::Cat(vec![text(format!("z.discriminatedUnion({}, ", quote(&tag))), self.list("[", "]", members), text(")")])
                    }
                    None => Self::call("z.union", self.list("[", "]", members)),
                }
            }
            Ty::Nullable(inner) => Doc::Cat(vec![self.zod(inner), text(".nullable()")]),
        }
    }
}

/// The property every member object fixes to a distinct literal (serde's `tag`), if any.
fn discriminant(members: &[Ty]) -> Option<String> {
    let objects: Option<Vec<&Vec<Field>>> = members.iter().map(|m| if let Ty::Object(fields) = m { Some(fields) } else { None }).collect();
    let objects = objects?;
    let first = objects.first()?;
    first.iter().map(|f| f.name.clone()).find(|name| {
        let mut seen = BTreeSet::new();
        objects.iter().all(|fields| {
            fields.iter().any(|f| &f.name == name && !f.optional && matches!(&f.ty, Ty::Lit(v) if seen.insert(v.to_string())))
        })
    })
}

// ── The file ────────────────────────────────────────────────────────────────

fn emit(types: &BTreeMap<String, Def>) -> String {
    // Dependencies first, so a schema names the ones it uses directly; a cycle falls back to
    // `z.lazy`. Alphabetical among equals: the order is stable across runs.
    let mut order = Vec::new();
    let mut state: HashMap<&str, bool> = HashMap::new();
    fn visit<'a>(name: &'a str, types: &'a BTreeMap<String, Def>, state: &mut HashMap<&'a str, bool>, order: &mut Vec<&'a str>) {
        if state.contains_key(name) {
            return;
        }
        state.insert(name, false);
        let mut deps = Vec::new();
        refs(&types[name].ty, &mut deps);
        deps.sort();
        deps.dedup();
        for dep in &deps {
            if let Some((key, _)) = types.get_key_value(dep.as_str()) {
                visit(key, types, state, order);
            }
        }
        state.insert(name, true);
        order.push(name);
    }
    for name in types.keys() {
        visit(name, types, &mut state, &mut order);
    }

    let defaulted = defaulted(types);
    let mut out = String::new();
    out.push_str("// DO NOT EDIT: generated by crates/unleashd-wire from the Rust wire types\n");
    out.push_str(&format!("// (docs/patterns.md#one-type-source). Regenerate: {REGENERATE}\n\n"));
    out.push_str("import { z } from 'zod';\n");
    let mut emitted = BTreeSet::new();
    for name in order {
        let def = &types[name];
        out.push('\n');
        if let Some(doc) = &def.doc {
            jsdoc(doc, 0, &mut out);
        }
        match &def.ty {
            Ty::Object(_) => {
                let head = format!("export interface {name} ");
                out.push_str(&head);
                // An interface always breaks: one field per line reads best in an editor and a diff.
                let doc = ts(&def.ty);
                if let Doc::Group { items, .. } = &doc {
                    if items.is_empty() {
                        out.push_str("{}");
                    } else {
                        out.push('{');
                        for item in items {
                            out.push('\n');
                            if let Some(d) = &item.doc {
                                jsdoc(d, 2, &mut out);
                            }
                            out.push_str("  ");
                            layout(&item.body, 2, 2, &mut out);
                            out.push(';');
                        }
                        out.push_str("\n}");
                    }
                }
                out.push('\n');
            }
            Ty::Union(members) => {
                let head = format!("export type {name} =");
                let one_line = flat(&ts(&def.ty)).filter(|s| head.len() + 1 + s.len() < WIDTH);
                match one_line {
                    Some(s) => out.push_str(&format!("{head} {s};\n")),
                    None => {
                        out.push_str(&head);
                        for member in members {
                            out.push_str("\n  | ");
                            layout(&ts(member), 4, 2, &mut out);
                        }
                        out.push_str(";\n");
                    }
                }
            }
            ty => {
                let head = format!("export type {name} = ");
                out.push_str(&head);
                layout(&ts(ty), head.len(), 0, &mut out);
                out.push_str(";\n");
            }
        }
        let head = if defaulted.contains(name) {
            format!("export const {name}Schema: z.ZodType<{name}, z.ZodTypeDef, unknown> = ")
        } else {
            format!("export const {name}Schema: z.ZodType<{name}> = ")
        };
        out.push_str(&head);
        let zod = Zod { emitted: &emitted };
        layout(&zod.zod(&def.ty), head.len(), 0, &mut out);
        out.push_str(";\n");
        emitted.insert(name.to_owned());
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn wire_ts_is_current() {
        let want = match render() {
            Ok(text) => text,
            Err(errors) => panic!("the wire types break a rule:\n{}", errors.join("\n")),
        };
        let have = std::fs::read_to_string(output_path()).unwrap_or_default();
        assert!(have == want, "{OUTPUT} is stale. Regenerate it with:\n  {REGENERATE}");
    }

    #[allow(dead_code)]
    #[derive(serde::Serialize, schemars::JsonSchema)]
    #[serde(rename_all = "camelCase")]
    struct Forgot {
        purpose: Option<String>,
    }

    #[allow(dead_code)]
    #[derive(serde::Serialize, schemars::JsonSchema)]
    #[serde(rename_all = "camelCase")]
    struct Guarded {
        #[serde(skip_serializing_if = "Option::is_none")]
        purpose: Option<String>,
        #[schemars(extend("nullable" = true))]
        parent_id: Option<String>,
    }

    // Fix-guard for the 2026-12-14 crash: a None serialized as null where TS read `field?: T`.
    #[test]
    fn nullable_option_fields_are_refused() {
        let errors = render_from(|g| {
            g.subschema_for::<Forgot>();
        })
        .unwrap_err();
        assert_eq!(errors.len(), 1, "{errors:?}");
        assert!(errors[0].starts_with("Forgot.purpose: an Option without"), "{errors:?}");
    }

    #[test]
    fn skipped_options_are_optional_and_declared_nulls_stay_null() {
        let text = render_from(|g| {
            g.subschema_for::<Guarded>();
        })
        .unwrap();
        assert!(text.contains("  purpose?: string;\n"), "{text}");
        assert!(text.contains("  parentId: string | null;\n"), "{text}");
        assert!(text.contains("  purpose: z.string().optional(),\n  parentId: z.string().nullable(),\n"), "{text}");
    }
}
