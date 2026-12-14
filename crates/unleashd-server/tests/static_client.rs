//! Guards for the static client mount, served by the real binary
//! (Node era: `server/test/static-client-cache.test.ts`, deleted in 1f40427).
//! Both failure modes are silent: an immutable index.html pins every phone to a stale shell after
//! a deploy, and a missing hashed chunk answered with index.html (200, text/html) surfaces only as
//! a MIME-type error in the console of whoever still had the old page open.

mod common;

use common::*;

fn served(dist: &std::path::Path) -> (Stores, Backend) {
    let stores = Stores::new();
    let backend = Backend::start(&stores, &Options { client_dist: Some(dist.to_path_buf()), ..Options::default() });
    (stores, backend)
}

#[test]
fn hashed_assets_are_immutable_and_the_shell_always_revalidates() {
    let dist = tempfile::tempdir().unwrap();
    std::fs::create_dir(dist.path().join("assets")).unwrap();
    std::fs::write(dist.path().join("index.html"), "<!doctype html><title>app</title>").unwrap();
    std::fs::write(dist.path().join("assets/index-3f9a1c.js"), "console.log(1);").unwrap();
    std::fs::write(dist.path().join("manifest.webmanifest"), "{}").unwrap();
    let (_stores, backend) = served(dist.path());

    let asset = backend.get("/assets/index-3f9a1c.js");
    assert_eq!(asset.status, 200);
    assert_eq!(asset.header("cache-control"), Some("public, max-age=31536000, immutable"));

    for route in ["/", "/index.html", "/chat/abc", "/manifest.webmanifest"] {
        let reply = backend.get(route);
        assert_eq!(reply.status, 200, "{route}");
        assert_eq!(reply.header("cache-control"), Some("no-cache"), "{route}");
    }

    // A chunk from a previous build is a 404, not the SPA shell.
    let stale = backend.get("/assets/index-0ld0ld.js");
    assert_eq!(stale.status, 404);
    assert!(!stale.text().contains("<title>app</title>"));

    // A missing API route is JSON, never the shell.
    let api = backend.get("/api/no-such-route");
    assert_eq!(api.status, 404);
    assert!(!api.text().contains("<title>app</title>"));
}

#[test]
fn before_the_first_build_the_client_answers_503_with_a_retry_hint() {
    let empty = tempfile::tempdir().unwrap();
    let (_stores, backend) = served(empty.path());
    let reply = backend.get("/chat/abc");
    assert_eq!(reply.status, 503);
    assert_eq!(reply.header("retry-after"), Some("5"));
    assert!(reply.text().contains("Client building"));
}
