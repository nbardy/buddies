@testable import BuddiesCore
import BuddiesWire
import Foundation
import os
import Testing

@Suite("Feed Unread Divider, Outbox, Task Filter & Batched Read Marks")
@MainActor
struct FeedUnreadOutboxTests {
    private func makePost(
        id: String,
        channelId: String = "ch_1",
        author: Actor,
        rootId: String? = nil,
        taskId: String? = nil,
        body: String = "Hello",
        ord: String
    ) -> Post {
        Post(
            id: id,
            channelId: channelId,
            author: author,
            rootId: rootId,
            taskId: taskId,
            body: body,
            createdAt: "2026-12-29T08:00:00Z",
            ord: ord
        )
    }

    private nonisolated static func makePostJSON(
        id: String,
        channelId: String = "ch_1",
        authorJSON: String = #"{"kind":"owner"}"#,
        rootId: String? = nil,
        replyToId: String? = nil,
        body: String = "Hello",
        ord: String = "00010"
    ) -> String {
        let root = rootId.map { #""\#($0)""# } ?? "null"
        let reply = replyToId.map { #""\#($0)""# } ?? "null"
        return """
        {
          "post": {
            "id": "\(id)",
            "channelId": "\(channelId)",
            "author": \(authorJSON),
            "rootId": \(root),
            "replyToId": \(reply),
            "body": "\(body)",
            "evidence": [],
            "request": { "state": "none" },
            "createdAt": "2026-12-29T08:00:00Z",
            "ord": "\(ord)",
            "broadcast": false
          }
        }
        """
    }

    // MARK: - Arrival Cursor & Unread Divider

    @Test("firstUnreadPostIndex finds oldest non-owner post after arrival cursor")
    func firstUnreadPostIndexCases() {
        let posts = [
            makePost(id: "p1", author: .owner, ord: "00001"),
            makePost(id: "p2", author: .buddy(id: "b1"), ord: "00002"),
            makePost(id: "p3", author: .owner, ord: "00003"),
            makePost(id: "p4", author: .buddy(id: "b1"), ord: "00004"),
            makePost(id: "p5", author: .owner, ord: "00005"),
        ]

        // Never read skips leading owner post and marks first Buddy post
        #expect(ChannelsStore.firstUnreadPostIndex(posts: posts, lastReadOrd: nil) == 1)
        #expect(ChannelsStore.firstUnreadPostIndex(posts: posts, lastReadOrd: "") == 1)

        // Read through p2 skips owner p3 and marks Buddy p4
        #expect(ChannelsStore.firstUnreadPostIndex(posts: posts, lastReadOrd: "00002") == 3)

        // Only owner posts after p4 -> no divider
        #expect(ChannelsStore.firstUnreadPostIndex(posts: posts, lastReadOrd: "00004") == nil)

        // Fully caught up
        #expect(ChannelsStore.firstUnreadPostIndex(posts: posts, lastReadOrd: "00005") == nil)
    }

    @Test("isThreadUnread checks reply author and arrival cursor")
    func isThreadUnreadCases() {
        let buddyStat = ThreadStat(
            rootId: "r1",
            replies: 2,
            lastReplyAt: "2026-12-29T08:05:00Z",
            lastReplyOrd: "00010",
            lastReplyAuthor: .buddy(id: "b1")
        )
        let ownerStat = ThreadStat(
            rootId: "r2",
            replies: 1,
            lastReplyAt: "2026-12-29T08:06:00Z",
            lastReplyOrd: "00011",
            lastReplyAuthor: .owner
        )

        #expect(ChannelsStore.isThreadUnread(stat: buddyStat, lastReadOrd: nil) == true)
        #expect(ChannelsStore.isThreadUnread(stat: buddyStat, lastReadOrd: "00009") == true)
        #expect(ChannelsStore.isThreadUnread(stat: buddyStat, lastReadOrd: "00010") == false)
        #expect(ChannelsStore.isThreadUnread(stat: buddyStat, lastReadOrd: "00012") == false)

        #expect(ChannelsStore.isThreadUnread(stat: ownerStat, lastReadOrd: nil) == false)
        #expect(ChannelsStore.isThreadUnread(stat: ownerStat, lastReadOrd: "00001") == false)
    }

    @Test("arrival cursor snapshot can be set, read, reset, and cleared")
    func arrivalCursorSnapshotLifecycle() {
        let store = ChannelsStore()
        #expect(store.arrivalLastReadOrd(for: "ch_1") == nil)

        store.setArrivalLastReadOrd("00007", for: "ch_1")
        #expect(store.arrivalLastReadOrd(for: "ch_1") == "00007")

        store.resetArrivalLastReadOrd(for: "ch_1")
        #expect(store.arrivalLastReadOrd(for: "ch_1") == nil)

        store.setArrivalLastReadOrd("00008", for: "ch_1")
        store.clearAll()
        #expect(store.arrivalLastReadOrd(for: "ch_1") == nil)
    }

    // MARK: - Task Filter

    @Test("task filter matches posts and preserves deep-linked taskId")
    func taskFilterHelpers() {
        let posts = [
            makePost(id: "p1", author: .buddy(id: "b1"), taskId: "task_a", ord: "00001"),
            makePost(id: "p2", author: .owner, taskId: nil, ord: "00002"),
            makePost(id: "p3", author: .buddy(id: "b2"), taskId: "task_b", ord: "00003"),
            makePost(id: "p4", author: .owner, taskId: "task_a", ord: "00004"),
        ]

        #expect(ChannelsStore.filterPosts(posts, byTaskId: nil).map(\.id) == ["p1", "p2", "p3", "p4"])
        #expect(ChannelsStore.filterPosts(posts, byTaskId: "").map(\.id) == ["p1", "p2", "p3", "p4"])
        #expect(ChannelsStore.filterPosts(posts, byTaskId: "task_a").map(\.id) == ["p1", "p4"])
        #expect(ChannelsStore.filterPosts(posts, byTaskId: "task_missing").isEmpty)

        #expect(ChannelsStore.taskIds(in: posts) == ["task_a", "task_b"])
        #expect(
            ChannelsStore.taskIds(in: posts, including: "task_deep") == ["task_a", "task_b", "task_deep"]
        )
    }

    // MARK: - Optimistic Outbox Lifecycle

    @Test("outbox transitions from sending to dropped on success and failed to retried/dismissed")
    func outboxLifecycle() async throws {
        let host = "outbox-\(UUID().uuidString.lowercased()).buddies.local"
        let baseURL = try #require(URL(string: "https://\(host)"))
        let shouldFail = OSAllocatedUnfairLock(initialState: false)
        let recordedBodies = OSAllocatedUnfairLock<[String]>(initialState: [])

        let session = CoreMockURLProtocol.makeSession(host: host) { request in
            let bodyData = CoreMockURLProtocol.readBodyData(from: request)
            let bodyString = String(data: bodyData, encoding: .utf8) ?? ""
            recordedBodies.withLock { $0.append(bodyString) }

            if shouldFail.withLock({ $0 }) {
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 500,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (response, Data(#"{"error":"server busy"}"#.utf8))
            }

            let responseBody = Self.makePostJSON(
                id: "p_sent_\(recordedBodies.withLock { $0.count })",
                body: "Saved",
                ord: "00010"
            )
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(responseBody.utf8))
        }
        defer {
            session.finishTasksAndInvalidate()
            CoreMockURLProtocol.unregister(host: host)
        }

        let client = BuddiesHTTPClient(baseURL: baseURL, session: session)
        let store = ChannelsStore()
        store.attach(httpClient: client)

        // 1. Success drops outbox entry and inserts created post
        let sent = await store.sendChannelMessage(channelId: "ch_1", body: "First", kind: .request)
        #expect(sent != nil)
        #expect(store.outbox(for: "ch_1").isEmpty)
        #expect(store.posts(for: "ch_1").count == 1)

        // 2. Failure marks entry .failed and preserves metadata
        shouldFail.withLock { $0 = true }
        let failed = await store.sendThreadReply(
            channelId: "ch_1",
            rootId: "r_1",
            body: "My answer",
            kind: .inform,
            answers: "req_1"
        )
        #expect(failed == nil)
        #expect(store.outbox(for: "ch_1").isEmpty)
        let threadOutbox = store.outbox(for: "ch_1", rootId: "r_1")
        #expect(threadOutbox.count == 1)
        let entry = try #require(threadOutbox.first)
        #expect(entry.body == "My answer")
        #expect(entry.answers == "req_1")
        if case .failed(let message) = entry.status {
            #expect(message.contains("server busy"))
        } else {
            Issue.record("Expected failed outbox status, got \(entry.status)")
        }

        // 3. Retry succeeds and removes entry
        shouldFail.withLock { $0 = false }
        let retried = await store.retryOutboxEntry(id: entry.id)
        #expect(retried != nil)
        #expect(store.outbox(for: "ch_1", rootId: "r_1").isEmpty)

        // 4. Verify request/answers fields reached the wire
        let payloads = recordedBodies.withLock { $0 }
        let firstObj = try #require(
            try JSONSerialization.jsonObject(with: Data(payloads[0].utf8)) as? [String: Any]
        )
        #expect(firstObj["kind"] as? String == "request")

        let replyObj = try #require(
            try JSONSerialization.jsonObject(with: Data(payloads[1].utf8)) as? [String: Any]
        )
        #expect(replyObj["replyToId"] as? String == "r_1")
        #expect(replyObj["answers"] as? String == "req_1")

        // 5. Dismiss removes failed entry without retrying
        shouldFail.withLock { $0 = true }
        _ = await store.sendChannelMessage(channelId: "ch_1", body: "Drop me")
        let toDismiss = try #require(store.outbox(for: "ch_1").first)
        store.dismissOutboxEntry(id: toDismiss.id)
        #expect(store.outbox(for: "ch_1").isEmpty)
    }

