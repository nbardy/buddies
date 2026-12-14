//! Guards for the shared-secret gate, against the real binary on a real socket
//! (Node era: `server/test/auth.test.ts`, deleted in 1f40427). Every peer here is loopback, so a
//! "remote" caller is one whose `Host` or `Origin` is not this machine's: exactly what the gate
//! classifies on (`auth::classify_request`).

mod common;

use common::*;
use std::time::Duration;

/// A phone on the owner's tailnet: Serve connects from loopback and names the login.
const TS_HOST: &str = "phone-host.tail1234.ts.net";
const OWNER: &str = "owner@example.com";

/// A fake `tailscale`: the owner is OWNER, Serve proxies the UI port the backend listens on.
fn fake_tailscale(stores: &Stores, port: u16) {
    stores.write_bin(
        "tailscale",
        &format!(
            r#"#!/bin/sh
case "$1" in
  status) echo '{{"BackendState":"Running","Self":{{"DNSName":"{TS_HOST}.","UserID":7}},"User":{{"7":{{"LoginName":"{OWNER}"}}}}}}' ;;
  serve) echo '{{"Web":{{"{TS_HOST}:443":{{"Handlers":{{"/":{{"Proxy":"http://127.0.0.1:{port}"}}}}}}}}}}' ;;
esac
"#
        ),
    );
}

fn gated() -> (Stores, Backend) {
    let stores = Stores::new();
    let port = free_port();
    fake_tailscale(&stores, port);
    let backend = Backend::start(&stores, &Options { port: Some(port), ..Options::default().token() });
    (stores, backend)
}

fn remote(backend: &Backend) -> Vec<(&'static str, String)> {
    vec![("host", format!("192.168.1.50:{}", backend.port))]
}

