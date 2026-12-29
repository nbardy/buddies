import BuddiesWire
import Foundation
import Testing

@Suite("Wire Decoding & Forward Compatibility")
struct WireDecodingTests {
    private var decoder: JSONDecoder { BuddiesDateCoding.makeDecoder() }
    private var encoder: JSONEncoder { BuddiesDateCoding.makeEncoder() }

    private func decode<T: Decodable>(_ type: T.Type, json: String) throws -> T {
        try decoder.decode(type, from: Data(json.utf8))
    }

    private func roundTrip<T: Codable & Equatable>(_ value: T) throws -> T {
        let data = try encoder.encode(value)
        return try decoder.decode(T.self, from: data)
    }

    // MARK: - WorkspaceRoster & Buddy

    @Test("WorkspaceRoster decodes server JSON and round-trips")
    func workspaceRosterRoundTrip() throws {
        let json = """
        {
          "id": "ws_1",
          "name": "buddies",
          "rootPath": "/Users/dev/git/buddies",
          "folders": ["/Users/dev/git/buddies", "/Users/dev/git/shared"],
          "repositoryIdentity": "github.com/owner/buddies",
          "createdAt": "2026-12-01T10:20:30.456Z",
          "buddies": [
            {
              "id": "buddy_1",
              "workspaceId": "ws_1",
              "slug": "architect",
              "name": "Architect",
              "role": "Lead Engineer",
              "status": "active",
              "managerId": "buddy_mgr",
              "provider": "claude",
              "model": "claude-opus-4",
              "reasoningEffort": "high",
              "soulPath": "/Users/dev/.buddies/architect/soul.md",
              "maxActiveRuns": 3,
              "createdAt": "2026-12-01T10:21:00Z",
              "modelExact": true
            }
          ],
          "taskCounts": [
            { "buddyId": "buddy_1", "open": 4, "blocked": 1 }
          ]
        }
        """

        let roster = try decode(WorkspaceRoster.self, json: json)
        #expect(roster.id == "ws_1")
        #expect(roster.name == "buddies")
        #expect(roster.folders?.count == 2)
        #expect(roster.repositoryIdentity == "github.com/owner/buddies")
        #expect(roster.createdDate != nil)
        #expect(roster.buddies.count == 1)
        #expect(roster.buddies[0].status == .active)
        #expect(roster.buddies[0].isArchived == false)
        #expect(roster.buddies[0].modelExact == true)
        #expect(roster.taskCounts == [TaskCount(buddyId: "buddy_1", open: 4, blocked: 1)])
        #expect(try roundTrip(roster) == roster)
    }

