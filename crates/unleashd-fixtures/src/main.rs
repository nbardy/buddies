//! Seeds a fresh Buddies store for the end-to-end suite: `unleashd-fixtures <db-path> <repos-dir>`.
//!
//! Every row goes through the crate's own write API (never SQL), so the store holds only states the
//! product can reach. The structure is fixed; ids and timestamps are whatever the crate assigns.
//! Prints the manifest's Buddies half as JSON on stdout (test/e2e/fixture/seed.mjs adds the
//! transcripts and writes `<root>/manifest.json`).
//!
//! Why it exists: the native server's serde wrote `Option::None` as `null`, the client called
//! `post.purpose.replaceAll` on it, and every channel holding a purpose-less post crashed
//! (2026-12-14). No store had every optional-field variant side by side; this one does, and each
//! variant is named in `variants` so a test can say which one broke.

use serde_json::{Value, json};
use std::collections::{BTreeMap, HashMap};
use unleashd_buddies::Store;
use unleashd_buddies::types::*;

const OWNER: Actor = Actor::Owner;
/// Long enough that no claim gate ever ends a run this seeder leaves `running`.
const BUDGETS: RunBudgets = RunBudgets { lease_ms: 30 * 86_400_000, chat_deadline_ms: 86_400_000, turn_deadline_ms: 3_600_000 };

fn buddy(id: &str) -> Actor {
    Actor::Buddy { id: id.to_string() }
}

/// What the drain does with a claimed run.
#[derive(Clone)]
enum Act {
    /// Settle complete; a request's recipient answers it first.
    Complete,
    /// Settle complete without answering (a delivery the Buddy chose not to reply to).
    Silent,
    Fail {
        code: &'static str,
        error: &'static str,
    },
    Cancel,
    /// Leave it running.
    Hold,
    /// Leave it running with a stop requested.
    CancelRequest,
}

struct Seed {
    s: Store,
    n: u64,
    variants: BTreeMap<&'static str, Value>,
    /// Post id -> what to do with the run it starts (default `Complete`).
    plan: HashMap<String, Act>,
    held: Vec<Claim>,
}

impl Seed {
    fn key(&mut self) -> String {
        self.n += 1;
        format!("seed-{}", self.n)
    }

    fn note(&mut self, name: &'static str, what: &str, ids: Value) {
        self.variants.insert(name, json!({ "covers": what, "ids": ids }));
    }

    fn input(&mut self, body: &str) -> PostInput {
        PostInput {
            kind: PostKind::Inform,
            body: body.into(),
            purpose: None,
            evidence: vec![],
            reply_to_id: None,
            task_id: None,
            from_conversation_id: None,
            mentions: vec![],
            run_config: None,
            broadcast: false,
            key: self.key(),
        }
    }

    fn post(&mut self, actor: &Actor, to: ChannelRef, body: &str, edit: impl FnOnce(&mut PostInput)) -> Post {
        let mut input = self.input(body);
        edit(&mut input);
        self.s.post(actor, to, input).expect("post")
    }

    fn say(&mut self, actor: &Actor, channel: &str, body: &str) -> Post {
        self.post(actor, ChannelRef::Id { id: channel.into() }, body, |_| {})
    }

    fn reply(&mut self, actor: &Actor, channel: &str, parent: &str, body: &str) -> Post {
        self.post(actor, ChannelRef::Id { id: channel.into() }, body, |p| p.reply_to_id = Some(parent.into()))
    }

    fn react(&mut self, actor: &Actor, post: &str, emoji: &str) {
        let key = self.key();
        self.s.react_post(actor, post, emoji, true, &key).expect("react");
    }

    fn answer(&mut self, actor: &Actor, request: &str, body: &str, evidence: Vec<String>) -> Post {
        let key = self.key();
        self.s
            .answer(actor, AnswerInput { request_id: request.into(), body: body.into(), evidence, from_conversation_id: None, key })
            .expect("answer")
    }

    fn task(&mut self, owner: &str, parent: Option<&str>, title: &str, done: &str) -> Task {
        let key = self.key();
        let write = TaskWrite::Create {
            owner_id: owner.into(),
            parent_id: parent.map(Into::into),
            title: title.into(),
            done_criteria: done.into(),
            key,
        };
        self.s.upsert_task(&OWNER, write).expect("task create")
    }

    fn update_task(&mut self, task: &Task, changes: TaskChanges) -> Task {
        let key = self.key();
        self.s
            .upsert_task(&OWNER, TaskWrite::Update { task_id: task.id.clone(), base_revision: task.revision, changes, key })
            .expect("task update")
    }

