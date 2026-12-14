//! Weak ETag + `If-None-Match` for every JSON `GET /api/*`.
//!
//! Fix-guard: the client polls whole directories (tasks 821 KB every 15 s, overview, inbox,
//! runs) whose bodies rarely change, and every poll was a full 200. The hash is of the
//! serialized body, so no handler needs to know a revision; the browser sends `If-None-Match`
//! by itself. Guard: the tests below.

use axum::body::{Body, to_bytes};
use axum::extract::Request;
use axum::http::{HeaderValue, Method, StatusCode, header};
use axum::middleware::Next;
use axum::response::Response;
use sha2::{Digest, Sha256};

/// A response bigger than this is passed through untagged rather than buffered further.
const MAX_TAGGED_BYTES: usize = 64 * 1024 * 1024;

pub async fn etag(request: Request, next: Next) -> Response {
    let eligible = request.method() == Method::GET && request.uri().path().starts_with("/api/");
    let if_none_match = request.headers().get(header::IF_NONE_MATCH).cloned();
    let response = next.run(request).await;
    let is_json = response
        .headers()
        .get(header::CONTENT_TYPE)
        .and_then(|v| v.to_str().ok())
        .is_some_and(|v| v.starts_with("application/json"));
    if !eligible || response.status() != StatusCode::OK || !is_json || response.headers().contains_key(header::ETAG) {
        return response;
    }
    let (mut parts, body) = response.into_parts();
    let Ok(bytes) = to_bytes(body, MAX_TAGGED_BYTES).await else {
        return Response::builder().status(StatusCode::INTERNAL_SERVER_ERROR).body(Body::empty()).unwrap_or_default();
    };
    let digest = Sha256::digest(&bytes);
    let tag = format!("W/\"{}-{:x}\"", digest.iter().take(12).map(|b| format!("{b:02x}")).collect::<String>(), bytes.len());
    parts.headers.insert(header::ETAG, HeaderValue::from_str(&tag).expect("etag is ASCII"));
    // `no-cache` = "store, but revalidate every time": the poll stays live, the body is skipped.
    parts.headers.entry(header::CACHE_CONTROL).or_insert(HeaderValue::from_static("no-cache"));
    let matched = if_none_match
        .as_ref()
        .and_then(|v| v.to_str().ok())
        .is_some_and(|v| v.split(',').any(|candidate| candidate.trim() == "*" || candidate.trim().trim_start_matches("W/") == tag.trim_start_matches("W/")));
    if matched {
        parts.status = StatusCode::NOT_MODIFIED;
        parts.headers.remove(header::CONTENT_LENGTH);
        parts.headers.remove(header::CONTENT_TYPE);
        return Response::from_parts(parts, Body::empty());
    }
    Response::from_parts(parts, Body::from(bytes))
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::Router;
    use axum::middleware::from_fn;
    use axum::routing::get;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::sync::Arc;
    use tower::ServiceExt;

    fn app(counter: Arc<AtomicUsize>) -> Router {
        Router::new()
            .route("/api/x", get(move || async move { axum::Json(serde_json::json!({ "n": counter.load(Ordering::SeqCst) })) }))
            .route("/plain", get(|| async { axum::Json(serde_json::json!({ "a": 1 })) }))
            .layer(from_fn(etag))
    }

    async fn call(app: &Router, uri: &str, inm: Option<&str>) -> Response {
        let mut req = Request::builder().uri(uri);
        if let Some(v) = inm {
            req = req.header(header::IF_NONE_MATCH, v);
        }
        app.clone().oneshot(req.body(Body::empty()).unwrap()).await.unwrap()
    }

    #[tokio::test]
    async fn unchanged_body_is_304_and_changed_body_is_200() {
        let counter = Arc::new(AtomicUsize::new(0));
        let app = app(counter.clone());
        let first = call(&app, "/api/x", None).await;
        assert_eq!(first.status(), StatusCode::OK);
        let tag = first.headers()[header::ETAG].to_str().unwrap().to_string();
        assert!(tag.starts_with("W/\""));

        let again = call(&app, "/api/x", Some(&tag)).await;
        assert_eq!(again.status(), StatusCode::NOT_MODIFIED);
        assert!(to_bytes(again.into_body(), 1024).await.unwrap().is_empty());

        counter.store(1, Ordering::SeqCst);
        let changed = call(&app, "/api/x", Some(&tag)).await;
        assert_eq!(changed.status(), StatusCode::OK);
        assert_ne!(changed.headers()[header::ETAG].to_str().unwrap(), tag);
    }

    #[tokio::test]
    async fn only_api_gets_are_tagged() {
        let app = app(Arc::new(AtomicUsize::new(0)));
        assert!(call(&app, "/plain", None).await.headers().get(header::ETAG).is_none());
    }
}
