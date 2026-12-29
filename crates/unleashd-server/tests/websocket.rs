//! Guards for the WebSocket command channel, against the real binary and a real socket
//! (Node era: `server/test/websocket-lifecycle.test.ts`, `wire-v3.test.ts`, deleted in 1f40427).

mod common;

use common::*;
use serde_json::json;
use std::io::{Read, Write};
use std::net::TcpStream;
use std::time::Duration;

const PROTOCOL_MISMATCH_CLOSE_CODE: u16 = 4426;

/// Connect, hello, a create command and its patch, over a real socket. The hello is protocol v4
/// and, being small here, a text frame; the create is acknowledged under its own command id and
/// the done toggle is ONE small typed `patch`, never the conversation (v2 re-sent 1.36 MB to
/// every socket for a 1,099-message chat).
#[tokio::test]
async fn connect_hello_create_and_a_done_patch() {
    let stores = Stores::new();
    let backend = Backend::start(&stores, &Options::default());
    let mut ws = Ws::open(&backend).await;

    let hello = ws.hello().await;
    assert_eq!(hello["protocol"]["version"], PROTOCOL);
    assert!(!ws.last_was_binary, "an empty hello is far below the gzip threshold");
    assert_eq!(hello["rows"].as_array().map(Vec::len), Some(0), "a fresh store lists nothing: {hello}");

    ws.send(create_chat("cmd-1", "chat-1", &stores.workspace(), None)).await;
    let ack = ws.until("the ack for cmd-1", |f| f["type"] == "ack" && f["commandId"] == "cmd-1").await;
    assert_eq!(ack["result"]["t"], "created", "{ack}");
    assert_eq!(ack["result"]["rows"]["rows"][0]["id"], "chat-1");

    ws.send(json!({ "type": "set_conversation_done", "conversationId": "chat-1", "done": true })).await;
    let patch = ws.until("the done patch", |f| f["type"] == "patch").await;
    assert_eq!(patch, json!({ "type": "patch", "id": "chat-1", "patch": { "t": "done", "done": true } }));
    assert!(patch.to_string().len() < 200, "a done patch is {} bytes", patch.to_string().len());

    // A command the server cannot parse is rejected under its own id, not dropped.
    ws.send(json!({ "type": "queue_message", "commandId": "cmd-2", "conversationId": "nope", "content": "x" })).await;
    let rejected = ws.until("the rejection", |f| f["type"] == "ack" && f["commandId"] == "cmd-2").await;
    assert_eq!(rejected["result"]["t"], "rejected");
    ws.close().await;
}

/// The owner can send straight to an old DM without opening it again after a workspace move.
#[tokio::test]
async fn dm_follows_a_renamed_checkout() {
    let stores = Stores::new();
    let old = stores.workspace();
    let new = old.with_file_name("renamed");
    for args in
        [vec!["init", "-q"], vec!["-c", "user.name=Test", "-c", "user.email=test@example.org", "commit", "-qm", "root", "--allow-empty"]]
    {
        assert!(tokio::process::Command::new("git").current_dir(&old).args(args).status().await.unwrap().success());
    }
    stores.write_bin("claude", "#!/bin/sh\npwd -P > \"$FAKE_DIR/cwd\"\necho '{\"type\":\"result\",\"subtype\":\"success\"}'\n");
    let backend = Backend::start(&stores, &Options::default().executing());
    let workspace = create_workspace(&backend, &stores, "before");
    let buddy = hire(&backend, &workspace, "lead");
    let (status, dm) = backend.api("POST", &format!("/api/buddies/{buddy}/direct"), None);
    assert_eq!(status, 200, "{dm}");
    std::fs::rename(&old, &new).unwrap();
    let (status, moved) = backend.api("POST", "/api/buddies/workspaces", Some(json!({ "rootPath": new })));
    assert_eq!(status, 201, "{moved}");
    assert_eq!(moved["id"], workspace);

    let mut ws = Ws::open(&backend).await;
    ws.hello().await;
    ws.send(json!({ "type": "queue_message", "conversationId": dm["conversationId"], "commandId": "send", "content": "hello" })).await;
    let ack = ws.until("send", |f| f["commandId"] == "send").await;
    assert_eq!(ack["result"]["t"], "accepted", "{ack}");
    ws.until("turn settled", |f| f["type"] == "message_complete" && f["conversationId"] == dm["conversationId"]).await;
    assert_eq!(stores.read_marker("cwd").trim(), new.canonicalize().unwrap().to_str().unwrap(), "{}", backend.log());
}

