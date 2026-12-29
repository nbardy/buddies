// Live-DB upgrade safety guard (2026-12-29): opening a pre-silo database that carries
// `thread_read.conversation_id` across multiple threads, an awaiting worker request whose return
// address lived only in `thread_read`, historical `to_worker`/`to_parent` runs, and older steering
// columns MUST:
// 1. Backfill `post.return_conversation_id` for awaiting requests before clearing `thread_read.conversation_id`.
// 2. Preserve every `thread_read.last_ord` cursor (zero re-delivery of old posts).
// 3. Decode all historical `run` rows cleanly with zero `CoreError::Corrupt`.
// 4. Route the awaiting worker's answer to its original spawning conversation AND strictly silo
//    two threads that previously shared one `thread_read.conversation_id`.

mod common;

use common::{WS, buddy, fixture, lease};
use rusqlite::Connection;
use unleashd_buddies::Store;
use unleashd_buddies::types::*;

#[test]
fn pre_silo_live_db_upgrades_non_destructively_and_preserves_awaiting_worker_returns() {
    let f = fixture();
    let path = f.path.clone();
    drop(f.store);

    // Simulate a pre-2026-12-29 database: no `post.return_conversation_id`, no
    // `run.steered_through_ord`/`steered_after_ord`, and multiple threads sharing one
    // `thread_read.conversation_id` plus an awaiting self-worker request.
    {
        let conn = Connection::open(&path).unwrap();
        conn.execute_batch(
            "ALTER TABLE post DROP COLUMN return_conversation_id;
             ALTER TABLE run DROP COLUMN steered_through_ord;
             ALTER TABLE run DROP COLUMN steered_after_ord;
             CREATE INDEX IF NOT EXISTS thread_read_conversation ON thread_read(conversation_id) WHERE conversation_id IS NOT NULL;
             INSERT INTO channel (id, workspace_id, kind, name, purpose, created_at)
               VALUES ('ch_pub', 'ws_1', 'public', 'gen', 'p', '2026-12-01T00:00:00.000Z');
             INSERT INTO channel (id, workspace_id, kind, member_key, created_at)
               VALUES ('dm_mid', 'ws_1', 'direct', 'mid', '2026-12-01T00:00:00.000Z');
             INSERT INTO channel_member (channel_id, member) VALUES ('dm_mid', 'mid');
             INSERT INTO post (id, channel_id, author_id, body, created_at, ord)
               VALUES ('p_t1', 'ch_pub', NULL, 'old thread 1', '2026-12-01T00:00:01.000Z', '0001');
             INSERT INTO post (id, channel_id, author_id, body, created_at, ord)
               VALUES ('p_t2', 'ch_pub', NULL, 'old thread 2', '2026-12-01T00:00:02.000Z', '0002');
             INSERT INTO post (id, channel_id, author_id, body, request, created_at, ord)
               VALUES ('p_req', 'dm_mid', 'mid', 'in-flight worker', 'awaiting', '2026-12-01T00:00:03.000Z', '0003');
             INSERT INTO thread_read (reader, root_id, last_ord, updated_at, conversation_id) VALUES
               ('mid', 'p_t1', '0001', '2026-12-01T00:00:01.000Z', 'shared-conv'),
               ('mid', 'p_t2', '0002', '2026-12-01T00:00:02.000Z', 'shared-conv'),
               ('mid', 'p_req', '0003', '2026-12-01T00:00:03.000Z', 'spawner-conv');
             INSERT INTO run (id, input_key, attempt, input_kind, input_id, buddy_id, workspace_id, conversation_id, status, ready_at, created_at, delivery_scope, steered_at, noticed_ord, steered_boundary)
               VALUES ('r_hist', 'message:p_t1:mid', 1, 'deliver', 'p_t1', 'mid', 'ws_1', 'shared-conv', 'complete', '2026-12-01T00:00:04.000Z', '2026-12-01T00:00:04.000Z', 'to_parent', '2026-12-01T00:00:05.000Z', '0001', 'buddy_tool');",
        )
        .unwrap();
    }

    let mut s = Store::open(path.to_str().unwrap()).unwrap();

    // 1. Historical `to_parent` run decodes cleanly without CoreError::Corrupt.
    let hist = s.list_runs(RunQuery::Buddy { buddy_id: "mid".into() }, 20).unwrap();
    assert_eq!(hist.len(), 1);
    assert!(matches!(hist[0].input, RunInput::Message { to: RequestEndpoint::Parent, .. }));

    // 2. Stale `thread_read.conversation_id` rows were cleared while `last_ord` survived.
    let (non_null_subs, kept_marks): (i64, i64) = {
        let conn = Connection::open(&path).unwrap();
        conn.query_row(
            "SELECT (SELECT count(*) FROM thread_read WHERE conversation_id IS NOT NULL),
                    (SELECT count(*) FROM thread_read WHERE reader = 'mid' AND last_ord <> '')",
            [],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .unwrap()
    };
    assert_eq!(non_null_subs, 0, "all stale cross-thread subscriptions cleared");
    assert_eq!(kept_marks, 3, "every last_ord watermark preserved");

    // 3. The pre-upgrade awaiting worker request preserved its return address and still returns there!
    let answer = s
        .answer(
            &buddy("mid"),
            AnswerInput {
                request_id: "p_req".into(),
                body: "worker finished after upgrade".into(),
                evidence: vec![],
                from_conversation_id: Some("worker-conv".into()),
                key: "ans-upgrade".into(),
            },
        )
        .unwrap();
    let back = s.claim_run(lease(60_000), &[]).unwrap().expect("worker return reaches spawner");
    assert_eq!(
        (&back.run.input, back.run.conversation_id.as_deref()),
        (&RunInput::Message { post_id: answer.id, to: RequestEndpoint::Parent }, Some("spawner-conv"))
    );
    s.settle_run(&back.run.id, &back.lease_token, Outcome::Complete { text: "ok".into() }).unwrap();

    // 4. New posts in p_t1 never pull in p_t2 and never re-deliver historical posts.
    let post = |root: &str, body: &str, key: &str| PostInput {
        kind: PostKind::Inform,
        body: body.into(),
        purpose: None,
        evidence: vec![],
        reply_to_id: Some(root.into()),
        task_id: None,
        from_conversation_id: None,
        mentions: vec![Mention { buddy_id: "mid".into(), config: None }],
        run_config: None,
        broadcast: false,
        key: key.into(),
    };
    s.post(&Actor::Owner, ChannelRef::Id { id: "ch_pub".into() }, post("p_t1", "new in t1", "nt1")).unwrap();
    s.post(&Actor::Owner, ChannelRef::Id { id: "ch_pub".into() }, post("p_t2", "new in t2", "nt2")).unwrap();
    let c1 = s.claim_run(lease(60_000), &[]).unwrap().unwrap();
    let Delivery::Posts { posts, .. } = s.deliver_posts(&c1.run.id).unwrap() else { panic!() };
    assert_eq!(posts.iter().map(|p| p.body.as_str()).collect::<Vec<_>>(), ["new in t1"], "strictly siloed & no old re-delivery");
    let _ = WS;
}
