@testable import BuddiesCore
import BuddiesWire
import Foundation
import os
import Testing

@Suite("HiddenThreads")
@MainActor
struct HiddenThreadsTests {
    private static func makeDefaults() -> (UserDefaults, String) {
        let suiteName = "com.bardy.buddies.tests.hiddenThreads.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        return (defaults, suiteName)
    }

    private nonisolated static func makeThread(
        id: String,
        workspaceId: String = "ws_a",
        channelId: String = "ch_a",
        rootOrd: String = "0001",
        replyOrd: String = "0002",
        unread: Bool = false
    ) -> FollowedThread {
        let channel = Channel(
            id: channelId,
            workspaceId: workspaceId,
            kind: .public(name: "general", purpose: ""),
            createdBy: .owner,
            createdAt: "2026-12-29T00:00:00Z"
        )
        let root = Post(
            id: id,
            channelId: channelId,
            author: .owner,
            body: "Topic \(id)",
            createdAt: "2026-12-29T00:00:00Z",
            ord: rootOrd
        )
        let reply = Post(
            id: "\(id)_r_\(replyOrd)",
            channelId: channelId,
            author: .buddy(id: "b1"),
            rootId: id,
            replyToId: id,
            body: "Reply \(replyOrd)",
            createdAt: "2026-12-29T00:01:00Z",
            ord: replyOrd
        )
        return FollowedThread(
            channel: channel,
            root: root,
            replies: 1,
            participants: [.owner, .buddy(id: "b1")],
            tail: unread ? .unread(hidden: 0, posts: [reply]) : .caughtUp(hidden: 0, posts: [reply]),
            unread: unread ? 1 : 0
        )
    }

    @Test("hide persists across launches, removes from active list, keeps detail lookup, and recovers from corrupt storage")
    func hidePersistenceAndUnhide() async throws {
        let (defaults, suiteName) = Self.makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let host = "hidden-persist-\(UUID().uuidString.lowercased()).buddies.local"
        let baseURL = try #require(URL(string: "https://\(host)"))
        let t1 = Self.makeThread(id: "t1", replyOrd: "0005", unread: false)
        let t2 = Self.makeThread(id: "t2", replyOrd: "0006", unread: true)
        let payload = try JSONEncoder().encode(FollowedThreads(threads: [t1, t2], more: false))

        let session = CoreMockURLProtocol.makeSession(host: host) { request in
            let url = try #require(request.url)
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, payload)
        }
        defer {
            session.finishTasksAndInvalidate()
            CoreMockURLProtocol.unregister(host: host)
        }

        let client = BuddiesHTTPClient(baseURL: baseURL, session: session)
        let store = ChannelsStore(defaults: defaults)
        store.attach(httpClient: client)
        await store.loadFollowedThreads(.all)

        #expect(store.followedThreads(in: [.all]).map(\.root.id) == ["t2", "t1"])
        #expect(store.hiddenFollowedThreads(in: [.all]).isEmpty)

        // Hide t2: removed from active list, appears in hidden list, still resolvable by followedThread.
        store.hideThread(t2)
        #expect(store.isThreadHidden(t2))
        #expect(store.followedThreads(in: [.all]).map(\.root.id) == ["t1"])
        #expect(store.hiddenFollowedThreads(in: [.all]).map(\.root.id) == ["t2"])
        #expect(store.followedThread(rootId: "t2", workspaceId: "ws_a")?.root.id == "t2")

        // clearAll (reconnect / server reset) preserves device-local hidden preferences.
        store.clearAll()
        #expect(store.hiddenThreadOrds == ["t2": "0006"])

        // New ChannelsStore instance with the same UserDefaults restores hidden state.
        let relaunched = ChannelsStore(defaults: defaults)
        relaunched.attach(httpClient: client)
        await relaunched.loadFollowedThreads(.all)
        #expect(relaunched.followedThreads(in: [.all]).map(\.root.id) == ["t1"])
        #expect(relaunched.hiddenFollowedThreads(in: [.all]).map(\.root.id) == ["t2"])

        // Unhide restores immediately and clears storage when empty.
        relaunched.unhideThread(rootId: "t2")
        #expect(relaunched.followedThreads(in: [.all]).map(\.root.id) == ["t2", "t1"])
        #expect(relaunched.hiddenFollowedThreads(in: [.all]).isEmpty)
        #expect(defaults.object(forKey: "buddies.threads.hiddenOrds") == nil)

        // Batch unhide clears multiple threads at once.
        relaunched.hideThread(t1)
        relaunched.hideThread(t2)
        #expect(relaunched.followedThreads(in: [.all]).isEmpty)
        relaunched.unhideThreads(rootIds: ["t1", "t2"])
        #expect(relaunched.followedThreads(in: [.all]).count == 2)