/// A hello at or above 16 KB is ONE gzip binary frame (axum's tungstenite has no
/// permessage-deflate; the 729 KB hello went out raw on every connect). The client inflates it.
#[tokio::test]
async fn a_big_hello_is_one_gzip_binary_frame() {
    let stores = Stores::new();
    let backend = Backend::start(&stores, &Options::default());
    let mut creator = Ws::open(&backend).await;
    creator.hello().await;
    for n in 0..150 {
        let (command, id) = (format!("c{n}"), format!("chat-{n:03}"));
        creator.send(create_chat(&command, &id, &stores.workspace(), None)).await;
        creator.until("created", |f| f["type"] == "ack" && f["commandId"] == command.as_str()).await;
    }

    let mut ws = Ws::open(&backend).await;
    let hello = ws.hello().await;
    assert!(ws.last_was_binary, "a hello this big must arrive gzipped");
    assert_eq!(hello["rows"].as_array().map(Vec::len), Some(150));

    // wire-v3: the hello is ROWS ONLY inside a per-row byte budget (1.87 MB / 1,161 rows = 1,610 B
    // before v3; the budget is 300 B). No bodies, no detail.
    let per_row = hello.to_string().len() / 150;
    assert!(per_row <= 300, "hello spends {per_row} B per row (budget 300)");
    let keys: Vec<&str> = hello.as_object().unwrap().keys().map(String::as_str).collect();
    assert!(!keys.contains(&"messages") && !keys.contains(&"conversations"), "hello keys: {keys:?}");
}

/// A tab built before protocol v3 names no protocol and a v3 tab names 3: both are closed with the
/// typed code, so the tab shows "reload" instead of a list that silently stopped updating.
#[tokio::test]
async fn a_socket_naming_another_protocol_is_closed_with_4426() {
    let stores = Stores::new();
    let backend = Backend::start(&stores, &Options::default());
    for query in ["", "?protocol=3", "?protocol=five"] {
        let mut ws = Ws::connect(&backend.ws_url(query), &[]).await.expect("the upgrade itself succeeds");
        let (code, reason) = ws.closed_with().await;
        assert_eq!((code, reason.as_str()), (PROTOCOL_MISMATCH_CLOSE_CODE, "protocol 4"), "query {query:?}");
    }
    // The control: naming v4 is NOT closed.
    let mut ok = Ws::open(&backend).await;
    ok.hello().await;
    assert!(ok.stays_open_for(Duration::from_millis(300)).await);
}

/// Liveness: a peer that finished the handshake and went silent (a slept laptop, a dead link
/// behind a proxy) is dropped within a few ping intervals; one that answers pings is kept.
#[tokio::test]
async fn a_half_open_peer_is_dropped_and_a_responsive_one_kept() {
    let stores = Stores::new();
    let backend = Backend::start(&stores, &Options::default().env("UNLEASHD_WS_LIVENESS_MS", "100"));
    let mut responsive = Ws::open(&backend).await;
    responsive.hello().await;

    // Raw TCP: the handshake, then never a pong. It reads on a thread so a server close is seen.
    let mut silent = TcpStream::connect(("127.0.0.1", backend.port)).unwrap();
    silent.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
    silent
        .write_all(
            format!(
                "GET /ws?protocol={PROTOCOL} HTTP/1.1\r\nHost: 127.0.0.1:{}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\
                 Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n",
                backend.port
            )
            .as_bytes(),
        )
        .unwrap();
    let silent_peer = tokio::task::spawn_blocking(move || {
        let mut sink = [0u8; 4096];
        loop {
            match silent.read(&mut sink) {
                Ok(0) => return true,
                Ok(_) => {}
                // A reset is the server closing; a read timeout is the server never doing so.
                Err(error) => return error.kind() == std::io::ErrorKind::ConnectionReset,
            }
        }
    });
    // The responsive peer reads (and so pongs) while the silent one is judged.
    let (dropped, kept) = tokio::join!(silent_peer, responsive.stays_open_for(Duration::from_millis(1500)));
    assert!(dropped.unwrap(), "a silent half-open socket was never terminated");
    assert!(kept, "a peer that pongs must stay connected");
}