fn as_refs<'a>(headers: &'a [(&'static str, String)], extra: &[(&'a str, &'a str)]) -> Vec<(&'a str, &'a str)> {
    headers.iter().map(|(k, v)| (*k, v.as_str())).chain(extra.iter().copied()).collect()
}

fn login_form(token: &str, redirect: &str) -> String {
    format!("token={token}&redirectTo={redirect}")
}

#[test]
fn api_data_is_not_served_without_a_credential_and_a_bearer_key_unlocks_it() {
    let (_stores, backend) = gated();
    let host = remote(&backend);
    let refused = backend.http("GET", "/api/provider-catalog", &as_refs(&host, &[]), b"");
    assert_eq!(refused.status, 401);
    assert_eq!(refused.json(), serde_json::json!({ "error": "unauthorized", "message": "Missing or invalid access key" }));

    let bearer = format!("Bearer {TOKEN}");
    let admitted = backend.http("GET", "/api/provider-catalog", &as_refs(&host, &[("authorization", &bearer)]), b"");
    assert_eq!(admitted.status, 200);

    // A wrong key of ANY length is a 401, not a crash: lengths differ, digests never do.
    for wrong in ["x".to_string(), format!("{TOKEN}extra"), TOKEN.replace('f', "a")] {
        let bearer = format!("Bearer {wrong}");
        let reply = backend.http("GET", "/api/provider-catalog", &as_refs(&host, &[("authorization", &bearer)]), b"");
        assert_eq!(reply.status, 401, "wrong key {wrong:?}");
    }
}

#[test]
fn the_app_shell_is_gated_and_answers_with_a_login_form() {
    let (_stores, backend) = gated();
    let host = remote(&backend);
    let reply = backend.http("GET", "/", &as_refs(&host, &[("accept", "text/html")]), b"");
    assert_eq!(reply.status, 401);
    let body = reply.text();
    assert!(body.contains(r#"action="/__auth/login""#) && body.contains("Enter your access key to continue"), "{body}");
}

#[test]
fn a_query_token_establishes_a_cookie_and_strips_itself() {
    let (_stores, backend) = gated();
    let reply = backend.http("GET", &format!("/?token={TOKEN}"), &[("accept", "text/html")], b"");
    assert_eq!(reply.status, 302);
    assert_eq!(reply.header("location"), Some("/"));
    let cookie = reply.header("set-cookie").unwrap_or_default().to_string();
    assert!(cookie.contains("unleashd_auth=") && cookie.contains("HttpOnly") && cookie.contains("SameSite=Lax"), "{cookie}");

    let host = remote(&backend);
    let cookie_header = format!("unleashd_auth={TOKEN}");
    let with_cookie = backend.http("GET", "/api/provider-catalog", &as_refs(&host, &[("cookie", &cookie_header)]), b"");
    assert_eq!(with_cookie.status, 200);
}

#[test]
fn the_login_form_exchanges_the_key_for_a_cookie_and_cannot_redirect_off_site() {
    let (_stores, backend) = gated();
    let form = [("content-type", "application/x-www-form-urlencoded")];
    let accepted = backend.http("POST", "/__auth/login", &form, login_form(TOKEN, "/chat/abc").as_bytes());
    assert_eq!((accepted.status, accepted.header("location")), (302, Some("/chat/abc")));
    assert!(accepted.header("set-cookie").unwrap_or_default().contains("unleashd_auth="));

    let rejected = backend.http("POST", "/__auth/login", &form, b"token=not-the-key-at-all");
    assert_eq!(rejected.status, 401);
    assert!(rejected.header("set-cookie").is_none());

    // The client redirects to the login page on any 401: were it gated, the browser would bounce
    // between 401 and redirect forever.
    let host = remote(&backend);
    let page = backend.http("GET", "/__auth/login?redirectTo=/chat/xyz", &as_refs(&host, &[("accept", "text/html")]), b"");
    assert_eq!(page.status, 200);
    assert!(page.text().contains(r#"name="redirectTo" value="/chat/xyz""#));

    let crafted = backend.http("GET", "/__auth/login?redirectTo=//evil.example.com", &as_refs(&host, &[("accept", "text/html")]), b"");
    let body = crafted.text();
    assert!(body.contains(r#"name="redirectTo" value="/""#) && !body.contains("evil.example.com"), "open redirect: {body}");
}

#[test]
fn the_json_login_path_tells_a_wrong_key_from_an_unreachable_server() {
    let (_stores, backend) = gated();
    let headers = [("content-type", "application/x-www-form-urlencoded"), ("accept", "application/json")];
    let rejected = backend.http("POST", "/__auth/login", &headers, b"token=wrong-key-entirely");
    assert_eq!(rejected.status, 401);
    assert_eq!(rejected.json(), serde_json::json!({ "ok": false, "error": "invalid_key" }));
    assert!(rejected.header("set-cookie").is_none());

    let accepted = backend.http("POST", "/__auth/login", &headers, login_form(TOKEN, "/buddies").as_bytes());
    assert_eq!(accepted.status, 200);
    assert_eq!(accepted.json(), serde_json::json!({ "ok": true, "redirectTo": "/buddies" }));
}

/// Dropping Max-Age turns the cookie into a session cookie, and the only symptom is "my phone
/// makes me sign in again every day". A Secure cookie over plain http is dropped outright.
#[test]
fn the_session_cookie_is_persistent_and_secure_only_behind_https() {
    let (_stores, backend) = gated();
    let form = [("content-type", "application/x-www-form-urlencoded")];
    let behind_serve = backend.http("POST", "/__auth/login", &[form[0], ("x-forwarded-proto", "https")], login_form(TOKEN, "/").as_bytes());
    let cookie = behind_serve.header("set-cookie").unwrap_or_default().to_string();
    let max_age: u64 = cookie.split("Max-Age=").nth(1).and_then(|r| r.split(';').next()).and_then(|n| n.parse().ok()).unwrap_or(0);
    assert!(max_age >= 60 * 60 * 24 * 30, "Max-Age must outlast a month, got {max_age}s");
    assert!(max_age <= 60 * 60 * 24 * 400, "Max-Age must stay under Chrome's 400-day clamp");
    for attribute in ["HttpOnly", "Path=/", "Secure", "SameSite=Lax"] {
        assert!(cookie.contains(attribute), "{attribute} missing: {cookie}");
    }

    let plain = backend.http("POST", "/__auth/login", &form, login_form(TOKEN, "/").as_bytes());
    let cookie = plain.header("set-cookie").unwrap_or_default().to_string();
    assert!(!cookie.contains("Secure") && cookie.contains("Max-Age="), "{cookie}");
}

/// The command channel is gated by the same decision as the API: the upgrade never reaches the
/// socket handler without admission. `new WebSocketServer({ server })`-style accept-everything
/// wiring would republish the whole command channel to any website.
#[test]
fn the_websocket_upgrade_is_gated_like_the_api() {
    let (_stores, backend) = gated();
    let host = format!("192.168.1.50:{}", backend.port);
    let port = backend.port;
    let query = format!("?protocol={PROTOCOL}");
    assert_eq!(upgrade_status(port, &query, &[("host", &host)]), 401, "remote, no credential");
    assert_eq!(upgrade_status(port, &query, &[("host", &host), ("cookie", "unleashd_auth=wrong")]), 401);
    let cookie = format!("unleashd_auth={TOKEN}");
    assert_eq!(upgrade_status(port, &query, &[("host", &host), ("cookie", &cookie)]), 101, "remote with the key");

    // This machine's own browser needs no key (the 2026-10-05 onboarding complaint)...
    let own_origin = format!("http://127.0.0.1:{port}");
    assert_eq!(upgrade_status(port, &query, &[("origin", &own_origin)]), 101);
    // ...but a foreign page cannot ride that admission: browsers do not block cross-site sockets,
    // so without the Origin check any site could open ws://localhost/ws and run agents.
    assert_eq!(upgrade_status(port, &query, &[("origin", "https://evil.example")]), 401);
    assert_eq!(upgrade_status(port, &query, &[("origin", "null")]), 401);
}

#[test]
fn a_foreign_page_and_a_rebound_hostname_cannot_ride_local_admission() {
    let (_stores, backend) = gated();
    let port = backend.port;
    assert_eq!(backend.get("/api/provider-catalog").status, 200, "this machine's browser needs no key");
    let cross_site = backend.http(
        "POST",
        "/api/mobile-access/pairing",
        &[("host", &format!("127.0.0.1:{port}")), ("origin", "https://evil.example")],
        b"",
    );
    assert_eq!(cross_site.status, 401);
    // DNS rebinding: evil.example re-resolved to 127.0.0.1 is same-origin to itself, so only the
    // Host header gives it away.
    let rebound = backend.http(
        "GET",
        "/api/provider-catalog",
        &[("host", &format!("evil.example:{port}")), ("origin", &format!("http://evil.example:{port}"))],
        b"",
    );
    assert_eq!(rebound.status, 401);
}

#[test]
fn the_owners_tailnet_devices_get_in_and_others_do_not() {
    let (_stores, backend) = gated();
    let owner_phone = [("host", TS_HOST), ("x-forwarded-proto", "https"), ("tailscale-user-login", OWNER)];
    // The owner is read from `tailscale status` shortly after boot; until then a tailnet device
    // needs the key (fail closed), so wait for the read to land.
    eventually(
        "the tailnet owner read",
        Duration::from_secs(15),
        || backend.http("GET", "/api/provider-catalog", &owner_phone, b"").status,
        |s| *s == 200,
    );
    let origin = format!("https://{TS_HOST}");
    let query = format!("?protocol={PROTOCOL}");
    let mut with_origin: Vec<(&str, &str)> = owner_phone.to_vec();
    with_origin.push(("origin", &origin));
    assert_eq!(upgrade_status(backend.port, &query, &with_origin), 101);

    // Someone the owner shared the machine with is a different login.
    let sharee = [("host", TS_HOST), ("tailscale-user-login", "friend@example.com")];
    assert_eq!(backend.http("GET", "/api/provider-catalog", &sharee, b"").status, 401);
    // A page the phone visits cannot drive the socket through Serve.
    let mut evil: Vec<(&str, &str)> = owner_phone.to_vec();
    evil.push(("origin", "https://evil.example"));
    assert_eq!(upgrade_status(backend.port, &query, &evil), 401);
    // Funnel requests carry no login; Serve marks them instead.
    let funnel = [("host", TS_HOST), ("tailscale-funnel-request", "?1")];
    assert_eq!(backend.http("GET", "/api/provider-catalog", &funnel, b"").status, 401);
}

#[test]
fn a_pairing_qr_signs_a_phone_in_once_and_never_carries_the_key() {
    let (_stores, backend) = gated();
    let own = format!("http://127.0.0.1:{}", backend.port);
    let minted = eventually(
        "a mintable pairing",
        Duration::from_secs(15),
        || backend.http("POST", "/api/mobile-access/pairing", &[("origin", &own)], b""),
        |r| r.status != 409,
    );
    assert_eq!(minted.status, 200, "{}", minted.text());
    let pairing = minted.json();
    let url = url::Url::parse(pairing["url"].as_str().unwrap()).unwrap();
    assert_eq!((url.host_str(), url.path()), (Some(TS_HOST), "/__auth/pair"));
    assert!(!pairing["url"].as_str().unwrap().contains(TOKEN));
    assert!(pairing["svg"].as_str().unwrap().starts_with("<svg"));

    // A remote caller cannot mint one: only someone already admitted can pair.
    let host = remote(&backend);
    assert_eq!(backend.http("POST", "/api/mobile-access/pairing", &as_refs(&host, &[]), b"").status, 401);

    let target = format!("{}?{}", url.path(), url.query().unwrap());
    let scanned = backend.http("GET", &target, &[("host", TS_HOST), ("x-forwarded-proto", "https")], b"");
    assert_eq!((scanned.status, scanned.header("location")), (302, Some("/")));
    let cookie = scanned.header("set-cookie").unwrap_or_default().to_string();
    assert!(cookie.contains(&format!("unleashd_auth={TOKEN}")) && cookie.contains("Secure"), "{cookie}");

    let rescanned = backend.http("GET", &target, &[("host", TS_HOST)], b"");
    assert_eq!((rescanned.status, rescanned.header("location")), (302, Some("/__auth/login?error=pairing-expired")));
    assert!(rescanned.header("set-cookie").is_none(), "a code is single use");
}

/// Wire compression lives on the same gated wiring. Without it a real conversation detail is up
/// to 1.4 MB over a phone's LAN link.
#[test]
fn large_api_responses_are_gzip_encoded_once_past_the_gate() {
    let (_stores, backend) = gated();
    let bearer = format!("Bearer {TOKEN}");
    let reply = backend.http("GET", "/api/provider-catalog", &[("authorization", &bearer), ("accept-encoding", "gzip")], b"");
    assert_eq!(reply.status, 200);
    assert_eq!(reply.header("content-encoding"), Some("gzip"));
    let body = reply.gunzip();
    assert!(body.len() > 4096, "catalog body only {} bytes", body.len());
    serde_json::from_str::<serde_json::Value>(&body).expect("the catalog is JSON");
}

/// Policy resolution through the real binary: a fresh install makes a private key once and every
/// later start reuses it; an unusable key fails CLOSED (503 for everything), never open and never
/// a made-up key; opting out takes the explicit flag and creates no key.
#[test]
fn the_key_policy_resolves_fresh_short_and_opted_out_installs() {
    let stores = Stores::new();
    let key_file = stores.data().join("auth-token");
    let first_key = {
        let backend = Backend::start(&stores, &Options::default().fresh_install());
        let key = std::fs::read_to_string(&key_file).expect("a fresh install creates its key").trim().to_string();
        assert!(key.len() >= 32, "key {key:?}");
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(std::fs::metadata(&key_file).unwrap().permissions().mode() & 0o077, 0, "the key file is private");
        // A remote caller is refused; the key opens it.
        let host = remote(&backend);
        assert_eq!(backend.http("GET", "/api/provider-catalog", &as_refs(&host, &[]), b"").status, 401);
        let bearer = format!("Bearer {key}");
        assert_eq!(backend.http("GET", "/api/provider-catalog", &as_refs(&host, &[("authorization", &bearer)]), b"").status, 200);
        key
    };
    let again = Backend::start(&stores, &Options::default().fresh_install());
    assert_eq!(std::fs::read_to_string(&key_file).unwrap().trim(), first_key, "a restart reuses the key");
    drop(again);

    let short = Stores::new();
    let too_short = Backend::start(&short, &Options { token: Some("short".into()), ..Options::default() });
    let refused = too_short.get("/api/provider-catalog");
    assert_eq!(refused.status, 503, "a weak key must fail closed");
    assert_eq!(refused.json()["error"], "auth_misconfigured");

    let empty = Stores::new();
    std::fs::write(empty.root.path().join("empty-key"), "\n").unwrap();
    let named = Backend::start(
        &empty,
        &Options::default().env("UNLEASHD_AUTH_TOKEN_FILE", empty.root.path().join("empty-key").display().to_string()).fresh_install(),
    );
    assert_eq!(named.get("/api/provider-catalog").status, 503, "an empty named key file is an error, not a reason to invent a key");
    assert!(!empty.data().join("auth-token").exists());

    let open = Stores::new();
    let opted_out = Backend::start(&open, &Options::default());
    let host = remote(&opted_out);
    assert_eq!(opted_out.http("GET", "/api/provider-catalog", &as_refs(&host, &[]), b"").status, 200);
    assert!(!open.data().join("auth-token").exists(), "opting out creates no key");
}