    fn doc(&mut self, buddy_id: &str, kind: DocKind, contents: &[&str]) {
        for (base, content) in contents.iter().enumerate() {
            let key = self.key();
            let doc = DocRef { buddy_id: buddy_id.into(), scope: DocScope::Buddy, kind, name: String::new() };
            let reason = if base == 0 { "first draft".to_string() } else { format!("revision {}", base + 1) };
            self.s.write_doc(&OWNER, DocWrite { doc, content: (*content).into(), base_revision: base as i64, reason, key }).expect("doc");
        }
    }

    /// Claims every claimable run and ends it as `plan` says. Runs it holds stay claimed.
    fn drain(&mut self) {
        for _ in 0..1000 {
            let Some(claim) = self.s.claim_run(BUDGETS, &[]).expect("claim") else { return };
            let post_id = match &claim.run.input {
                RunInput::Post { post_id } | RunInput::Deliver { post_id } | RunInput::Message { post_id, .. } => Some(post_id.clone()),
                RunInput::Chat { .. } => None,
            };
            let act = post_id.as_ref().and_then(|id| self.plan.get(id)).cloned().unwrap_or(Act::Complete);
            let (run, token) = (claim.run.id.clone(), claim.lease_token.clone());
            let settle = |s: &mut Store, outcome| s.settle_run(&run, &token, outcome).expect("settle");
            match act {
                Act::Complete => {
                    if let RunInput::Post { post_id } = &claim.run.input {
                        let request = self.s.get_post(&OWNER, post_id).expect("request");
                        if request.request == RequestState::Awaiting {
                            self.answer(
                                &buddy(&claim.run.buddy_id),
                                post_id,
                                "Done. Summary of what changed is in the evidence.",
                                vec!["crates/unleashd-buddies/src/types.rs".into(), "https://example.invalid/ci/run/42".into()],
                            );
                        }
                    }
                    settle(&mut self.s, Outcome::Complete { text: "done".into() });
                }
                Act::Silent => {
                    settle(&mut self.s, Outcome::Complete { text: String::new() });
                }
                Act::Fail { code, error } => {
                    settle(&mut self.s, Outcome::Failed { code: code.into(), error: error.into() });
                }
                Act::Cancel => {
                    settle(&mut self.s, Outcome::Cancelled { reason: "stopped by the owner".into() });
                }
                Act::Hold => self.held.push(claim),
                Act::CancelRequest => {
                    self.s.cancel_run(&OWNER, &run).expect("cancel request");
                    self.held.push(claim);
                }
            }
        }
        panic!("drain did not settle: runs keep enqueueing runs");
    }

    /// Takes the one held claim for this post out of `held`.
    fn take_held(&mut self, post_id: &str) -> Claim {
        let at = self
            .held
            .iter()
            .position(|c| matches!(&c.run.input, RunInput::Deliver { post_id: p } | RunInput::Post { post_id: p } if p == post_id))
            .expect("held run");
        self.held.remove(at)
    }
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let [_, db, repos] = args.as_slice() else {
        eprintln!("usage: unleashd-fixtures <buddies-db-path> <repos-dir>");
        std::process::exit(2);
    };
    if std::path::Path::new(db).exists() {
        eprintln!("refusing to seed over an existing store: {db}");
        std::process::exit(2);
    }
    let mut seed = Seed { s: Store::open(db).expect("open store"), n: 0, variants: BTreeMap::new(), plan: HashMap::new(), held: vec![] };
    let manifest = build(&mut seed, repos);
    println!("{}", serde_json::to_string_pretty(&manifest).unwrap());
}