#[tokio::test]
async fn a_bounded_hello_pages_and_detail_hydrates_older_row() {
    let stores = Stores::new();
    let backend = Backend::start(&stores, &Options::default().env("UNLEASHD_HELLO_ROW_LIMIT", "5"));
    let mut creator = Ws::open(&backend).await;
    creator.hello().await;
    for n in 0..12 {
        let (command, id) = (format!("c{n}"), format!("chat-{n:02}"));
        creator.send(create_chat(&command, &id, &stores.workspace(), None)).await;
        creator.until("created", |f| f["type"] == "ack" && f["commandId"] == command.as_str()).await;
        // Mark done so the open-chat reserve does not pull all 12 back into hello.
        creator.send(json!({ "type": "set_conversation_done", "conversationId": id, "done": true })).await;
        creator.until("done patch", |f| f["type"] == "patch" && f["id"] == id.as_str() && f["patch"]["done"] == true).await;
    }

    let mut ws = Ws::open(&backend).await;
    let hello = ws.hello().await;
    assert_eq!((hello["totalRows"].as_u64(), hello["hasMore"].as_bool()), (Some(12), Some(true)), "{hello}");
    let hello_rows = hello["rows"].as_array().unwrap();
    assert_eq!(hello_rows.len(), 5, "{hello}");
    let mut seen: Vec<String> = hello_rows.iter().map(|r| r["id"].as_str().unwrap().to_string()).collect();

    let mut cursor = hello["nextCursor"].clone();
    assert_eq!(cursor["id"], hello_rows[4]["id"]);
    loop {
        let url = format!(
            "/api/conversations?limit=5&beforeActivityAt={}&beforeId={}",
            cursor["activityAt"].as_f64().unwrap(),
            cursor["id"].as_str().unwrap()
        );
        let reply = backend.get(&url);
        assert_eq!(reply.status, 200, "{}", reply.text());
        let page = reply.json();
        assert_eq!(page["totalRows"], 12);
        for row in page["rows"].as_array().unwrap() {
            seen.push(row["id"].as_str().unwrap().to_string());
        }
        if !page["hasMore"].as_bool().unwrap() {
            assert_eq!(page.get("nextCursor"), Some(&serde_json::Value::Null), "final page must emit explicit null nextCursor");
            break;
        }
        cursor = page["nextCursor"].clone();
    }
    let unique: std::collections::HashSet<&str> = seen.iter().map(String::as_str).collect();
    assert_eq!((seen.len(), unique.len()), (12, 12), "zero gaps or duplicates: {seen:?}");

    let older = seen.last().unwrap();
    assert!(!hello_rows.iter().any(|r| r["id"] == older.as_str()));
    let reply = backend.get(&format!("/api/conversations/{older}"));
    assert_eq!(reply.status, 200, "{}", reply.text());
    let detail = reply.json();
    assert_eq!(detail["row"]["id"], older.as_str());
    assert_eq!(detail["row"]["kind"], json!({ "t": "chat" }));
    assert_eq!(detail["row"]["done"], true);
    assert_eq!(detail["row"]["run"], "idle");
    assert!(detail["row"]["parent"].is_null());
    assert_eq!(detail["row"]["cwd"], stores.workspace().to_string_lossy().as_ref());

    for bad in ["/api/conversations?limit=0", "/api/conversations?beforeActivityAt=1", "/api/conversations?beforeActivityAt=nan&beforeId=x"]
    {
        assert_eq!(backend.get(bad).status, 400, "{bad}");
    }
    ws.close().await;
    creator.close().await;
}
