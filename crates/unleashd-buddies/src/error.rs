//! Typed errors. Every failure the core can report is a variant here; `code()` is what callers
//! (the server's HTTP error mapping) branch on, never message text.

#[derive(Debug, thiserror::Error)]
pub enum CoreError {
    #[error("denied: {0}")]
    Denied(String),
    #[error("{kind} not found: {id}")]
    NotFound { kind: &'static str, id: String },
    #[error("revision conflict: expected base {expected}, current {current}")]
    RevisionConflict { expected: i64, current: i64 },
    #[error("idempotency key {0} was already used with a different payload")]
    IdempotencyConflict(String),
    #[error("invalid: {0}")]
    Invalid(String),
    /// A memory doc over its write-time cap (docs.rs `DocKind::cap`).
    #[error(
        "{kind} memory would be {got} characters; the cap is {cap}. Keep current state and one-line pointers \
         (an agent_notes path, a commit SHA, a task id); move long results, tables and history into an agent_notes file"
    )]
    DocTooLarge { kind: &'static str, cap: usize, got: usize },
    /// A whole-doc write that claims to keep text it does not contain (docs.rs `placeholder`).
    #[error(
        "the content says {0:?}, but doc_write replaces the whole doc: nothing outside this content is kept. \
         Write out what should stay, or point to the agent_notes file or commit that holds it"
    )]
    DocPlaceholder(String),
    /// UNIQUE(workspace_id, name) on a public channel: the owner's or a Buddy's mistake, not a fault.
    /// The text names archived channels because they hold their name while no channel list shows them.
    #[error("a channel named {0:?} already exists in this workspace (archived channels keep their names)")]
    ChannelNameTaken(String),
    #[error("lease lost for run {0}")]
    LeaseLost(String),
    #[error("conversation {0} already has a live run")]
    ConversationBusy(String),
    #[error("corrupt row: {0}")]
    Corrupt(String),
    #[error("not a buddies-core database: {0}")]
    WrongDatabase(String),
    #[error("sqlite: {0}")]
    Sqlite(#[from] rusqlite::Error),
    #[error("json: {0}")]
    Json(#[from] serde_json::Error),
    #[error("io: {0}")]
    Io(#[from] std::io::Error),
}

impl CoreError {
    pub fn code(&self) -> &'static str {
        match self {
            Self::Denied(_) => "denied",
            Self::NotFound { .. } => "not_found",
            Self::RevisionConflict { .. } => "revision_conflict",
            Self::IdempotencyConflict(_) => "idempotency_conflict",
            Self::Invalid(_) => "invalid",
            Self::DocTooLarge { .. } => "doc_too_large",
            Self::DocPlaceholder(_) => "doc_placeholder",
            Self::ChannelNameTaken(_) => "name_taken",
            Self::LeaseLost(_) => "lease_lost",
            Self::ConversationBusy(_) => "conversation_busy",
            Self::Corrupt(_) => "corrupt",
            Self::WrongDatabase(_) => "wrong_database",
            Self::Sqlite(_) => "sqlite",
            Self::Json(_) => "json",
            Self::Io(_) => "io",
        }
    }

    pub fn not_found(kind: &'static str, id: &str) -> Self {
        Self::NotFound { kind, id: id.to_string() }
    }
}

pub type Result<T> = std::result::Result<T, CoreError>;