    // MARK: - Batched Thread Read Marks

    @Test("concurrent markThreadRead calls coalesce into one reads batch keeping latest postId")
    func batchedThreadReadMarks() async throws {
        let host = "batch-read-\(UUID().uuidString.lowercased()).buddies.local"
        let baseURL = try #require(URL(string: "https://\(host)"))
        let recorded = OSAllocatedUnfairLock<[String]>(initialState: [])

        let session = CoreMockURLProtocol.makeSession(host: host) { request in
            let bodyString = String(data: CoreMockURLProtocol.readBodyData(from: request), encoding: .utf8) ?? ""
            recorded.withLock { $0.append(bodyString) }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(#"{"ok":true}"#.utf8))
        }
        defer {
            session.finishTasksAndInvalidate()
            CoreMockURLProtocol.unregister(host: host)
        }

        let client = BuddiesHTTPClient(baseURL: baseURL, session: session)
        let store = ChannelsStore()
        store.attach(httpClient: client)

        // In batchedThreadReadMarks, sibling async lets sometimes registered p_old last.
        // The direct call registers it before suspending and yielding MainActor to the queued marks.
        let newer = Task { @MainActor in
            await store.markThreadRead(rootId: "root_1", postId: "p_new")
        }
        let other = Task { @MainActor in
            await store.markThreadRead(rootId: "root_2", postId: "p_other")
        }
        let first = await store.markThreadRead(rootId: "root_1", postId: "p_old")
        #expect(first)
        #expect(await newer.value)
        #expect(await other.value)

        let requests = recorded.withLock { $0 }
        #expect(requests.count == 1)

        let payload = try #require(
            try JSONSerialization.jsonObject(with: Data(requests[0].utf8)) as? [String: Any]
        )
        let reads = try #require(payload["reads"] as? [[String: String]])
        let byRoot = Dictionary(uniqueKeysWithValues: reads.compactMap { row -> (String, String)? in
            guard let rootId = row["rootId"], let postId = row["postId"] else { return nil }
            return (rootId, postId)
        })
        #expect(byRoot == ["root_1": "p_new", "root_2": "p_other"])
    }
}
