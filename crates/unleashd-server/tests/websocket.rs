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