    @Test("Buddy archived and unknown statuses decode cleanly")
    func buddyStatuses() throws {
        let base = #"""
        {
          "id": "b1",
          "workspaceId": "ws1",
          "slug": "helper",
          "name": "Helper",
          "role": "Ops",
          "maxActiveRuns": 2,
          "createdAt": "2026-12-02T00:00:00Z",
        """#

        let archived = try decode(Buddy.self, json: base + #""status": "archived"}"#)
        #expect(archived.status == .archived)
        #expect(archived.isArchived == true)
        #expect(try roundTrip(archived) == archived)

        let unknown = try decode(Buddy.self, json: base + #""status": "suspended"}"#)
        #expect(unknown.status == .unknown("suspended"))
        #expect(unknown.isArchived == false)
        #expect(try roundTrip(unknown) == unknown)
    }

    // MARK: - Channels

    @Test("Channel public, direct, and task kinds decode and round-trip")
    func channelKindsRoundTrip() throws {
        let publicJSON = """
        {
          "id": "ch_pub",
          "workspaceId": "ws_1",
          "kind": { "type": "public", "name": "general", "purpose": "Team updates" },
          "createdBy": { "kind": "owner" },
          "createdAt": "2026-12-01T12:00:00Z"
        }
        """
        let directJSON = """
        {
          "id": "ch_dm",
          "workspaceId": "ws_1",
          "kind": { "type": "direct", "members": [{ "kind": "owner" }, { "kind": "buddy", "id": "b_1" }] },
          "createdBy": { "kind": "system" },
          "createdAt": "2026-12-01T12:05:00Z",
          "archivedAt": "2026-12-10T09:00:00Z"
        }
        """
        let taskJSON = """
        {
          "id": "ch_task",
          "workspaceId": "ws_1",
          "kind": { "type": "task", "taskId": "task_42" },
          "createdBy": { "kind": "buddy", "id": "b_1" },
          "createdAt": "2026-12-01T12:10:00Z"
        }
        """

        let pub = try decode(Channel.self, json: publicJSON)
        #expect(pub.kind == .public(name: "general", purpose: "Team updates"))
        #expect(pub.createdBy.isOwner == true)
        #expect(pub.archivedAt == nil)
        #expect(try roundTrip(pub) == pub)

        let dm = try decode(Channel.self, json: directJSON)
        #expect(dm.kind == .direct(members: [.owner, .buddy(id: "b_1")]))
        #expect(dm.createdBy == .system)
        #expect(dm.archivedDate != nil)
        #expect(try roundTrip(dm) == dm)

        let task = try decode(Channel.self, json: taskJSON)
        #expect(task.kind == .task(taskId: "task_42"))
        #expect(task.createdBy.buddyId == "b_1")
        #expect(try roundTrip(task) == task)
    }

    // MARK: - Posts, Mentions & Request States

    @Test("Post with reactions, workerStatuses, and request states round-trips")
    func postAndMentionRoundTrip() throws {
        let json = """
        {
          "id": "post_1",
          "channelId": "ch_pub",
          "author": { "kind": "buddy", "id": "b_1" },
          "rootId": "post_0",
          "replyToId": "post_0",
          "taskId": "task_7",
          "purpose": "Review patch",
          "body": "Looks good!",
          "evidence": ["commit:abc123"],
          "request": { "state": "answered", "answerId": "post_2" },
          "conversationId": "conv_9",
          "createdAt": "2026-12-05T08:00:00.123Z",
          "ord": "000010",
          "broadcast": true,
          "editRevision": 2,
          "editedAt": "2026-12-05T08:05:00Z",
          "workerParentRunId": "run_0",
          "workerStatuses": ["queued", "running", "complete", "future_status"],
          "reactions": [
            { "emoji": "👍", "actorKey": "owner" },
            { "emoji": "🚀", "actorKey": "b_2" }
          ]
        }
        """

        let post = try decode(Post.self, json: json)
        #expect(post.id == "post_1")
        #expect(post.request == .answered(answerId: "post_2"))
        #expect(post.reactions?.count == 2)
        #expect(post.reactions?[0] == PostReaction(emoji: "👍", actorKey: "owner"))
        #expect(post.workerStatuses == [.queued, .running, .complete, .unknown("future_status")])
        #expect(post.editRevision == 2)
        #expect(post.editedDate != nil)
        #expect(post.broadcast == true)
        #expect(try roundTrip(post) == post)

        let mentionJSON = """
        {
          "buddyId": "b_2",
          "config": { "provider": "codex", "model": "gpt-6.3", "reasoningEffort": "medium" }
        }
        """
        let mention = try decode(Mention.self, json: mentionJSON)
        #expect(mention.buddyId == "b_2")
        #expect(mention.config?.provider == "codex")
        #expect(try roundTrip(mention) == mention)
    }

    @Test("All RequestState variants decode and round-trip")
    func requestStateVariants() throws {
        let cases: [(String, RequestState)] = [
            (#"{"state":"none"}"#, .none),
            (#"{"state":"awaiting"}"#, .awaiting),
            (#"{"state":"answered","answerId":"p_99"}"#, .answered(answerId: "p_99")),
            (#"{"state":"cancelled"}"#, .cancelled),
            (#"{"state":"failed"}"#, .failed),
            (#"{"state":"escalated"}"#, .unknown("escalated")),
        ]
        for (json, expected) in cases {
            let decoded = try decode(RequestState.self, json: json)
            #expect(decoded == expected)
            #expect(try roundTrip(decoded) == expected)
        }
    }

    // MARK: - ChannelPage, ThreadPage, OwnerUnread, FollowedThreads

    @Test("ChannelPage and ThreadPage decode and round-trip")
    func channelAndThreadPages() throws {
        let channelPageJSON = """
        {
          "posts": [
            {
              "id": "p1",
              "channelId": "c1",
              "author": { "kind": "owner" },
              "body": "Hello",
              "evidence": [],
              "request": { "state": "none" },
              "createdAt": "2026-12-01T01:00:00Z",
              "ord": "001",
              "broadcast": false
            }
          ],
          "next": { "ord": "001" },
          "threads": [
            {
              "rootId": "p1",
              "replies": 3,
              "lastReplyAt": "2026-12-01T01:10:00Z",
              "lastReplyOrd": "004",
              "lastReplyAuthor": { "kind": "buddy", "id": "b1" }
            }
          ]
        }
        """

        let page = try decode(ChannelPage.self, json: channelPageJSON)
        #expect(page.posts.count == 1)
        #expect(page.next == Cursor(ord: "001"))
        #expect(page.threads.count == 1)
        #expect(page.threads[0].replies == 3)
        #expect(page.threads[0].lastReplyDate != nil)
        #expect(try roundTrip(page) == page)

        let threadPageJSON = """
        {
          "root": {
            "id": "p1",
            "channelId": "c1",
            "author": { "kind": "owner" },
            "body": "Root",
            "evidence": [],
            "request": { "state": "awaiting" },
            "createdAt": "2026-12-01T01:00:00Z",
            "ord": "001",
            "broadcast": false
          },
          "posts": [],
          "next": null
        }
        """
        let threadPage = try decode(ThreadPage.self, json: threadPageJSON)
        #expect(threadPage.root.id == "p1")
        #expect(threadPage.root.request == .awaiting)
        #expect(threadPage.posts.isEmpty)
        #expect(threadPage.next == nil)
        #expect(try roundTrip(threadPage) == threadPage)
    }

    @Test("OwnerUnread and FollowedThreads decode and round-trip")
    func unreadAndFollowedThreads() throws {
        let unreadJSON = """
        { "workspaceId": "ws_1", "requests": 2, "unreadChannels": 5, "unreadThreads": 3 }
        """
        let unread = try decode(OwnerUnread.self, json: unreadJSON)
        #expect(unread == OwnerUnread(workspaceId: "ws_1", requests: 2, unreadChannels: 5, unreadThreads: 3))
        #expect(try roundTrip(unread) == unread)

        let followedJSON = """
        {
          "threads": [
            {
              "channel": {
                "id": "c1",
                "workspaceId": "ws_1",
                "kind": { "type": "public", "name": "dev", "purpose": "Dev chat" },
                "createdBy": { "kind": "owner" },
                "createdAt": "2026-12-01T00:00:00Z"
              },
              "root": {
                "id": "p1",
                "channelId": "c1",
                "author": { "kind": "buddy", "id": "b1" },
                "body": "Started task",
                "evidence": [],
                "request": { "state": "none" },
                "createdAt": "2026-12-01T00:01:00Z",
                "ord": "001",
                "broadcast": false
              },
              "replies": 2,
              "participants": [{ "kind": "owner" }, { "kind": "buddy", "id": "b1" }],
              "tail": { "kind": "unread", "hidden": 1, "posts": [] }
            }
          ],
          "more": true
        }
        """
        let followed = try decode(FollowedThreads.self, json: followedJSON)
        #expect(followed.more == true)
        #expect(followed.threads.count == 1)
        #expect(followed.threads[0].tail == .unread(hidden: 1, posts: []))
        #expect(try roundTrip(followed) == followed)

        let caughtUp = try decode(ThreadTail.self, json: #"{"kind":"caught_up","hidden":0,"posts":[]}"#)
        #expect(caughtUp == .caughtUp(hidden: 0, posts: []))
        let unknownTail = try decode(ThreadTail.self, json: #"{"kind":"archived_tail"}"#)
        #expect(unknownTail == .unknown("archived_tail"))
    }

    // MARK: - ProviderCatalog & ConversationConfig

    @Test("ProviderCatalog decodes defaults for omitted flags and round-trips")
    func providerCatalogRoundTrip() throws {
        let json = """
        {
          "revision": "rev-2026-12",
          "providers": [
            {
              "id": "claude",
              "displayName": "Claude",
              "shortName": "Claude",
              "defaultModelId": "claude-sonnet-5",
              "models": [
                {
                  "id": "claude-sonnet-4",
                  "displayName": "Sonnet 4",
                  "supersededBy": "claude-sonnet-5"
                },
                {
                  "id": "claude-sonnet-5",
                  "displayName": "Sonnet 5",
                  "reasoning": {
                    "levels": ["low", "medium", "high"],
                    "defaultEffort": "medium"
                  }
                }
              ]
            }
          ]
        }
        """

        let catalog = try decode(ProviderCatalog.self, json: json)
        #expect(catalog.revision == "rev-2026-12")
        #expect(catalog.providers.count == 1)
        let provider = catalog.providers[0]
        #expect(provider.supportsDynamicModels == false)
        #expect(provider.supportsRequiredMcp == false)
        #expect(provider.models[0].supersededBy == "claude-sonnet-5")
        #expect(provider.models[1].reasoning?.levels == ["low", "medium", "high"])
        #expect(try roundTrip(catalog) == catalog)
    }

    @Test("ModelSelection, ReasoningSelection, and ConversationConfig round-trip")
    func configSelectionsRoundTrip() throws {
        let defaultModel = try decode(ModelSelection.self, json: #"{"mode":"default"}"#)
        #expect(defaultModel == .default)
        #expect(try roundTrip(defaultModel) == .default)

        let explicitModel = try decode(
            ModelSelection.self,
            json: #"{"mode":"explicit","modelId":"gpt-6.3","exact":true}"#
        )
        #expect(explicitModel == .explicit(modelId: "gpt-6.3", exact: true))
        #expect(try roundTrip(explicitModel) == explicitModel)

        let explicitNoExact = try decode(
            ModelSelection.self,
            json: #"{"mode":"explicit","modelId":"gpt-6.3"}"#
        )
        #expect(explicitNoExact == .explicit(modelId: "gpt-6.3", exact: nil))

        #expect(throws: DecodingError.self) {
            _ = try decode(ModelSelection.self, json: #"{"mode":"bogus"}"#)
        }

        let rDefault = try decode(ReasoningSelection.self, json: #"{"mode":"default"}"#)
        let rDisabled = try decode(ReasoningSelection.self, json: #"{"mode":"disabled"}"#)
        let rExplicit = try decode(ReasoningSelection.self, json: #"{"mode":"explicit","effort":"xhigh"}"#)
        #expect(rDefault == .default)
        #expect(rDisabled == .disabled)
        #expect(rExplicit == .explicit(effort: "xhigh"))
        #expect(try roundTrip(rExplicit) == rExplicit)

        #expect(throws: DecodingError.self) {
            _ = try decode(ReasoningSelection.self, json: #"{"mode":"unknown_mode"}"#)
        }

        let config = ConversationConfig(
            provider: "codex",
            model: .explicit(modelId: "gpt-6.3", exact: false),
            reasoning: .explicit(effort: "high")
        )
        #expect(try roundTrip(config) == config)
    }

    // MARK: - FlexibleTimestamp

    @Test("FlexibleTimestamp decodes fractional ISO-8601, plain ISO-8601, and epoch ms")
    func flexibleTimestampDecoding() throws {
        let fractional = try decode(FlexibleTimestamp.self, json: #""2026-12-28T11:05:16.789Z""#)
        let plain = try decode(FlexibleTimestamp.self, json: #""2026-12-28T11:05:16Z""#)
        let epochMs = try decode(FlexibleTimestamp.self, json: "1798455916789")

        #expect(abs(fractional.date.timeIntervalSince(epochMs.date)) < 0.001)
        #expect(plain < fractional)

        let reencoded = String(data: try encoder.encode(fractional), encoding: .utf8)
        #expect(reencoded == #""2026-12-28T11:05:16.789Z""#)

        #expect(throws: DecodingError.self) {
            _ = try decode(FlexibleTimestamp.self, json: #""not-a-timestamp""#)
        }
    }

    // MARK: - Forward Compatibility (.unknown variants)

    @Test("Unknown Actor, ChannelKind, ContentPart, ExpeditionStatus, RowKind, and RowPatch never drop a page")
    func forwardCompatUnknownVariants() throws {
        let actor = try decode(Actor.self, json: #"{"kind":"bot_farm","extra":123}"#)
        #expect(actor == .unknown("bot_farm"))
        #expect(actor.actorKey == "bot_farm")
        #expect(actor.isOwner == false)
        #expect(actor.buddyId == nil)
        #expect(try roundTrip(actor) == actor)

        let channelJSON = """
        [
          {
            "id": "ch_1",
            "workspaceId": "ws_1",
            "kind": { "type": "voice_room", "bitrate": 64000 },
            "createdBy": { "kind": "future_actor" },
            "createdAt": "2026-12-01T00:00:00Z"
          }
        ]
        """
        let channels = try decode([Channel].self, json: channelJSON)
        #expect(channels.count == 1)
        #expect(channels[0].kind == .unknown("voice_room"))
        #expect(channels[0].createdBy == .unknown("future_actor"))

        let partsJSON = """
        [
          { "t": "text", "text": "Hello " },
          { "t": "hologram_widget", "payload": { "x": 1 } },
          { "t": "text", "text": "world" }
        ]
        """
        let parts = try decode([ContentPart].self, json: partsJSON)
        #expect(parts.count == 3)
        #expect(parts[1] == .unknown(kind: "hologram_widget"))
        #expect(MessageBody.parts(parts).plainText == "Hello world")

        let expeditionsJSON = """
        [
          {
            "id": "exp_1",
            "workspaceId": "ws_1",
            "at": 1798455916000,
            "managerId": "b_1",
            "status": "migrating_cluster",
            "goal": "Ship v2",
            "budget": { "usd": 10.0, "hours": 2.0 },
            "spend": 1.5,
            "reserved": 2.0,
            "steps": [],
            "questions": []
          }
        ]
        """
        let expeditions = try decode([ExpeditionRow].self, json: expeditionsJSON)
        #expect(expeditions.count == 1)
        #expect(expeditions[0].status == .unknown("migrating_cluster"))
        #expect(expeditions[0].displayState == .unknown)
        #expect(try roundTrip(expeditions[0]) == expeditions[0])

        let rowKind = try decode(RowKind.self, json: #"{"t":"sandbox_agent","foo":"bar"}"#)
        #expect(rowKind == .unknown(t: "sandbox_agent"))
        #expect(try roundTrip(rowKind) == rowKind)

        let rowPatch = try decode(RowPatch.self, json: #"{"t":"future_patch","value":42}"#)
        #expect(rowPatch == .unknown(t: "future_patch"))
        #expect(try roundTrip(rowPatch) == rowPatch)
    }

    @Test("ChannelResponse decodes silence waitingOn/conversationId, waiting/reach, and unknown variants without failing the list")
    func channelResponseSilenceAndUnknowns() throws {
        let json = """
        [
          {
            "channelId": "ch_1",
            "threadRootId": "r_1",
            "buddyId": "b_1",
            "startedAt": "2026-12-29T10:00:00Z",
            "state": "replying",
            "silence": {
              "minutes": 20,
              "waitingOn": "find ~/Downloads",
              "conversationId": "conv_9"
            }
          },
          {
            "channelId": "ch_1",
            "threadRootId": "r_1",
            "buddyId": "b_1",
            "startedAt": "2026-12-29T10:01:00Z",
            "state": "queued",
            "waiting": { "kind": "conversation_busy" },
            "reach": { "kind": "buddy_tool_only", "harness": "codex" }
          },
          {
            "channelId": "ch_1",
            "threadRootId": "r_2",
            "buddyId": "b_2",
            "startedAt": "2026-12-29T10:02:00Z",
            "state": "queued",
            "waiting": { "kind": "pool_full", "active": 5, "max": 5 }
          },
          {
            "channelId": "ch_1",
            "threadRootId": "r_3",
            "buddyId": "b_3",
            "startedAt": "2026-12-29T10:03:00Z",
            "state": "future_state",
            "waiting": { "kind": "future_wait", "extra": true },
            "reach": { "kind": "future_reach" }
          }
        ]
        """
        let rows = try decode([ChannelResponse].self, json: json)
        #expect(rows.count == 4)
        #expect(rows[0].silence == ChannelResponse.Silence(
            minutes: 20,
            waitingOn: "find ~/Downloads",
            conversationId: "conv_9"
        ))
        #expect(rows[1].waiting == .conversationBusy)
        #expect(rows[1].reach == .buddyToolOnly(harness: "codex"))
        #expect(rows[2].waiting == .poolFull(active: 5, max: 5))
        #expect(rows[3].state == .unknown("future_state"))
        #expect(rows[3].waiting == .unknown("future_wait"))
        #expect(rows[3].reach == .unknown("future_reach"))
        #expect(try roundTrip(rows) == rows)
    }
}
