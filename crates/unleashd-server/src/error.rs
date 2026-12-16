//! Unified HTTP/API error mapping across `unleashd-buddies`, `unleashd-ingest`, and server routes.

use axum::Json;
use axum::http::StatusCode;
use axum::response::{IntoResponse, Response};
use serde_json::json;
use unleashd_buddies::CoreError;
use unleashd_ingest::records::store::RecordsError;
use unleashd_ingest::store::StoreError;

#[derive(Debug, thiserror::Error)]
pub enum ApiError {
    #[error("{0}")]
    BadRequest(String),
    #[error("{0}")]
    Unauthorized(String),
    #[error("{0}")]
    Forbidden(String),
    #[error("{0}")]
    NotFound(String),
    #[error("{message}")]
    Conflict { code: String, message: String },
    /// A model call that outran its deadline: the upstream, not this server, failed (504, not 500).
    #[error("{0}")]
    GatewayTimeout(String),
    #[error("{0}")]
    Internal(String),
    #[error(transparent)]
    Core(#[from] CoreError),
    #[error(transparent)]
    Records(#[from] RecordsError),
    #[error(transparent)]
    Ingest(#[from] StoreError),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error(transparent)]
    Io(#[from] std::io::Error),
    #[error("background task failed: {0}")]
    Join(#[from] tokio::task::JoinError),
}

impl ApiError {
    pub fn bad_request(msg: impl Into<String>) -> Self {
        Self::BadRequest(msg.into())
    }

    pub fn not_found(msg: impl Into<String>) -> Self {
        Self::NotFound(msg.into())
    }

    pub fn conflict(code: impl Into<String>, msg: impl Into<String>) -> Self {
        Self::Conflict { code: code.into(), message: msg.into() }
    }

    pub fn status_and_code(&self) -> (StatusCode, &str) {
        match self {
            Self::BadRequest(_) | Self::Json(_) => (StatusCode::BAD_REQUEST, "invalid"),
            Self::Unauthorized(_) => (StatusCode::UNAUTHORIZED, "unauthorized"),
            Self::Forbidden(_) => (StatusCode::FORBIDDEN, "denied"),
            Self::NotFound(_) => (StatusCode::NOT_FOUND, "not_found"),
            Self::Conflict { code, .. } => (StatusCode::CONFLICT, code.as_str()),
            Self::Core(e) => match e {
                CoreError::Invalid(_) | CoreError::DocTooLarge { .. } | CoreError::DocPlaceholder(_) => (StatusCode::BAD_REQUEST, e.code()),
                CoreError::Denied(_) => (StatusCode::FORBIDDEN, e.code()),
                CoreError::NotFound { .. } => (StatusCode::NOT_FOUND, e.code()),
                CoreError::RevisionConflict { .. }
                | CoreError::IdempotencyConflict(_)
                | CoreError::ChannelNameTaken(_)
                | CoreError::LeaseLost(_)
                | CoreError::ConversationBusy(_) => (StatusCode::CONFLICT, e.code()),
                _ => (StatusCode::INTERNAL_SERVER_ERROR, e.code()),
            },
            Self::Records(e) => match e {
                RecordsError::Invalid(..) => (StatusCode::BAD_REQUEST, "invalid"),
                _ => (StatusCode::INTERNAL_SERVER_ERROR, "records_error"),
            },
            Self::Ingest(_) => (StatusCode::INTERNAL_SERVER_ERROR, "ingest_error"),
            Self::Io(e) if e.kind() == std::io::ErrorKind::NotFound => (StatusCode::NOT_FOUND, "not_found"),
            Self::GatewayTimeout(_) => (StatusCode::GATEWAY_TIMEOUT, "timeout"),
            Self::Io(_) | Self::Internal(_) | Self::Join(_) => (StatusCode::INTERNAL_SERVER_ERROR, "internal"),
        }
    }
}

impl IntoResponse for ApiError {
    fn into_response(self) -> Response {
        let (status, code) = self.status_and_code();
        let message = self.to_string();
        (status, Json(json!({ "error": message, "code": code }))).into_response()
    }
}

pub type ApiResult<T> = Result<T, ApiError>;