fn build(seed: &mut Seed, repos: &str) -> Value {
    let folder = |name: &str| {
        let path = format!("{repos}/{name}");
        std::fs::create_dir_all(&path).expect("repo dir");
        path
    };

    // ---- workspaces and the team -------------------------------------------------------------
    let ws = seed
        .s
        .create_workspace(
            &OWNER,
            WorkspaceInput { name: "Acme Rocket".into(), root_path: folder("acme-rocket"), repository_identity: None },
        )
        .unwrap();
    let side = seed
        .s
        .create_workspace(
            &OWNER,
            WorkspaceInput {
                name: "Side Quest".into(),
                root_path: folder("side-quest"),
                repository_identity: Some("github.com/example/side-quest".into()),
            },
        )
        .unwrap();
    let mk = |seed: &mut Seed,
              ws: &str,
              slug: &str,
              name: &str,
              role: &str,
              manager: ManagerRef,
              provider: Option<&str>,
              model: Option<&str>,
              effort: Option<&str>| {
        let key = seed.key();
        let b = seed
            .s
            .create_buddy(
                &OWNER,
                BuddyCreate {
                    workspace_id: ws.into(),
                    slug: slug.into(),
                    name: name.into(),
                    role: role.into(),
                    manager,
                    provider: provider.map(Into::into),
                    model: model.map(Into::into),
                    reasoning_effort: effort.map(Into::into),
                    key,
                },
            )
            .unwrap();
        // Room for the runs this seeder leaves running beside the ones it drains.
        let key = seed.key();
        seed.s
            .update_buddy(
                &OWNER,
                BuddyUpdate { buddy_id: b.id.clone(), changes: BuddyChanges { max_active_runs: Some(10), ..Default::default() }, key },
            )
            .unwrap()
    };
    let ada = mk(seed, &ws.id, "ada", "Ada", "Engineering lead", ManagerRef::Nobody, Some("claude"), Some("claude-opus-5-5"), Some("high"));
    let bo =
        mk(seed, &ws.id, "bo", "Bo", "Backend engineer", ManagerRef::Buddy { id: ada.id.clone() }, Some("codex"), Some("gpt-6-sol"), None);
    let cy = mk(seed, &ws.id, "cy", "Cy", "Junior engineer", ManagerRef::Buddy { id: bo.id.clone() }, None, None, None);
    let dee = mk(seed, &ws.id, "dee", "Dee", "Designer", ManagerRef::Nobody, Some("claude"), None, None);
    let eve = mk(seed, &ws.id, "eve", "Eve", "Former contractor", ManagerRef::Buddy { id: ada.id.clone() }, Some("codex"), None, None);
    let solo = mk(seed, &side.id, "solo", "Solo", "Does everything", ManagerRef::Nobody, None, None, None);
    let (a, b, c, d) = (buddy(&ada.id), buddy(&bo.id), buddy(&cy.id), buddy(&dee.id));
    seed.note("buddy_full_profile", "provider, model and effort all set", json!([ada.id]));
    seed.note("buddy_default_profile", "no provider, model or effort (all optional fields absent)", json!([cy.id, solo.id]));
    seed.note("buddy_manager_chain", "Ada -> Bo -> Cy reporting chain", json!([ada.id, bo.id, cy.id]));

    // ---- memory ---------------------------------------------------------------------------------
    seed.doc(&ada.id, DocKind::Soul, &["# Ada\n\nCalm, exact, ships small reviewed steps. Prefers evidence over opinion."]);
    seed.doc(
        &ada.id,
        DocKind::Working,
        &["## Now\n- v2 migration\n", "## Now\n- v2 migration: schema done, load test blocked\n\n## Next\n- docs review\n"],
    );
    seed.doc(
        &ada.id,
        DocKind::LongTerm,
        &["## Lessons\n1. Never write `null` where the contract says optional.\n2. `skip_serializing_if` on every Option.\n"],
    );
    seed.doc(&bo.id, DocKind::Soul, &["Bo: terse, backend-first."]);
    seed.note("memory_all_kinds", "soul, working (2 revisions) and long-term memory", json!([ada.id]));
    seed.note("memory_soul_only", "soul only; working and long-term never written", json!([bo.id]));
    seed.note("memory_none", "no memory docs at all", json!([cy.id, dee.id]));

    // ---- public channels ------------------------------------------------------------------------
    let inbox = seed.s.inbox(&OWNER, &ws.id).unwrap();
    let general = inbox
        .channels
        .iter()
        .find_map(|u| match &u.channel.kind {
            ChannelKind::Public { name, .. } if name == "general" => Some(u.channel.id.clone()),
            _ => None,
        })
        .expect("#general");
    let create = |seed: &mut Seed, name: &str, purpose: &str| {
        let key = seed.key();
        seed.s
            .create_channel(&OWNER, ChannelInput { workspace_id: ws.id.clone(), name: name.into(), purpose: purpose.into(), key })
            .unwrap()
            .id
    };
    let design = create(seed, "design", "Design reviews, mockups and UI decisions");
    let empty = create(seed, "quiet", "");
    let launch = create(seed, "launch-2025", "The old launch");
    let renamed = create(seed, "scratch", "Throwaway notes");
    seed.note("channel_empty", "public channel with no posts and an empty purpose", json!([empty]));

    // #general: one post per optional-field variant.
    let plain = seed.say(&OWNER, &general, "Morning all. Plain owner post: no purpose, no evidence, no thread.");
    seed.note("post_no_purpose", "post with `purpose` absent: the 2026-12-14 crash (`post.purpose.replaceAll` on null)", json!([plain.id]));
    let purposed = seed.post(&a, ChannelRef::Id { id: general.clone() }, "Status: schema migration merged, load test next.", |p| {
        p.purpose = Some("status_update".into())
    });
    seed.note("post_purpose_set", "post with `purpose` set", json!([purposed.id]));
    let evidence = seed.post(&b, ChannelRef::Id { id: general.clone() }, "Benchmarks attached.", |p| {
        p.evidence = vec![
            "bench/results-2026-12-01.md".into(),
            "https://example.invalid/pr/123".into(),
            "crates/unleashd-server/src/lib.rs:42".into(),
        ];
    });
    seed.note("post_evidence", "post with an evidence list of paths and URLs", json!([evidence.id]));
    let edited = seed.say(&OWNER, &general, "Draft: lets ship friday");
    let key = seed.key();
    let edited = seed.s.edit_post(&OWNER, &edited.id, "Edited: let's ship **Friday** after the load test.", 1, &key).unwrap();
    seed.note("post_edited", "owner post edited once (editRevision 2, editedAt set)", json!([edited.id]));
    seed.react(&OWNER, &purposed.id, "👍");
    seed.react(&a, &purposed.id, "👍");
    seed.react(&b, &purposed.id, "🎉");
    seed.react(&OWNER, &evidence.id, "🚀");
    seed.note("post_reactions", "reactions from the owner and Buddies, one emoji shared", json!([purposed.id, evidence.id]));
    let markdown = seed.say(&d, &general, &long_markdown());
    seed.note("post_long_markdown", "long markdown: headings, table, code, lists, links (collapsed preview)", json!([markdown.id]));
    let unicode = seed.say(
        &c,
        &general,
        "Ünïcödé ✓ — emoji 🧪🚀, RTL שלום, CJK 你好, zero-width\u{200b}joiner, <script>alert(1)</script> & ampersand",
    );
    seed.note("post_unicode_html", "unicode, RTL, CJK and literal HTML in a body", json!([unicode.id]));
    let farewell = seed.say(&buddy(&eve.id), &general, "Handing my work to Bo; signing off.");
    let key = seed.key();
    seed.s
        .update_buddy(
            &OWNER,
            BuddyUpdate {
                buddy_id: eve.id.clone(),
                changes: BuddyChanges { status: Some(BuddyStatus::Archived), ..Default::default() },
                key,
            },
        )
        .unwrap();
    seed.note("post_by_archived_buddy", "post whose author is now archived", json!([farewell.id, eve.id]));

    // A thread with a broadcast reply and two reply_failed notices.
    let root = seed.post(&OWNER, ChannelRef::Id { id: general.clone() }, "@Ada @Bo can one of you look at the flaky test?", |p| {
        p.mentions = vec![Mention { buddy_id: ada.id.clone(), config: None }, Mention { buddy_id: bo.id.clone(), config: None }];
    });
    seed.plan.insert(root.id.clone(), Act::Silent);
    seed.drain();
    let r1 = seed.reply(&a, &general, &root.id, "Looking. It's the timer in run-lease.");
    let r2 = seed.post(&b, ChannelRef::Id { id: general.clone() }, "Fixed in #128 — also posting to the channel.", |p| {
        p.reply_to_id = Some(r1.id.clone());
        p.broadcast = true;
    });
    let retryable =
        seed.post(&c, ChannelRef::Id { id: general.clone() }, "Couldn’t reply: You've hit your weekly limit · resets Mon 9am", |p| {
            p.reply_to_id = Some(root.id.clone());
            p.purpose = Some("reply_failed".into());
        });
    let fatal = seed.post(&d, ChannelRef::Id { id: general.clone() }, "Couldn’t reply: process exited with code 1", |p| {
        p.reply_to_id = Some(root.id.clone());
        p.purpose = Some("reply_failed".into());
    });
    seed.drain();
    seed.note("thread_replies", "thread root with nested replies", json!([root.id, r1.id]));
    seed.note("post_broadcast_reply", "reply also sent to the channel (broadcast)", json!([r2.id]));
    seed.note("post_reply_failed", "reply_failed notices: one retryable (weekly limit), one not", json!([retryable.id, fatal.id]));

    // Workers: Ada, woken in a public thread, starts a worker for herself and one for her report Bo.
    let ask = seed.post(&OWNER, ChannelRef::Id { id: general.clone() }, "@Ada please audit every Option field before the release.", |p| {
        p.mentions = vec![Mention { buddy_id: ada.id.clone(), config: None }];
    });
    seed.plan.insert(ask.id.clone(), Act::Hold);
    seed.drain();
    let parent = seed.take_held(&ask.id);
    let worker = RunConfig { provider: "codex".into(), model: Some("gpt-6-sol".into()), reasoning_effort: Some("high".into()) };
    let request = |seed: &mut Seed, members: Vec<Actor>, body: &str| {
        let mut input = seed.input(body);
        input.kind = PostKind::Request;
        input.purpose = Some(body.split(':').next().unwrap().to_string());
        input.run_config = Some(worker.clone());
        seed.s.write_post_from_run(&a, ChannelRef::Direct { members }, input, Some(&parent.run.id)).expect("worker request").post
    };
    let self_worker = request(seed, vec![a.clone()], "Audit types.rs: list every Option without skip_serializing_if");
    let bo_worker = request(seed, vec![a.clone(), b.clone()], "Audit server routes: find hand-written JSON with null");
    let cy_style = request(seed, vec![a.clone(), b.clone()], "Re-run audit: the client side");
    seed.plan.insert(bo_worker.id.clone(), Act::Fail { code: "provider_error", error: "codex exited 1: rate limited" });
    seed.plan.insert(cy_style.id.clone(), Act::Hold);
    seed.drain();
    seed.reply(&a, &general, &ask.id, "Started three workers; one failed on a rate limit, one still running.");
    seed.s.settle_run(&parent.run.id, &parent.lease_token, Outcome::Complete { text: "launched".into() }).unwrap();
    seed.drain();
    let receipt = seed
        .s
        .list_posts(&OWNER, PostQuery::Thread { root_id: ask.id.clone() }, None, 50)
        .unwrap()
        .posts
        .into_iter()
        .find(|p| p.worker_parent_run_id.is_some())
        .expect("worker receipt");
    seed.note(
        "post_worker_receipt",
        "\"I started 3 workers\" receipt: workerParentRunId + workerStatuses (complete, failed, running)",
        json!([receipt.id, parent.run.id]),
    );
    seed.note(
        "post_return_address",
        "worker requests carrying returnThreadId / returnChannelId back to #general",
        json!([self_worker.id, bo_worker.id, cy_style.id]),
    );
    seed.note("request_failed", "request closed as failed, with its run_failed notice", json!([bo_worker.id]));

    // #design: enough posts to page (the API pages at 50) and one thread with many replies.
    for i in 1..=64 {
        let who = [&a, &d, &OWNER, &b][i % 4];
        seed.post(who, ChannelRef::Id { id: design.clone() }, &format!("Design note {i}: spacing token review #{i}"), |p| {
            if i % 5 == 0 {
                p.purpose = Some("design_review".into());
            }
        });
    }
    let long_thread = seed.say(&d, &design, "Mockups for the new channel header — thoughts?");
    let mut last = long_thread.id.clone();
    for i in 1..=30 {
        let who = [&a, &OWNER, &d][i % 3];
        last = seed.reply(who, &design, &last, &format!("Reply {i} in a long thread")).id;
    }
    seed.note("channel_paged", "64 top-level posts: more than one 50-post page", json!([design]));
    seed.note("thread_long", "thread with 30 replies", json!([long_thread.id]));

    // Archived and renamed channels.
    seed.say(&OWNER, &launch, "Launch retro notes live here.");
    seed.say(&a, &launch, "Closing this channel after the retro.");
    let key = seed.key();
    seed.s.set_channel_archived(&OWNER, &launch, true, &key).unwrap();
    seed.note("channel_archived", "archived public channel that still has posts", json!([launch]));
    seed.say(&b, &renamed, "Scratch notes before the rename.");
    let key = seed.key();
    seed.s.rename_channel(&OWNER, &renamed, "scratchpad", &key).unwrap();
    seed.note("channel_renamed", "public channel renamed after its first post", json!([renamed]));

    // ---- direct messages -----------------------------------------------------------------------
    let dm = |members: Vec<Actor>| ChannelRef::Direct { members };
    let owner_ada = || dm(vec![OWNER, buddy(&ada.id)]);
    let hello = seed.post(&OWNER, owner_ada(), "Hi Ada, quick check-in.", |_| {});
    let mut dm_ids = vec![hello.channel_id.clone()];
    seed.post(&a, owner_ada(), "Hi! All good — the v2 work is on track.", |_| {});
    let req = |seed: &mut Seed, from: &Actor, to: ChannelRef, body: &str, act: Option<Act>| {
        let p = seed.post(from, to, body, |p| p.kind = PostKind::Request);
        if let Some(act) = act {
            seed.plan.insert(p.id.clone(), act);
        }
        p
    };
    let answered = req(seed, &OWNER, owner_ada(), "Can you summarise yesterday's incident?", None);
    let cancelled = req(seed, &OWNER, owner_ada(), "Draft the postmortem (never mind, cancelled)", Some(Act::Cancel));
    let failed = req(
        seed,
        &OWNER,
        owner_ada(),
        "Re-run the nightly benchmarks",
        Some(Act::Fail { code: "max_runtime_timeout", error: "turn exceeded its deadline" }),
    );
    let retried =
        req(seed, &OWNER, owner_ada(), "Rebuild the docs site", Some(Act::Fail { code: "provider_error", error: "claude exited 1" }));
    let running = req(seed, &OWNER, owner_ada(), "Watch the deploy and tell me when it's green", Some(Act::Hold));
    let stopping = req(seed, &OWNER, owner_ada(), "Long refactor (stop requested)", Some(Act::CancelRequest));
    let to_owner = req(seed, &a, owner_ada(), "Owner: may I bump the MSRV to 1.90?", None);
    seed.drain();
    let failed_run = seed
        .s
        .list_runs(RunQuery::Buddy { buddy_id: ada.id.clone() }, 200)
        .unwrap()
        .into_iter()
        .find(|r| r.input == RunInput::Post { post_id: retried.id.clone() })
        .unwrap();
    let key = seed.key();
    // The retry (attempt 2) must complete, not fail again like attempt 1.
    seed.plan.remove(&retried.id);
    seed.s.retry_run(&OWNER, &failed_run.id, None, &key).unwrap();
    seed.drain();
    seed.note("dm_owner_buddy", "owner <-> Buddy DM", json!([hello.channel_id]));
    seed.note("request_answered", "owner request answered by the Buddy (answer post with evidence)", json!([answered.id]));
    seed.note("request_cancelled", "request whose run was cancelled", json!([cancelled.id]));
    seed.note("request_failed_timeout", "request failed on max_runtime_timeout", json!([failed.id]));
    seed.note("request_retried", "request failed, retried (attempt 2) and answered", json!([retried.id]));
    seed.note("request_awaiting_running", "request awaiting while its run is running", json!([running.id]));
    seed.note("request_awaiting_cancel_requested", "request awaiting while its run has a stop requested", json!([stopping.id]));
    seed.note("request_to_owner", "Buddy request the owner owes (owner inbox)", json!([to_owner.id]));

    let buddies_dm = || dm(vec![buddy(&ada.id), buddy(&bo.id)]);
    seed.post(&a, buddies_dm(), "Bo, can you take the migration?", |_| {});
    let peer_request = req(seed, &a, buddies_dm(), "Please confirm the index migration is reversible.", None);
    seed.drain();
    dm_ids.push(peer_request.channel_id.clone());
    seed.note("dm_buddy_buddy", "DM between two Buddies, with an answered request", json!([peer_request.channel_id, peer_request.id]));
    let note_to_self = seed.post(&d, dm(vec![buddy(&dee.id)]), "Note to self: check contrast on dark mode.", |_| {});
    dm_ids.push(note_to_self.channel_id.clone());
    seed.note("dm_note_to_self", "single-member DM (a note to self)", json!([note_to_self.channel_id]));

    // ---- tasks ----------------------------------------------------------------------------------
    let ship = seed.task(&ada.id, None, "Ship v2", "v2 serves every route with the new store; no client errors");
    let ship = seed.update_task(
        &ship,
        TaskChanges {
            status: Some(TaskStatus::InProgress),
            next_action: Some("Unblock the load test".into()),
            pin: Some(1),
            evidence: Some(vec!["docs/v2-plan.md".into()]),
            ..Default::default()
        },
    );
    let migrate = seed.task(&bo.id, Some(&ship.id), "Write migration", "Up and down migrations pass");
    seed.update_task(
        &migrate,
        TaskChanges {
            status: Some(TaskStatus::Done),
            evidence: Some(vec!["migrations/0042.sql".into(), "ci run 991".into()]),
            ..Default::default()
        },
    );
    let load = seed.task(&cy.id, Some(&ship.id), "Load test", "p99 < 200ms at 2k rps");
    seed.update_task(
        &load,
        TaskChanges { status: Some(TaskStatus::Blocked), blocked_reason: Some("Staging cluster is down".into()), ..Default::default() },
    );
    let docs = seed.task(&bo.id, Some(&ship.id), "Docs", "Docs reviewed");
    seed.update_task(&docs, TaskChanges { status: Some(TaskStatus::Review), ..Default::default() });
    let dropped = seed.task(&cy.id, Some(&ship.id), "Old approach", "n/a");
    seed.update_task(&dropped, TaskChanges { status: Some(TaskStatus::Cancelled), ..Default::default() });
    let plan = seed.task(&cy.id, Some(&ship.id), "Plan the rollout", "Rollout plan approved");
    let nested = seed.task(&cy.id, Some(&plan.id), "Draft canary steps", "Steps listed");
    let deepest = seed.task(&cy.id, Some(&nested.id), "Pick canary hosts", "Hosts chosen");
    let hiring = seed.task(&dee.id, None, "Hire a designer", "Offer accepted");
    let hiring = seed.update_task(&hiring, TaskChanges { pin: Some(2), ..Default::default() });
    let paused = seed.task(&ada.id, None, "Paused initiative", "Resume next quarter");
    let paused = seed.update_task(&paused, TaskChanges { paused: Some(true), ..Default::default() });
    let lonely = seed.task(&solo.id, None, "Solo's only task", "Done when done");
    let task_ids = [&ship.id, &migrate.id, &load.id, &docs.id, &dropped.id, &plan.id, &nested.id, &deepest.id, &hiring.id, &paused.id];
    seed.note("task_statuses", "tasks in every status: open, in_progress, blocked, review, done, cancelled", json!(task_ids));
    seed.note("task_nested", "three levels of subtasks under a pinned initiative", json!([ship.id, plan.id, nested.id, deepest.id]));
    seed.note("task_paused", "paused top-level task with a queued run waiting on it", json!([paused.id]));

    let comment = seed.post(&OWNER, ChannelRef::Task { task_id: ship.id.clone() }, "How close are we? See also the hiring task.", |p| {
        p.mentions = vec![Mention { buddy_id: bo.id.clone(), config: None }];
    });
    seed.post(&a, ChannelRef::Task { task_id: ship.id.clone() }, &format!("Close. Blocked on {} (staging).", load.id), |p| {
        p.evidence = vec!["status/2026-12-10.md".into()];
        p.purpose = Some("progress".into());
    });
    seed.reply(&b, &comment.channel_id, &comment.id, "Migration is done; docs are in review.");
    seed.drain();
    seed.note("task_channel", "task channel with a mention run, a purpose post and a thread", json!([comment.channel_id]));

    // ---- schedules ------------------------------------------------------------------------------
    for (who, name, enabled, task) in
        [(&ada.id, "Weekday standup", true, Some(ship.id.clone())), (&bo.id, "Weekly dependency sweep", false, None)]
    {
        let key = seed.key();
        seed.s
            .put_schedule(
                &OWNER,
                ScheduleInput {
                    id: None,
                    buddy_id: who.clone(),
                    task_id: task,
                    name: name.into(),
                    cron: "0 9 * * 1-5".into(),
                    timezone: "America/Los_Angeles".into(),
                    prompt: "Post a short status in #general.".into(),
                    enabled,
                    key,
                },
            )
            .unwrap();
    }
    seed.note("schedules", "one enabled schedule tied to a task, one disabled", json!([ada.id, bo.id]));

    // ---- runs left queued (written last: every drain above would have claimed them) -------------
    let queued = req(seed, &OWNER, dm(vec![OWNER, buddy(&bo.id)]), "Queued: rotate the staging keys", None);
    dm_ids.push(queued.channel_id.clone());
    let waiting = seed.post(&OWNER, ChannelRef::Task { task_id: paused.id.clone() }, "@Cy pick this up when it resumes", |p| {
        p.mentions = vec![Mention { buddy_id: cy.id.clone(), config: None }];
    });
    let stopped = seed.post(&OWNER, ChannelRef::Id { id: general.clone() }, "@Dee never mind (stopped before it ran)", |p| {
        p.mentions = vec![Mention { buddy_id: dee.id.clone(), config: None }];
    });
    let stopped_run = seed
        .s
        .list_runs(RunQuery::Buddy { buddy_id: dee.id.clone() }, 50)
        .unwrap()
        .into_iter()
        .find(|r| r.input == RunInput::Deliver { post_id: stopped.id.clone() })
        .unwrap();
    seed.s.cancel_run(&OWNER, &stopped_run.id).unwrap();
    seed.note("request_awaiting_queued", "request awaiting with its run still queued", json!([queued.id]));
    seed.note("run_waiting_task_paused", "queued run whose task is paused (waiting: task_paused)", json!([waiting.id]));
    seed.note("run_cancelled_queued", "run cancelled before it was claimed (user_stop)", json!([stopped_run.id]));

    let statuses: BTreeMap<String, usize> = [&ada.id, &bo.id, &cy.id, &dee.id].iter().fold(BTreeMap::new(), |mut acc, id| {
        for r in seed.s.list_runs(RunQuery::Buddy { buddy_id: (*id).clone() }, 500).unwrap() {
            *acc.entry(r.status.as_str().to_string()).or_default() += 1;
        }
        acc
    });
    seed.note("run_statuses", "runs in every status (counts in ids)", json!(statuses));

    // ---- the manifest --------------------------------------------------------------------------
    let workspace = |seed: &Seed, w: &Workspace, dms: &[String]| -> Value {
        let inbox = seed.s.inbox(&OWNER, &w.id).unwrap();
        // The owner's inbox lists public channels and the owner's own DMs; Buddy-to-Buddy DMs and
        // notes to self come from `dms`, which this seeder tracked as it wrote them.
        let public: Vec<String> =
            inbox.channels.iter().filter(|u| matches!(u.channel.kind, ChannelKind::Public { .. })).map(|u| u.channel.id.clone()).collect();
        let archived_rows = seed.s.archived_channels(&OWNER, &w.id).unwrap();
        let archived: Vec<String> = archived_rows.iter().map(|c| c.id.clone()).collect();
        // Public channel name -> id (#general first in `channels`), so a test can open one by name.
        let names: BTreeMap<String, String> = inbox
            .channels
            .iter()
            .map(|u| &u.channel)
            .chain(&archived_rows)
            .filter_map(|c| match &c.kind {
                ChannelKind::Public { name, .. } => Some((name.clone(), c.id.clone())),
                ChannelKind::Direct { .. } | ChannelKind::Task { .. } => None,
            })
            .collect();
        let mut public = public;
        public.sort_by_key(|id| names.get("general") != Some(id));
        let mut roots = vec![];
        for channel in public.iter().chain(&archived) {
            for p in seed.s.list_posts(&OWNER, PostQuery::Channel { channel_id: channel.clone() }, None, 200).unwrap().posts {
                if p.root_id.is_none()
                    && !seed.s.list_posts(&OWNER, PostQuery::Thread { root_id: p.id.clone() }, None, 1).unwrap().posts.is_empty()
                {
                    roots.push(p.id);
                }
            }
        }
        let tasks: Vec<String> =
            seed.s.list_tasks(TaskQuery::Workspace { workspace_id: w.id.clone() }).unwrap().into_iter().map(|t| t.id).collect();
        let mut all_channels = public.clone();
        all_channels.extend(archived.iter().cloned());
        json!({
            "id": w.id, "name": w.name, "rootPath": w.root_path,
            "channels": all_channels, "channelNames": names, "archivedChannels": archived, "threadRoots": roots, "dms": dms, "tasks": tasks,
        })
    };
    let _ = lonely;
    let buddies: Vec<String> = [&ada, &bo, &cy, &dee, &eve, &solo].iter().map(|b| b.id.clone()).collect();
    seed.note("workspace_sparse", "second workspace: one default-profile Buddy, #general empty, one task", json!([side.id]));
    let workspaces = vec![workspace(&*seed, &ws, &dm_ids), workspace(&*seed, &side, &[])];
    json!({ "workspaces": workspaces, "buddies": buddies, "variants": seed.variants })
}

fn long_markdown() -> String {
    let mut s = String::from(
        "# Release checklist\n\nA long post to exercise the collapsed preview.\n\n## Table\n\n| Step | Owner | State |\n|---|---|---|\n",
    );
    for i in 1..=12 {
        s.push_str(&format!("| Step {i} | Ada | {} |\n", if i % 3 == 0 { "done" } else { "open" }));
    }
    s.push_str("\n## Code\n\n```rust\n#[serde(default, skip_serializing_if = \"Option::is_none\")]\npub purpose: Option<String>,\n```\n\n");
    s.push_str("## Lists\n\n- [x] serde attrs\n- [ ] e2e crawl\n  - nested item with `inline code`\n1. first\n2. second\n\n");
    s.push_str("> A quote with a [link](https://example.invalid/docs) and **bold** and _italics_.\n\n");
    for i in 1..=20 {
        s.push_str(&format!("Paragraph {i}: lorem ipsum dolor sit amet, consectetur adipiscing elit.\n\n"));
    }
    s
}