        // Corrupt UserDefaults payload is discarded cleanly on launch.
        defaults.set(Data("corrupt".utf8), forKey: "buddies.threads.hiddenOrds")
        let recovered = ChannelsStore(defaults: defaults)
        #expect(recovered.hiddenThreadOrds.isEmpty)
        #expect(defaults.object(forKey: "buddies.threads.hiddenOrds") == nil)
    }

    @Test("hidden thread stays hidden on read or same ord, and auto-unhides on newer reply or owner sendPost")
    func reactivationOnNewActivity() async throws {
        let (defaults, suiteName) = Self.makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let host = "hidden-reactivate-\(UUID().uuidString.lowercased()).buddies.local"
        let baseURL = try #require(URL(string: "https://\(host)"))
        let phase = OSAllocatedUnfairLock<Int>(initialState: 0)

        let session = CoreMockURLProtocol.makeSession(host: host) { request in
            let url = try #require(request.url)
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if request.httpMethod == "POST", url.path.hasSuffix("/posts") {
                let created = Post(
                    id: "p_owner_reply",
                    channelId: "ch_a",
                    author: .owner,
                    rootId: "t_quiet",
                    replyToId: "t_quiet",
                    body: "Waking this up",
                    createdAt: "2026-12-29T00:05:00Z",
                    ord: "0020"
                )
                return (response, try JSONEncoder().encode(CreatePostResponse(post: created)))
            }
            let currentPhase = phase.withLock { $0 }
            let rows: [FollowedThread]
            switch currentPhase {
            case 0:
                // Initial: both threads at ord 0005 / 0010.
                rows = [
                    Self.makeThread(id: "t_wakes", replyOrd: "0005", unread: true),
                    Self.makeThread(id: "t_quiet", replyOrd: "0010", unread: true),
                ]
            case 1:
                // t_quiet marked read elsewhere (same ord 0010), t_wakes unchanged (ord 0005).
                rows = [
                    Self.makeThread(id: "t_wakes", replyOrd: "0005", unread: true),
                    Self.makeThread(id: "t_quiet", replyOrd: "0010", unread: false),
                ]
            default:
                // t_wakes gets a brand-new reply (ord 0008 > 0005); t_quiet still at 0010.
                rows = [
                    Self.makeThread(id: "t_wakes", replyOrd: "0008", unread: true),
                    Self.makeThread(id: "t_quiet", replyOrd: "0010", unread: false),
                ]
            }
            return (response, try JSONEncoder().encode(FollowedThreads(threads: rows, more: false)))
        }
        defer {
            session.finishTasksAndInvalidate()
            CoreMockURLProtocol.unregister(host: host)
        }

        let store = ChannelsStore(defaults: defaults)
        store.attach(httpClient: BuddiesHTTPClient(baseURL: baseURL, session: session))
        await store.loadFollowedThreads(.all)

        let initial = store.followedThreads(in: [.all])
        for thread in initial {
            store.hideThread(thread)
        }
        #expect(store.followedThreads(in: [.all]).isEmpty)
        #expect(store.hiddenFollowedThreads(in: [.all]).count == 2)

        // Phase 1: marking read on server (same ord) keeps both threads hidden.
        phase.withLock { $0 = 1 }
        await store.loadFollowedThreads(.all)
        #expect(store.followedThreads(in: [.all]).isEmpty)
        #expect(store.hiddenThreadOrds["t_quiet"] == "0010")

        // Phase 2: newer reply on t_wakes auto-unhides it and prunes its stored entry.
        phase.withLock { $0 = 2 }
        await store.loadFollowedThreads(.all)
        #expect(store.followedThreads(in: [.all]).map(\.root.id) == ["t_wakes"])
        #expect(store.hiddenFollowedThreads(in: [.all]).map(\.root.id) == ["t_quiet"])
        #expect(store.hiddenThreadOrds["t_wakes"] == nil)
        #expect(store.hiddenThreadOrds["t_quiet"] == "0010")

        // Owner replying in t_quiet with a newer ord immediately unhides it.
        _ = try await store.sendPost(channelId: "ch_a", body: "Waking this up", replyToId: "t_quiet")
        #expect(store.hiddenThreadOrds["t_quiet"] == nil)
    }

    @Test("hiding an unread thread decrements AppConnectionStore unreadThreadCount and restores on unhide or reactivation")
    func unreadBadgeAdjustment() async throws {
        let (defaults, suiteName) = Self.makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let host = "hidden-badge-\(UUID().uuidString.lowercased()).buddies.local"
        let baseURL = try #require(URL(string: "https://\(host)"))
        let wokeUp = OSAllocatedUnfairLock<Bool>(initialState: false)

        let session = CoreMockURLProtocol.makeSession(host: host) { request in
            let url = try #require(request.url)
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if url.path == "/api/buddies/unread" {
                let rows = [
                    OwnerUnread(workspaceId: "ws_a", requests: 0, unreadChannels: 0, unreadThreads: 2),
                    OwnerUnread(workspaceId: "ws_b", requests: 0, unreadChannels: 0, unreadThreads: 1),
                ]
                return (response, try JSONEncoder().encode(rows))
            }
            let replyOrd = wokeUp.withLock { $0 } ? "0009" : "0004"
            let tA1 = Self.makeThread(id: "a_unread_1", workspaceId: "ws_a", channelId: "ch_a", replyOrd: replyOrd, unread: true)
            let tA2 = Self.makeThread(id: "a_unread_2", workspaceId: "ws_a", channelId: "ch_a", replyOrd: "0003", unread: true)
            let tA3 = Self.makeThread(id: "a_read", workspaceId: "ws_a", channelId: "ch_a", replyOrd: "0002", unread: false)
            let tB1 = Self.makeThread(id: "b_unread", workspaceId: "ws_b", channelId: "ch_b", replyOrd: "0005", unread: true)
            let rows: [FollowedThread]
            if url.path.contains("/ws_a/") {
                rows = [tA1, tA2, tA3]
            } else if url.path.contains("/ws_b/") {
                rows = [tB1]
            } else {
                rows = [tA1, tA2, tA3, tB1]
            }
            return (response, try JSONEncoder().encode(FollowedThreads(threads: rows, more: false)))
        }
        defer {
            session.finishTasksAndInvalidate()
            CoreMockURLProtocol.unregister(host: host)
        }

        let client = BuddiesHTTPClient(baseURL: baseURL, session: session)
        let channelsStore = ChannelsStore(defaults: defaults)
        channelsStore.attach(httpClient: client)

        let connection = AppConnectionStore(
            credentials: KeychainStore(service: "com.bardy.buddies.tests.hiddenThreads.\(UUID().uuidString)"),
            channelsStore: channelsStore
        )
        // Load both .all and .project("ws_a") so deduplication across scopes is exercised.
        await channelsStore.loadFollowedThreads(.all)
        await channelsStore.loadFollowedThreads(.project("ws_a"))

        // Before unreadByWorkspace loads, per-workspace fallback reflects visible unread threads.
        #expect(connection.unreadThreadCount(for: "ws_a") == 2)
        #expect(connection.unreadThreadCount == 0)

        // Populate server unread totals across two workspaces.
        connection.unreadByWorkspace = [
            "ws_a": OwnerUnread(workspaceId: "ws_a", requests: 0, unreadChannels: 0, unreadThreads: 2),
            "ws_b": OwnerUnread(workspaceId: "ws_b", requests: 0, unreadChannels: 0, unreadThreads: 1),
        ]
        #expect(connection.unreadThreadCount(for: "ws_a") == 2)
        #expect(connection.unreadThreadCount(for: "ws_b") == 1)
        #expect(connection.unreadThreadCount == 3)

        let threadsA = channelsStore.followedThreads(for: "ws_a")
        let unread1 = try #require(threadsA.first { $0.root.id == "a_unread_1" })
        let unread2 = try #require(threadsA.first { $0.root.id == "a_unread_2" })
        let read1 = try #require(threadsA.first { $0.root.id == "a_read" })

        // Hiding a caught-up thread does not change unread counts.
        channelsStore.hideThread(read1)
        #expect(channelsStore.hiddenUnreadThreadCount(for: "ws_a") == 0)
        #expect(connection.unreadThreadCount(for: "ws_a") == 2)
        #expect(connection.unreadThreadCount == 3)

        // Hiding an unread thread decrements once even though it exists in both .all and .project("ws_a").
        channelsStore.hideThread(unread1)
        #expect(channelsStore.hiddenUnreadThreadCount(for: "ws_a") == 1)
        #expect(connection.unreadThreadCount(for: "ws_a") == 1)
        #expect(connection.unreadThreadCount == 2)

        // Clamps safely at zero if server total lags behind local hidden count.
        channelsStore.hideThread(unread2)
        #expect(connection.unreadThreadCount(for: "ws_a") == 0)
        #expect(connection.unreadThreadCount == 1)
        connection.unreadByWorkspace["ws_a"] = OwnerUnread(workspaceId: "ws_a", requests: 0, unreadChannels: 0, unreadThreads: 1)
        #expect(connection.unreadThreadCount(for: "ws_a") == 0)
        connection.unreadByWorkspace["ws_a"] = OwnerUnread(workspaceId: "ws_a", requests: 0, unreadChannels: 0, unreadThreads: 2)
        channelsStore.unhideThread(rootId: unread2.root.id)

        // Unhiding restores immediately.
        channelsStore.unhideThread(rootId: unread1.root.id)
        #expect(channelsStore.hiddenUnreadThreadCount(for: "ws_a") == 0)
        #expect(connection.unreadThreadCount(for: "ws_a") == 2)
        #expect(connection.unreadThreadCount == 3)

        // Hide again, then wake up with a newer reply: badge restores automatically.
        channelsStore.hideThread(unread1)
        #expect(channelsStore.hiddenUnreadThreadCount(for: "ws_a") == 1)
        #expect(connection.unreadThreadCount == 2)
        wokeUp.withLock { $0 = true }
        await channelsStore.loadFollowedThreads(.all)
        await channelsStore.loadFollowedThreads(.project("ws_a"))
        #expect(channelsStore.hiddenUnreadThreadCount(for: "ws_a") == 0)
        #expect(connection.unreadThreadCount(for: "ws_a") == 2)
        #expect(connection.unreadThreadCount == 3)
    }
}
