import BuddiesCore
import BuddiesWire
import Foundation
import os
import Testing

@Suite("State Stores")
struct StoresStateTests {
    private static func makePost(
        id: String,
        channelId: String = "ch_1",
        ord: String,
        body: String,
        rootId: String? = nil
    ) -> Post {
        Post(
            id: id,
            channelId: channelId,
            author: .owner,
            rootId: rootId,
            body: body,
            createdAt: "2026-12-28T10:00:00Z",
            ord: ord
        )
    }

    // MARK: - ConversationsStore

    @Test("A DM model change opens a new chat with the pick and never resends the owner's message")
    @MainActor
    func directModelChange() async throws {
        let host = "dm-\(UUID().uuidString.lowercased()).buddies.local"
        let baseURL = try #require(URL(string: "https://\(host)"))
        let requests = OSAllocatedUnfairLock<[Data]>(initialState: [])
        let session = CoreMockURLProtocol.makeSession(host: host) { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            let json: String
            switch request.url!.path {
            case "/api/conversations/dm":
                json = """
                {
                  "id":"dm","sessionId":"started",
                  "row":{"id":"dm","kind":{"t":"buddy","visibility":"foreground","buddyId":"b","workspaceId":"w"},
                         "provider":"codex","cwd":"/repo","label":"DM","createdAt":1,"activityAt":2,"messageCount":1,"run":"idle","done":false},
                  "config":{"config":{"provider":"codex","model":{"mode":"explicit","modelId":"original"},"reasoning":{"mode":"default"}},
                            "revision":1,"resolution":{"status":"resolved","catalogRevision":"v",
                            "value":{"provider":"codex","modelId":"original"}}},
                  "queue":[],"subAgents":[],"latestTurn":{}
                }
                """
            case "/api/conversations/dm/messages":
                json = #"{"epoch":1,"total":0,"afterSeq":-1,"messages":[]}"#
            case "/api/buddies/b/direct/chain":
                json = #"{"buddyId":"b","generations":["dm"]}"#
            case "/api/buddies/b/direct/new-chat":
                let body = CoreMockURLProtocol.readBodyData(from: request)
                requests.withLock { $0.append(body) }
                json = #"{"conversationId":"next"}"#
            default: throw URLError(.badURL)
            }
            return (response, Data(json.utf8))
        }
        defer {
            session.finishTasksAndInvalidate()
            CoreMockURLProtocol.unregister(host: host)
        }
        let providers = [CatalogProvider(
            id: "codex", displayName: "Codex", shortName: "Codex",
            models: [
                CatalogModel(id: "original", displayName: "Original"),
                CatalogModel(id: "old", displayName: "Old", supersededBy: "original"),
                CatalogModel(id: "another", displayName: "Another"),
            ],
            defaultModelId: "original"
        )]
        let store = ConversationsStore()
        store.attach(httpClient: BuddiesHTTPClient(baseURL: baseURL, session: session), wsClient: nil)
        await store.openConversation(id: "dm")
        let current = try #require(store.details["dm"]?.config.config)
        let unchanged = try await store.applyConfig(current, to: "dm", providers: providers)
        #expect(unchanged == "dm")
        var effort = current
        effort.reasoning = .disabled
        // An effort change stays on the socket. This fixture deliberately has none.
        await #expect(throws: ConversationCommandError.notConnected) {
            _ = try await store.applyConfig(effort, to: "dm", providers: providers)
        }
        // The same replier stays in place (on the socket, absent here): pinning the model that
        // answers, or naming an older one that rolls up to it.
        for sameReplier in [ModelSelection.explicit(modelId: "original", exact: true), .explicit(modelId: "old")] {
            var config = current
            config.model = sameReplier
            await #expect(throws: ConversationCommandError.notConnected) {
                _ = try await store.applyConfig(config, to: "dm", providers: providers)
            }
        }
        let picks = [
            ConversationConfig(provider: "codex", model: .explicit(modelId: "old", exact: true)),
            ConversationConfig(provider: "codex", model: .explicit(modelId: "another")),
            ConversationConfig(provider: "claude", model: .explicit(modelId: "opus"), reasoning: .explicit(effort: "high")),
        ]
        for pick in picks {
            let next = try await store.applyConfig(pick, to: "dm", providers: providers)
            #expect(next == "next")
        }
        let bodies = requests.withLock { $0 }
        #expect(bodies.count == picks.count)
        for (data, pick) in zip(bodies, picks) {
            let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let config = try #require(body["config"])
            #expect(try JSONDecoder().decode(ConversationConfig.self, from: JSONSerialization.data(withJSONObject: config)) == pick)
            #expect(body["message"] == nil)
            #expect(body["key"] as? String != nil)
        }
        #expect(store.details["dm"]?.sessionId == "started")
    }

    @Test("DM history errors stay local, retry keeps the latest attempt and deletion wins over a late read")
    @MainActor
    func conversationHistoryRecovery() async throws {
        let store = ConversationsStore()
        await store.openConversation(id: "other")
        #expect(store.historyErrors["other"] == ConversationCommandError.notConnected.localizedDescription)

        let host = "history-\(UUID().uuidString.lowercased()).buddies.local"
        let url = try #require(URL(string: "https://\(host)"))
        let attempt = TurnAttemptSnapshot(
            attemptId: "failed", conversationId: "dm", originServerBootId: "boot", state: .failed,
            terminalCause: .providerError, createdAt: "2026-12-29T00:00:00Z", updatedAt: "2026-12-29T00:00:01Z"
        )
        let requests = OSAllocatedUnfairLock(initialState: 0)
        let session = CoreMockURLProtocol.makeSession(host: host) { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if request.url!.path.hasSuffix("/messages") {
                let call = requests.withLock { n in n += 1; return n }
                if call == 1 || call == 3 { throw URLError(.timedOut) }
                // Deliver the frame before the page returns, independent of task scheduling.
                let delivered = DispatchSemaphore(value: 0)
                Task { @MainActor in
                    if call == 2 {
                        await store.handleServerFrame(.chunk(conversationId: "dm", text: "Fresh reply"))
                    }
                    await store.handleServerFrame(call == 2
                        ? .patch(id: "dm", patch: .attempt(latestAttempt: attempt))
                        : .removed(ids: ["dm"]))
                    delivered.signal()
                }
                guard delivered.wait(timeout: .now() + 5) == .success else { throw URLError(.timedOut) }
                let json = """
                {"epoch":1,"total":1,"afterSeq":-1,"messages":[
                    {"role":"user","body":{"t":"text","text":"Hi"},"timestamp":1000}]}
                """
                return (response, Data(json.utf8))
            }
            let json = """
            {"id":"dm","sessionId":"s","queue":[],"subAgents":[],"latestTurn":{},
             "config":{"config":{"provider":"gemini","model":{"mode":"default"},"reasoning":{"mode":"default"}},
             "revision":1,"resolution":{"status":"resolved","catalogRevision":"v",
             "value":{"provider":"gemini","modelId":"gemini"}}}}
            """
            return (response, Data(json.utf8))
        }
        defer {
            session.finishTasksAndInvalidate()
            CoreMockURLProtocol.unregister(host: host)
        }

        store.attach(httpClient: BuddiesHTTPClient(baseURL: url, session: session), wsClient: nil)
        await store.openConversation(id: "dm")
        #expect(store.historyErrors["dm"] != nil)
        #expect(store.lastError == nil)
        await store.openConversation(id: "dm")
        #expect(store.historyErrors["dm"] == nil)
        #expect(store.historyErrors["other"] != nil)
        #expect(store.details["dm"]?.latestAttempt == attempt)
        #expect(store.streamingText["dm"] == "Fresh reply")
        await store.refreshMessages(conversationId: "dm")
        #expect(store.historyErrors["dm"] != nil)
        #expect(store.messagesByConversation["dm"]?.last?.body.plainText == "Hi")
        await store.openConversation(id: "dm")
        #expect(store.historyErrors["dm"] == nil)
        #expect(store.details["dm"] == nil)
        #expect(store.messagesByConversation["dm"] == nil)
        store.clearAll()
        #expect(store.historyErrors.isEmpty)
    }

    @Test("ConversationsStore hello orders newest-first by activityAt and id")
    @MainActor
    func conversationsHelloOrdering() async {
        let store = ConversationsStore()
        let encoded = EncodedRows(
            cwds: ["/repo"],
            buddies: [],
            rows: [
                WireRow(id: "c_old", kind: .chat, provider: "claude", cwd: 0, label: "Old", createdAt: 100, activityAt: 100, messageCount: 1),
                WireRow(id: "c_tie_a", kind: .chat, provider: "claude", cwd: 0, label: "Tie A", createdAt: 200, activityAt: 500, messageCount: 2),
                WireRow(id: "c_tie_b", kind: .chat, provider: "claude", cwd: 0, label: "Tie B", createdAt: 200, activityAt: 500, messageCount: 2),
                WireRow(id: "c_newest", kind: .chat, provider: "codex", cwd: 0, label: "Newest", createdAt: 300, activityAt: 900, messageCount: 3),
            ]
        )
        let hello = HelloPayload(
            defaultCwd: "/repo",
            loading: true,
            totalRows: 10,
            hasMore: true,
            nextCursor: RowCursor(activityAt: 100, id: "c_old"),
            encoded: encoded
        )

        await store.handleServerFrame(.hello(hello))

        #expect(store.rows.map(\.id) == ["c_newest", "c_tie_b", "c_tie_a", "c_old"])
        #expect(store.totalRows == 10)
        #expect(store.hasMore == true)
        #expect(store.isHydratingServer == true)
    }

    @Test("ConversationsStore chunk isolates streamingText until messageComplete commits it")
    @MainActor
    func conversationsStreamingIsolationAndCommit() async throws {
        let host = "store-conv-\(UUID().uuidString.lowercased()).buddies.local"
        let baseURL = try #require(URL(string: "https://\(host)"))
        let detailJSON = """
        {
          "id": "conv_1",
          "sessionId": "sess_1",
          "row": {
            "id": "conv_1",
            "kind": { "t": "chat" },
            "provider": "claude",
            "cwd": "/repo",
            "label": "Stream test",
            "createdAt": 100,
            "activityAt": 100,
            "messageCount": 2,
            "run": "streaming",
            "done": false
          },
          "config": {
            "config": { "provider": "claude", "model": { "mode": "default" }, "reasoning": { "mode": "default" } },
            "revision": 1,
            "resolution": {
              "status": "resolved",
              "catalogRevision": "rev1",
              "value": { "provider": "claude", "modelId": "claude-sonnet-5" }
            }
          },
          "queue": [],
          "subAgents": [],
          "latestTurn": {}
        }
        """
        let messagesJSON = """
        {
          "epoch": 1,
          "total": 2,
          "afterSeq": -1,
          "messages": [
            { "role": "user", "body": { "t": "text", "text": "Hi" }, "timestamp": 1000 },
            { "role": "assistant", "body": { "t": "text", "text": "Hello " }, "timestamp": 2000 }
          ]
        }
        """

        let session = CoreMockURLProtocol.makeSession(host: host) { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            if request.url!.path.hasSuffix("/messages") {
                return (response, Data(messagesJSON.utf8))
            }
            return (response, Data(detailJSON.utf8))
        }
        defer {
            session.finishTasksAndInvalidate()
            CoreMockURLProtocol.unregister(host: host)
        }

        let client = BuddiesHTTPClient(baseURL: baseURL, session: session)
        let store = ConversationsStore()
        store.attach(httpClient: client, wsClient: nil)

        await store.openConversation(id: "conv_1")
        #expect(store.details["conv_1"]?.sessionId == "sess_1")
        #expect(store.messagesByConversation["conv_1"]?.count == 2)

        // Streaming chunks must NEVER mutate messagesByConversation mid-stream
        await store.handleServerFrame(.chunk(conversationId: "conv_1", text: "world"))
        await store.handleServerFrame(.chunk(conversationId: "conv_1", text: "!"))
        #expect(store.streamingText["conv_1"] == "world!")
        #expect(store.messagesByConversation["conv_1"]?.last?.body.plainText == "Hello ")

        // messageComplete commits buffered text and clears streamingText
        await store.handleServerFrame(.messageComplete(conversationId: "conv_1", reason: .success))
        #expect(store.streamingText["conv_1"] == nil)
        #expect(store.messagesByConversation["conv_1"]?.last?.body.plainText == "Hello world!")
        #expect(store.messagesByConversation["conv_1"]?.last?.completionReason == .success)

        // A fresh owner send has no trailing assistant placeholder. Tool boundaries and a
        // live correction must commit the prose on the assistant side of each boundary.
        await store.handleServerFrame(.message(conversationId: "conv_1", role: .user, body: .text("Check this")))
        await store.handleServerFrame(.chunk(conversationId: "conv_1", text: "Looking."))
        let tool = ContentPart.tool(name: "read", input: nil, displayText: nil, status: nil)
        await store.handleServerFrame(.message(conversationId: "conv_1", role: .assistant, body: .parts([tool])))
        await store.handleServerFrame(.chunk(conversationId: "conv_1", text: "Found it."))
        await store.handleServerFrame(.message(conversationId: "conv_1", role: .user, body: .text("Wait")))
        await store.handleServerFrame(.chunk(conversationId: "conv_1", text: "Paused."))
        await store.handleServerFrame(.messageComplete(conversationId: "conv_1", reason: .success))
        let tail = try #require(store.messagesByConversation["conv_1"]).suffix(5)
        #expect(tail.map(\.role) == [.user, .assistant, .assistant, .user, .assistant])
        #expect(tail.map(\.body.plainText) == ["Check this", "Looking.", "Found it.", "Wait", "Paused."])
        #expect(tail.last?.completionReason == .success)

        // Patch updates row & detail; leaving streaming clears buffered stream text
        await store.handleServerFrame(.chunk(conversationId: "conv_1", text: "temp"))
        await store.handleServerFrame(.patch(id: "conv_1", patch: .run(.idle)))
        #expect(store.streamingText["conv_1"] == nil)
        #expect(store.rowById["conv_1"]?.run == .idle)

        await store.handleServerFrame(.patch(id: "conv_1", patch: .label("Renamed")))
        #expect(store.rowById["conv_1"]?.label == "Renamed")

        await store.handleServerFrame(.patch(id: "conv_1", patch: .session(sessionId: "sess_2")))
        #expect(store.details["conv_1"]?.sessionId == "sess_2")

        // removed clears all state for the conversation
        await store.handleServerFrame(.removed(ids: ["conv_1"]))
        #expect(store.rows.isEmpty)
        #expect(store.rowById["conv_1"] == nil)
        #expect(store.details["conv_1"] == nil)
        #expect(store.messagesByConversation["conv_1"] == nil)
        #expect(store.streamingText["conv_1"] == nil)
    }

    // MARK: - ChannelsStore

    @Test("ChannelsStore deduplicates posts oldest-first and reloads on channel_changed")
    @MainActor
    func channelsStoreDedupAndBuddyFrame() async throws {
        let host = "store-ch-\(UUID().uuidString.lowercased()).buddies.local"
        let baseURL = try #require(URL(string: "https://\(host)"))
        let postsFetchCount = OSAllocatedUnfairLock<Int>(initialState: 0)

        let session = CoreMockURLProtocol.makeSession(host: host) { request in
            let encoder = BuddiesDateCoding.makeEncoder()
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            if request.url!.path.hasSuffix("/responding") {
                return (response, Data("[]".utf8))
            }
            let call = postsFetchCount.withLock { count -> Int in
                count += 1
                return count
            }
            let page: ChannelPage
            if call == 1 {
                // Intentionally out of order and containing duplicate id "p2"
                page = ChannelPage(
                    posts: [
                        Self.makePost(id: "p3", ord: "0003", body: "Third"),
                        Self.makePost(id: "p2", ord: "0002", body: "Second stale"),
                        Self.makePost(id: "p1", ord: "0001", body: "First"),
                        Self.makePost(id: "p2", ord: "0002", body: "Second updated"),
                    ],
                    next: nil,
                    threads: []
                )
            } else {
                page = ChannelPage(
                    posts: [
                        Self.makePost(id: "p1", ord: "0001", body: "First"),
                        Self.makePost(id: "p2", ord: "0002", body: "Second updated"),
                        Self.makePost(id: "p3", ord: "0003", body: "Third"),
                        Self.makePost(id: "p4", ord: "0004", body: "Fourth after invalidation"),
                    ],
                    next: nil,
                    threads: []
                )
            }
            return (response, try encoder.encode(page))
        }
        defer {
            session.finishTasksAndInvalidate()
            CoreMockURLProtocol.unregister(host: host)
        }

        let client = BuddiesHTTPClient(baseURL: baseURL, session: session)
        let store = ChannelsStore()
        store.attach(httpClient: client)

        await store.loadChannelPosts(channelId: "ch_1")
        let initial = store.posts(for: "ch_1")
        #expect(initial.map(\.id) == ["p1", "p2", "p3"])
        #expect(initial[1].body == "Second updated")

        // Trigger debounced channel_changed invalidation
        await store.handleBuddyFrame(.channelChanged(channelId: "ch_1", threads: .all))

        // Wait bounded time for the 150ms debounce + mock HTTP round-trip
        var refreshed = false
        for _ in 0..<40 {
            if store.posts(for: "ch_1").count == 4 {
                refreshed = true
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(refreshed == true)
        #expect(store.posts(for: "ch_1").map(\.id) == ["p1", "p2", "p3", "p4"])
        #expect(postsFetchCount.withLock { $0 } >= 2)
    }

    @Test("All projects sorts by unread and latest reply, isolates failures and refreshes only the marked project")
    @MainActor
    func followedThreadsAcrossProjects() async throws {
        let host = "threads-\(UUID().uuidString.lowercased()).buddies.local"
        let baseURL = try #require(URL(string: "https://\(host)"))
        let calls = OSAllocatedUnfairLock<[String]>(initialState: [])
        let session = CoreMockURLProtocol.makeSession(host: host) { request in
            let url = try #require(request.url)
            let path = url.path
            let call = calls.withLock { paths in
                paths.append(path)
                return paths.count { $0 == path }
            }
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if path == "/api/buddies/read" {
                // The store batches even one mark. A single-mark decoder rejected the request
                // before followedThreadsAcrossProjects could check the newer unread reply.
                #expect(request.httpMethod == "POST")
                let body = try JSONDecoder().decode(ReadMarkRequest.self, from: CoreMockURLProtocol.readBodyData(from: request))
                #expect(body == .threads([ThreadReadMark(rootId: "a", postId: "old")]))
                return (response, Data(#"{"ok":true}"#.utf8))
            }
            let ws = url.deletingLastPathComponent().lastPathComponent
            if ws == "broken" || (ws == "b" && call > 1) { throw URLError(.timedOut) }
            let channel = Channel(id: "channel_\(ws)", workspaceId: ws, kind: .public(name: "general", purpose: ""),
                                  createdBy: .owner, createdAt: "2026-12-28T10:00:00Z")
            func row(_ id: String, _ ord: String, unread: Bool) -> FollowedThread {
                let root = Self.makePost(id: id, channelId: channel.id, ord: "0000", body: id)
                let post = Self.makePost(id: "\(id)1", channelId: channel.id, ord: ord, body: "Reply", rootId: id)
                return FollowedThread(channel: channel, root: root, replies: 31, participants: [.owner],
                                      tail: unread ? .unread(hidden: 30, posts: [post]) : .caughtUp(hidden: 30, posts: [post]))
            }
            let rows = ws == "a" ? [row("a", "0003", unread: call == 1)] :
                [row("b", "0004", unread: true), row("c", "0009", unread: false)]
            return (response, try JSONEncoder().encode(FollowedThreads(threads: rows, more: false)))
        }
        defer {
            session.finishTasksAndInvalidate()
            CoreMockURLProtocol.unregister(host: host)
        }

        let store = ChannelsStore()
        store.attach(httpClient: BuddiesHTTPClient(baseURL: baseURL, session: session))
        let ids: [ThreadScope] = [.project("a"), .project("b"), .project("broken")]
        await store.loadFollowedThreads(scopes: ids)
        #expect(store.followedThreads(in: ids).map(\.root.id) == ["b", "a", "c"])
        #expect(store.followedThreads(in: [.project("a")]).map(\.channel.workspaceId) == ["a"])
        #expect(store.followedErrors[.project("broken")] != nil)
        #expect(await store.markThreadRead(rootId: "a", postId: "old"))
        #expect(store.followedThreads(for: "a").first?.isUnread == true)
        await store.handleBuddyFrame(.channelChanged(channelId: "channel_a", threads: .ids([])))
        for _ in 0..<80 {
            if store.followedThreads(for: "a").first?.isUnread == false { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(store.followedThreads(in: ids).map(\.root.id) == ["b", "c", "a"])
        #expect(calls.withLock { $0.filter { $0.contains("/b/") }.count } == 1)
        await store.loadFollowedThreads(.project("b"))
        #expect(store.followedErrors[.project("b")] != nil)
        #expect(store.followedThreads(for: "b").count == 2)
        store.clearAll()
        #expect(store.followedThreads(in: ids).isEmpty)
        #expect(store.followedErrors.isEmpty)
    }

    @Test("Global Threads uses one page, exact unread counts and one responding read; only 404 enables older servers")
    @MainActor
    func globalThreadsContract() async throws {
        let host = "all-threads-\(UUID().uuidString.lowercased()).buddies.local"
        let baseURL = try #require(URL(string: "https://\(host)"))
        let paths = OSAllocatedUnfairLock<[String]>(initialState: [])
        let code = OSAllocatedUnfairLock<Int>(initialState: 200)
        let session = CoreMockURLProtocol.makeSession(host: host) { request in
            let url = try #require(request.url)
            paths.withLock { $0.append(url.path) }
            let response = HTTPURLResponse(url: url, statusCode: code.withLock { $0 }, httpVersion: nil, headerFields: nil)!
            if url.path == "/api/buddies/responding" {
                return (response, Data(#"[{"channelId":"ch_1","threadRootId":"root","buddyId":"b","startedAt":"2026-12-29T00:00:00Z","state":"replying"},{"channelId":"ch_1","threadRootId":"stalled","buddyId":"b2","startedAt":"2026-12-29T00:00:00Z","state":"replying","silence":{"minutes":35,"conversationId":"c"}}]"#.utf8))
            }
            if url.path == "/api/buddies/read" { return (response, Data(#"{"ok":true}"#.utf8)) }
            let channel = Channel(id: "ch_1", workspaceId: "ws", kind: .public(name: "general", purpose: ""),
                                  createdBy: .owner, createdAt: "2026-12-29T00:00:00Z")
            let row = FollowedThread(channel: channel, root: Self.makePost(id: "root", ord: "0000", body: "Topic"),
                                     replies: 42, participants: [.owner], tail: .unread(hidden: 41, posts: [
                                        Self.makePost(id: "last", ord: "0042", body: "Latest", rootId: "root")
                                     ]), unread: 31)
            return (response, try JSONEncoder().encode(FollowedThreads(threads: [row], more: true)))
        }
        defer {
            session.finishTasksAndInvalidate()
            CoreMockURLProtocol.unregister(host: host)
        }

        let store = ChannelsStore()
        store.attach(httpClient: BuddiesHTTPClient(baseURL: baseURL, session: session))
        await store.loadFollowedThreads(.all)
        await store.loadReplyingRoots()
        #expect(paths.withLock { $0 } == ["/api/buddies/threads", "/api/buddies/responding"])
        #expect(store.followedPages[.all]?.threads.first?.unread == 31)
        let detail = store.followedThread(rootId: "root", workspaceId: "ws")
        #expect(detail?.channel.id == "ch_1")
        #expect(detail?.replies == 42)
        #expect(store.followedThread(rootId: "root", workspaceId: "other") == nil)
        #expect(store.replyingRoots == ["root"])
        #expect(store.silentMinutes["stalled"] == 35)
        await store.loadFollowedThreads(.project("ws"))
        #expect(await store.markThreadRead(rootId: "root", postId: "last"))
        #expect(store.followedPages[.all]?.threads.first?.unread == 0)
        #expect(store.followedThreads(for: "ws").first?.isUnread == false)
        code.withLock { $0 = 503 }
        await store.loadFollowedThreads(.all)
        #expect(!store.needsProjectFanout)
        #expect(store.followedErrors[.all] != nil)
        code.withLock { $0 = 404 }
        await store.loadFollowedThreads(.all)
        #expect(store.needsProjectFanout)
        #expect(store.followedErrors[.all] == nil)
    }

    @Test("Archiving from detail covers both inboxes, even when opened before either inbox loads")
    @MainActor
    func archiveOpenThread() async throws {
        let host = "archive-\(UUID().uuidString.lowercased()).buddies.local"
        let defaults = try #require(UserDefaults(suiteName: host))
        defer { defaults.removePersistentDomain(forName: host) }
        let root = Self.makePost(id: "root", ord: "0001", body: "Topic")
        let newest = OSAllocatedUnfairLock(initialState: "0003")
        let session = CoreMockURLProtocol.makeSession(host: host) { request in
            let url = try #require(request.url)
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            let ord = url.path.contains("/workspaces/") ? "0002" : newest.withLock { $0 }
            let reply = Self.makePost(id: "reply-\(ord)", ord: ord, body: "Reply", rootId: root.id)
            if url.path.hasSuffix("/thread") {
                return (response, try JSONEncoder().encode(ThreadPage(root: root, posts: [reply])))
            }
            let channel = Channel(id: root.channelId, workspaceId: "ws", kind: .public(name: "general", purpose: ""),
                                  createdBy: .owner, createdAt: root.createdAt)
            let row = FollowedThread(channel: channel, root: root, replies: 1, participants: [.owner],
                                     tail: .caughtUp(hidden: 0, posts: [reply]))
            return (response, try JSONEncoder().encode(FollowedThreads(threads: [row], more: false)))
        }
        defer {
            session.finishTasksAndInvalidate()
            CoreMockURLProtocol.unregister(host: host)
        }
        let store = ChannelsStore(defaults: defaults)
        let url = try #require(URL(string: "https://\(host)"))
        store.attach(httpClient: BuddiesHTTPClient(baseURL: url, session: session))
        await store.loadThread(rootPostId: root.id)
        let latest = store.latestActivityOrd(for: root, workspaceId: "ws")
        #expect(latest == "0003")
        store.hideThread(rootId: root.id, activityOrd: latest)
        await store.loadFollowedThreads(.project("ws"))
        await store.loadFollowedThreads(.all)
        #expect(store.hiddenFollowedThreads(in: [.all]).map(\.root.id) == [root.id])
        #expect(store.hiddenFollowedThreads(in: [.project("ws")]).map(\.root.id) == [root.id])
        #expect(store.threadReplies(for: root.id).last?.ord == latest)

        // Only All projects sees the new reply. Re-archiving must also cover that newer row.
        newest.withLock { $0 = "0004" }
        await store.loadFollowedThreads(.all)
        #expect(store.followedThreads(in: [.all]).map(\.root.id) == [root.id])
        let updated = store.latestActivityOrd(for: root, workspaceId: "ws")
        #expect(updated == "0004")
        store.hideThread(rootId: root.id, activityOrd: updated)
        #expect(store.followedThreads(in: [.all, .project("ws")]).isEmpty)
        store.unhideThread(rootId: root.id)
        #expect(store.followedThreads(for: "ws").first?.root.id == root.id)
    }

    // MARK: - PreferencesStore

    @Test("PreferencesStore persists to isolated UserDefaults and resets to defaults")
    @MainActor
    func preferencesPersistenceAndReset() throws {
        let suiteName = "com.buddies.tests.prefs.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = PreferencesStore(defaults: defaults)
        #expect(store.kokoroVoiceId == PreferencesStore.defaultKokoroVoiceId)
        #expect(store.kokoroSpeed == PreferencesStore.defaultKokoroSpeed)
        #expect(store.autoReadReplies == PreferencesStore.defaultAutoReadReplies)
        #expect(store.parakeetModelVersion == PreferencesStore.defaultParakeetModelVersion)
        #expect(store.useOnDeviceSTT == PreferencesStore.defaultUseOnDeviceSTT)
        #expect(store.colorScheme == PreferencesStore.defaultColorScheme)
        #expect(store.hapticsEnabled == PreferencesStore.defaultHapticsEnabled)

        store.kokoroVoiceId = "am_adam"
        store.kokoroSpeed = 1.25
        store.autoReadReplies = true
        store.parakeetModelVersion = "v4"
        store.useOnDeviceSTT = false
        store.colorScheme = .dark
        store.hapticsEnabled = false

        // Re-instantiate against the same suite to verify persistence
        let reloaded = PreferencesStore(defaults: defaults)
        #expect(reloaded.kokoroVoiceId == "am_adam")
        #expect(reloaded.kokoroSpeed == 1.25)
        #expect(reloaded.autoReadReplies == true)
        #expect(reloaded.parakeetModelVersion == "v4")
        #expect(reloaded.useOnDeviceSTT == false)
        #expect(reloaded.colorScheme == .dark)
        #expect(reloaded.hapticsEnabled == false)

        reloaded.resetToDefaults()
        #expect(reloaded.kokoroVoiceId == PreferencesStore.defaultKokoroVoiceId)
        #expect(reloaded.kokoroSpeed == PreferencesStore.defaultKokoroSpeed)
        #expect(reloaded.autoReadReplies == PreferencesStore.defaultAutoReadReplies)
        #expect(reloaded.parakeetModelVersion == PreferencesStore.defaultParakeetModelVersion)
        #expect(reloaded.useOnDeviceSTT == PreferencesStore.defaultUseOnDeviceSTT)
        #expect(reloaded.colorScheme == PreferencesStore.defaultColorScheme)
        #expect(reloaded.hapticsEnabled == PreferencesStore.defaultHapticsEnabled)
    }

    @Test("One-time STT migration moves legacy Build 3 values to fluid-speech-pro without overriding later choices")
    @MainActor
    func sttLegacyMigrationRunsOnce() throws {
        for legacy in ["parakeet-ultra", "ultra", "v3"] {
            let suiteName = "com.buddies.tests.sttmig.\(legacy).\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }

            defaults.set(legacy, forKey: "buddies.preferences.parakeetModelVersion")
            let store = PreferencesStore(defaults: defaults)
            #expect(store.parakeetModelVersion == "fluid-speech-pro")
            #expect(defaults.integer(forKey: PreferencesStore.sttMigrationVersionKey) == PreferencesStore.currentSTTMigrationVersion)

            // User intentionally switches back afterward — reloading must NOT re-migrate.
            store.parakeetModelVersion = legacy
            let reloaded = PreferencesStore(defaults: defaults)
            #expect(reloaded.parakeetModelVersion == legacy)
        }

        // Fresh install records migration version 1 without altering future intentional choices.
        let freshSuite = "com.buddies.tests.sttmig.fresh.\(UUID().uuidString)"
        let freshDefaults = try #require(UserDefaults(suiteName: freshSuite))
        defer { freshDefaults.removePersistentDomain(forName: freshSuite) }
        let freshStore = PreferencesStore(defaults: freshDefaults)
        #expect(freshStore.parakeetModelVersion == "fluid-speech-pro")
        #expect(freshDefaults.integer(forKey: PreferencesStore.sttMigrationVersionKey) == 1)

        // Explicit non-legacy choices (redux / v2) are preserved across migration.
        for preserved in ["redux", "v2"] {
            let suiteName = "com.buddies.tests.sttmig.\(preserved).\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }

            defaults.set(preserved, forKey: "buddies.preferences.parakeetModelVersion")
            let store = PreferencesStore(defaults: defaults)
            #expect(store.parakeetModelVersion == preserved)
            #expect(defaults.integer(forKey: PreferencesStore.sttMigrationVersionKey) == 1)
        }
    }

    // MARK: - SearchStore

    @Test("SearchStore debounces rapid queries and clear cancels state")
    @MainActor
    func searchStoreDebounceAndClear() async throws {
        let host = "store-search-\(UUID().uuidString.lowercased()).buddies.local"
        let baseURL = try #require(URL(string: "https://\(host)"))
        let queries = OSAllocatedUnfairLock<[String]>(initialState: [])

        let session = CoreMockURLProtocol.makeSession(host: host) { request in
            let q = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "q" })?.value ?? ""
            queries.withLock { $0.append("\(request.url!.path)?q=\(q)") }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(#"{"channels":[],"posts":[]}"#.utf8))
        }
        defer {
            session.finishTasksAndInvalidate()
            CoreMockURLProtocol.unregister(host: host)
        }

        let client = BuddiesHTTPClient(baseURL: baseURL, session: session)
        let store = SearchStore(debounceDuration: .milliseconds(40))
        store.attach(httpClient: client)

        store.search(query: "fi", workspaceId: "ws_1")
        store.search(query: "fin", workspaceId: "ws_1")
        store.search(query: "final", workspaceId: "ws_1")
        #expect(store.isSearching == true)

        for _ in 0..<40 {
            if !store.isSearching { break }
            try await Task.sleep(for: .milliseconds(25))
        }

        #expect(store.isSearching == false)
        #expect(store.errorMessage == nil)
        #expect(store.workspaceResults != nil)

        let recorded = queries.withLock { $0 }
        #expect(recorded == ["/api/buddies/workspaces/ws_1/search?q=final"])

        store.clear()
        #expect(store.query.isEmpty)
        #expect(store.workspaceResults == nil)
        #expect(store.isSearching == false)
    }
}
