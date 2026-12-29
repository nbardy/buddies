import BuddiesWire
import Foundation
import Observation

// Pattern: sum-types (docs/patterns.md#sum-types)
public enum ThreadScope: Hashable, Sendable {
    case all
    case project(String)
}

/// A file staged in a native composer. Two selections of the same file are separate chips.
public struct MediaAttachmentUpload: Sendable, Equatable, Identifiable {
    public let id = UUID()
    public let filename: String
    public let mimeType: String
    public let data: Data

    public init(filename: String, mimeType: String, data: Data) {
        self.filename = filename
        self.mimeType = mimeType
        self.data = data
    }

    public var isImage: Bool {
        mimeType.lowercased().hasPrefix("image/")
    }
}

/// Status of an optimistic outgoing post in ``ChannelsStore``.
public enum OutboxStatus: Sendable, Equatable {
    case sending
    case failed(String)
}

/// Optimistic owner post shown immediately before the server confirms creation.
public struct OutboxEntry: Sendable, Equatable, Identifiable {
    public let id: String
    public let channelId: String
    public let rootId: String?
    public let body: String
    public let kind: PostKind
    public let answers: String?
    public let attachments: [MediaAttachmentUpload]
    public let mentionConfigs: [OwnerPostMentionConfig]
    public var status: OutboxStatus
    public let createdAt: Date

    public init(
        id: String = UUID().uuidString,
        channelId: String,
        rootId: String? = nil,
        body: String,
        kind: PostKind = .inform,
        answers: String? = nil,
        attachments: [MediaAttachmentUpload] = [],
        mentionConfigs: [OwnerPostMentionConfig] = [],
        status: OutboxStatus = .sending,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.channelId = channelId
        self.rootId = rootId
        self.body = body
        self.kind = kind
        self.answers = answers
        self.attachments = attachments
        self.mentionConfigs = mentionConfigs
        self.status = status
        self.createdAt = createdAt
    }
}

/// Errors thrown by ``ChannelsStore`` mutation methods when preconditions are not met.
public enum ChannelsStoreError: Error, LocalizedError, Sendable, Equatable {
    case notConnected
    case retryRejected(String)

    public var errorDescription: String? {
        switch self {
        case .notConnected:
            return "Not connected to a Buddies server."
        case .retryRejected(let reason):
            return reason
        }
    }
}

/// `@MainActor` observable store for Buddy channels, channel feeds, threads, reactions,
/// followed threads, and active Buddy responding indicators.
///
/// Posts and replies are always stored deduplicated by `id` and sorted oldest-first by `(ord, id)`
/// for feed rendering. Rapid WebSocket `channel_changed` and `buddies_changed` invalidations are
/// debounced per channel/workspace to avoid HTTP storms during live Buddy replies.
@MainActor
@Observable
public final class ChannelsStore {
    private static let defaultPageLimit = 50
    private static let defaultFollowedThreadsLimit = 30
    private static let invalidationDebounce: Duration = .milliseconds(150)
    private static let hiddenThreadsKey = "buddies.threads.hiddenOrds"
    private static let readBatchDebounce: Duration = .milliseconds(50)
    private static let readBatchMaxItems = 200

    @ObservationIgnored private let defaults: UserDefaults
    private var httpClient: BuddiesHTTPClient?
    private var storeGeneration: UInt64 = 0

    // Observable backing state
    private var channelsByWorkspace: [String: [Channel]] = [:]
    private var postsByChannel: [String: [Post]] = [:]
    private var nextCursorByChannel: [String: Cursor] = [:]
    private var paginatedChannels: Set<String> = []
    private var threadStatsByChannel: [String: [String: ThreadStat]] = [:]

    private var threadRootByPost: [String: Post] = [:]
    private var threadRepliesByPost: [String: [Post]] = [:]
    private var threadNextCursorByPost: [String: Cursor] = [:]
    private var paginatedThreads: Set<String> = []

    public private(set) var followedPages: [ThreadScope: FollowedThreads] = [:]
    public private(set) var followedErrors: [ThreadScope: String] = [:]
    @ObservationIgnored private var followedRequests: [ThreadScope: UUID] = [:]
    /// Maps locally hidden thread `root.id` to the `latestActivityOrd` when it was hidden.
    /// A thread stays hidden while `latestActivityOrd <= hiddenAtOrd` and reactivates
    /// automatically if a newer reply arrives (`latestActivityOrd > hiddenAtOrd`).
    public private(set) var hiddenThreadOrds: [String: String] = [:]
    public private(set) var needsProjectFanout = false
    public private(set) var replyingRoots: Set<String> = []
    public private(set) var silentMinutes: [String: Int] = [:]
    @ObservationIgnored private var inboxRefresh: Task<Void, Never>?
    @ObservationIgnored private var respondingRequest: UUID?
    @ObservationIgnored private var supportsResponding = true
    private var responsesByChannel: [String: [ChannelResponse]] = [:]

    private var loadingChannels: Set<String> = []
    private var loadingThreads: Set<String> = []
    private var channelRefreshErrors: [String: String] = [:]
    private var threadRefreshErrors: [String: String] = [:]
    private var seatsByRoot: [String: ThreadSeatsState] = [:]
    public private(set) var outboxEntries: [OutboxEntry] = []
    public private(set) var arrivalLastReadOrdByChannel: [String: String] = [:]

    // Debounce bookkeeping (not read by views)
    @ObservationIgnored private var pendingChannelInvalidations: [String: PendingChannelInvalidation] = [:]
    @ObservationIgnored private var channelDebounceTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var buddiesChangedDebounceTask: Task<Void, Never>?
    @ObservationIgnored private var pendingThreadReads: [String: PendingThreadRead] = [:]
    @ObservationIgnored private var readBatchTask: Task<Void, Never>?

    public var lastError: String?

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.hiddenThreadOrds = Self.loadHiddenThreadOrds(from: defaults)
    }

    public func attach(httpClient: BuddiesHTTPClient?) {
        self.httpClient = httpClient
        needsProjectFanout = false
        supportsResponding = true
    }

    // MARK: - Getters

    public func channels(for workspaceId: String) -> [Channel] {
        channelsByWorkspace[workspaceId] ?? []
    }

    /// Returns channel posts sorted oldest-first, deduplicated by `id`, with superseded
    /// `reply_failed` posts hidden.
    public func posts(for channelId: String) -> [Post] {
        Self.withoutSupersededFailures(postsByChannel[channelId] ?? [])
    }

    /// Returns channel posts optionally filtered to a single `taskId`.
    public func posts(for channelId: String, taskId: String?) -> [Post] {
        Self.filterPosts(posts(for: channelId), byTaskId: taskId)
    }

    /// Returns optimistic outbox entries for a channel (`rootId == nil`) or a specific thread.
    public func outbox(for channelId: String, rootId: String? = nil) -> [OutboxEntry] {
        outboxEntries.filter { $0.channelId == channelId && $0.rootId == rootId }
    }

    /// Returns the arrival `lastReadOrd` snapshot captured when opening `channelId`.
    public func arrivalLastReadOrd(for channelId: String) -> String? {
        arrivalLastReadOrdByChannel[channelId]
    }

    /// Records the arrival `lastReadOrd` snapshot for `channelId` so the `"New messages"`
    /// divider stays anchored while the visit marks new posts read.
    public func setArrivalLastReadOrd(_ ord: String?, for channelId: String) {
        if let ord, !ord.isEmpty {
            arrivalLastReadOrdByChannel[channelId] = ord
        } else {
            arrivalLastReadOrdByChannel.removeValue(forKey: channelId)
        }
    }

    public func resetArrivalLastReadOrd(for channelId: String) {
        arrivalLastReadOrdByChannel.removeValue(forKey: channelId)
    }

    /// Returns the oldest unread non-owner post index in an oldest-first post list, or `nil`
    /// when caught up. Mirrors `firstUnreadPostId` in `client/src/components/buddies/channel-data.ts`.
    public nonisolated static func firstUnreadPostIndex(posts: [Post], lastReadOrd: String?) -> Int? {
        let cursor = lastReadOrd.flatMap { $0.isEmpty ? nil : $0 }
        return posts.firstIndex { post in
            guard !post.author.isOwner else { return false }
            guard let cursor else { return true }
            return post.ord > cursor
        }
    }

    /// Whether a thread's latest reply (by someone else) landed after the arrival cursor.
    public nonisolated static func isThreadUnread(stat: ThreadStat, lastReadOrd: String?) -> Bool {
        guard !stat.lastReplyAuthor.isOwner else { return false }
        guard let cursor = lastReadOrd, !cursor.isEmpty else { return true }
        return stat.lastReplyOrd > cursor
    }

    /// Filters posts to those matching `taskId` when non-empty.
    public nonisolated static func filterPosts(_ posts: [Post], byTaskId taskId: String?) -> [Post] {
        guard let taskId, !taskId.isEmpty else { return posts }
        return posts.filter { $0.taskId == taskId }
    }

    /// Distinct non-empty `taskId` values referenced by `posts`, preserving order and optionally
    /// appending a deep-linked `selectedTaskId` not yet present in loaded posts.
    public nonisolated static func taskIds(in posts: [Post], including selectedTaskId: String? = nil) -> [String] {
        var seen = Set<String>()
        var ordered: [String] = []
        for post in posts {
            if let taskId = post.taskId, !taskId.isEmpty, seen.insert(taskId).inserted {
                ordered.append(taskId)
            }
        }
        if let selectedTaskId, !selectedTaskId.isEmpty, seen.insert(selectedTaskId).inserted {
            ordered.append(selectedTaskId)
        }
        return ordered
    }

    public func threadStats(for channelId: String) -> [String: ThreadStat] {
        threadStatsByChannel[channelId] ?? [:]
    }

    public func threadRoot(for postId: String) -> Post? {
        threadRootByPost[postId]
    }

    /// Returns thread replies sorted oldest-first, deduplicated by `id`, with superseded
    /// `reply_failed` posts hidden.
    public func threadReplies(for postId: String) -> [Post] {
        Self.withoutSupersededFailures(threadRepliesByPost[postId] ?? [])
    }

    // Pattern: ordered-ids (docs/patterns.md#ordered-ids)
    // Detail can open without an inbox row, and either inbox can lag behind the other.
    // Archiving at a stale reply would undo itself on refresh. Guard: archiveOpenThread.
    public func latestActivityOrd(for root: Post, workspaceId: String) -> String {
        var latest = root.ord
        if let reply = threadRepliesByPost[root.id]?.last {
            latest = max(latest, reply.ord)
        }
        if let stats = threadStatsByChannel[root.channelId]?[root.id] {
            latest = max(latest, stats.lastReplyOrd)
        }
        for scope in [ThreadScope.all, .project(workspaceId)] {
            if let row = followedPages[scope]?.threads.first(where: { $0.root.id == root.id }) {
                latest = max(latest, row.latestActivityOrd)
            }
        }
        return latest
    }

    public func isThreadHidden(rootId: String, activityOrd: String) -> Bool {
        guard let hiddenAtOrd = hiddenThreadOrds[rootId] else { return false }
        return activityOrd <= hiddenAtOrd
    }

    /// A thread's Buddy seats, read only once its composer holds an @mention (`loadSeats`).
    public func seats(for rootId: String) -> ThreadSeatsState {
        seatsByRoot[rootId] ?? .idle
    }

    public func followedThreads(for workspaceId: String, includeHidden: Bool = false) -> [FollowedThread] {
        let threads = followedPages[.project(workspaceId)]?.threads ?? []
        return includeHidden ? threads : threads.filter { !isThreadHidden($0) }
    }

    // All projects can open a thread before its project page or channels have loaded.
    // Keep its title and full reply count available. Guard: globalThreadsContract.
    public func followedThread(rootId: String, workspaceId: String) -> FollowedThread? {
        followedThreads(for: workspaceId, includeHidden: true).first { $0.root.id == rootId }
            ?? followedPages[.all]?.threads.first { $0.root.id == rootId && $0.channel.workspaceId == workspaceId }
    }

    // MARK: - Hidden Threads (device-local UserDefaults)

    public func isThreadHidden(_ thread: FollowedThread) -> Bool {
        isThreadHidden(rootId: thread.root.id, activityOrd: thread.latestActivityOrd)
    }

    public func hideThread(_ thread: FollowedThread) {
        hideThread(rootId: thread.root.id, activityOrd: thread.latestActivityOrd)
    }

    public func hideThread(rootId: String, activityOrd: String) {
        guard hiddenThreadOrds[rootId] != activityOrd else { return }
        hiddenThreadOrds[rootId] = activityOrd
        persistHiddenThreadOrds()
    }

    public func unhideThread(rootId: String) {
        guard hiddenThreadOrds.removeValue(forKey: rootId) != nil else { return }
        persistHiddenThreadOrds()
    }

    public func unhideThreads(rootIds: [String]) {
        var changed = false
        for rootId in rootIds where hiddenThreadOrds.removeValue(forKey: rootId) != nil {
            changed = true
        }
        if changed {
            persistHiddenThreadOrds()
        }
    }

    /// Count of currently loaded unread threads in `workspaceId` that are locally hidden.
    public func hiddenUnreadThreadCount(for workspaceId: String) -> Int {
        guard !hiddenThreadOrds.isEmpty else { return 0 }
        var latestByRoot: [String: FollowedThread] = [:]
        let sources: [[FollowedThread]] = [
            followedPages[.all]?.threads ?? [],
            followedPages[.project(workspaceId)]?.threads ?? [],
        ]
        for threads in sources {
            for thread in threads where thread.channel.workspaceId == workspaceId {
                if let existing = latestByRoot[thread.root.id] {
                    if thread.latestActivityOrd > existing.latestActivityOrd
                        || (thread.latestActivityOrd == existing.latestActivityOrd && !thread.isUnread) {
                        latestByRoot[thread.root.id] = thread
                    }
                } else {
                    latestByRoot[thread.root.id] = thread
                }
            }
        }
        return latestByRoot.values.count { $0.isUnread && isThreadHidden($0) }
    }

    /// Returns active responding Buddy entries projected to ``Responding``.
    public func responding(for channelId: String) -> [Responding] {
        (responsesByChannel[channelId] ?? []).map { response in
            Responding(
                waiting: response.waiting,
                buddyId: response.buddyId,
                threadRootId: response.threadRootId,
                startedAt: response.startedAt,
                running: response.state == .replying,
                conversationId: nil,
                picked: response.reach == .modelPick
            )
        }
    }

    /// Returns the raw server ``ChannelResponse`` entries (including `state` and `reach`).
    public func channelResponses(for channelId: String) -> [ChannelResponse] {
        responsesByChannel[channelId] ?? []
    }

    public func isLoadingChannel(_ channelId: String) -> Bool {
        loadingChannels.contains(channelId)
    }

    public func isLoadingThread(_ rootPostId: String) -> Bool {
        loadingThreads.contains(rootPostId)
    }

    public func channelRefreshError(for channelId: String) -> String? {
        channelRefreshErrors[channelId]
    }

    public func threadRefreshError(for rootPostId: String) -> String? {
        threadRefreshErrors[rootPostId]
    }

    public func hasMorePosts(for channelId: String) -> Bool {
        nextCursorByChannel[channelId] != nil
    }

    public func hasMoreThreadReplies(for rootPostId: String) -> Bool {
        threadNextCursorByPost[rootPostId] != nil
    }

    // MARK: - Reads

    public func loadChannels(workspaceId: String) async {
        guard let httpClient else { return }
        let generation = storeGeneration
        do {
            let channels = try await httpClient.fetchChannels(workspaceId: workspaceId)
            guard generation == storeGeneration else { return }
            channelsByWorkspace[workspaceId] = channels
        } catch is CancellationError {
            return
        } catch {
            guard generation == storeGeneration else { return }
            lastError = error.localizedDescription
        }
    }

    public func loadChannelPosts(channelId: String, refresh: Bool = true) async {
        guard let httpClient else { return }
        if !refresh, postsByChannel[channelId] != nil {
            return
        }
        let generation = storeGeneration
        loadingChannels.insert(channelId)
        defer {
            if generation == storeGeneration {
                loadingChannels.remove(channelId)
            }
        }

        do {
            let page = try await httpClient.fetchChannelPosts(
                channelId: channelId,
                before: nil,
                limit: Self.defaultPageLimit
            )
            guard generation == storeGeneration else { return }

            let freshOldestFirst = Self.sortedOldestFirst(page.posts)
            if paginatedChannels.contains(channelId),
               let existing = postsByChannel[channelId],
               let oldestFreshOrd = freshOldestFirst.first?.ord {
                let olderKept = existing.filter { $0.ord < oldestFreshOrd }
                postsByChannel[channelId] = Self.mergeOldestFirst(existing: olderKept, incoming: freshOldestFirst)
            } else {
                postsByChannel[channelId] = freshOldestFirst
                nextCursorByChannel[channelId] = page.next
            }

            if nextCursorByChannel[channelId] == nil && !paginatedChannels.contains(channelId) {
                nextCursorByChannel[channelId] = page.next
            }
            mergeThreadStats(page.threads, into: channelId)
            channelRefreshErrors[channelId] = nil
        } catch is CancellationError {
            return
        } catch {
            guard generation == storeGeneration else { return }
            channelRefreshErrors[channelId] = error.localizedDescription
            lastError = error.localizedDescription
        }
    }

    public func loadOlderPosts(channelId: String) async {
        guard let httpClient else { return }
        guard !loadingChannels.contains(channelId) else { return }
        guard let cursor = nextCursorByChannel[channelId] else { return }

        let generation = storeGeneration
        loadingChannels.insert(channelId)
        defer {
            if generation == storeGeneration {
                loadingChannels.remove(channelId)
            }
        }

        do {
            let page = try await httpClient.fetchChannelPosts(
                channelId: channelId,
                before: cursor.ord,
                limit: Self.defaultPageLimit
            )
            guard generation == storeGeneration else { return }

            paginatedChannels.insert(channelId)
            let existing = postsByChannel[channelId] ?? []
            postsByChannel[channelId] = Self.mergeOldestFirst(existing: existing, incoming: page.posts)
            nextCursorByChannel[channelId] = page.next
            mergeThreadStats(page.threads, into: channelId)
            channelRefreshErrors[channelId] = nil
        } catch is CancellationError {
            return
        } catch {
            guard generation == storeGeneration else { return }
            channelRefreshErrors[channelId] = error.localizedDescription
            lastError = error.localizedDescription
        }
    }

    public func loadThread(rootPostId: String, refresh: Bool = true) async {
        guard let httpClient else { return }
        if !refresh, threadRootByPost[rootPostId] != nil, threadRepliesByPost[rootPostId] != nil {
            return
        }
        let generation = storeGeneration
        loadingThreads.insert(rootPostId)
        defer {
            if generation == storeGeneration {
                loadingThreads.remove(rootPostId)
            }
        }

        do {
            let page = try await httpClient.fetchThread(
                postId: rootPostId,
                before: nil,
                limit: Self.defaultPageLimit
            )
            guard generation == storeGeneration else { return }

            threadRootByPost[rootPostId] = page.root
            let freshOldestFirst = Self.sortedOldestFirst(page.posts)
            if paginatedThreads.contains(rootPostId),
               let existing = threadRepliesByPost[rootPostId],
               let oldestFreshOrd = freshOldestFirst.first?.ord {
                let olderKept = existing.filter { $0.ord < oldestFreshOrd }
                threadRepliesByPost[rootPostId] = Self.mergeOldestFirst(existing: olderKept, incoming: freshOldestFirst)
            } else {
                threadRepliesByPost[rootPostId] = freshOldestFirst
                threadNextCursorByPost[rootPostId] = page.next
            }
            threadRefreshErrors[rootPostId] = nil
        } catch is CancellationError {
            return
        } catch {
            guard generation == storeGeneration else { return }
            threadRefreshErrors[rootPostId] = error.localizedDescription
            lastError = error.localizedDescription
        }
    }

    public func loadOlderThreadReplies(rootPostId: String) async {
        guard let httpClient else { return }
        guard !loadingThreads.contains(rootPostId) else { return }
        guard let cursor = threadNextCursorByPost[rootPostId] else { return }

        let generation = storeGeneration
        loadingThreads.insert(rootPostId)
        defer {
            if generation == storeGeneration {
                loadingThreads.remove(rootPostId)
            }
        }

        do {
            let page = try await httpClient.fetchThread(
                postId: rootPostId,
                before: cursor.ord,
                limit: Self.defaultPageLimit
            )
            guard generation == storeGeneration else { return }

            paginatedThreads.insert(rootPostId)
            threadRootByPost[rootPostId] = page.root
            let existing = threadRepliesByPost[rootPostId] ?? []
            threadRepliesByPost[rootPostId] = Self.mergeOldestFirst(existing: existing, incoming: page.posts)
            threadNextCursorByPost[rootPostId] = page.next
        } catch is CancellationError {
            return
        } catch {
            guard generation == storeGeneration else { return }
            lastError = error.localizedDescription
        }
    }

    /// Loads a thread anchored around a permalinked reply (`?from=<postId>`) so deep links
    /// can render and highlight the target post regardless of age.
    public func loadThreadAroundPost(channelId: String, rootId: String, postId: String) async {
        guard let httpClient else { return }
        let generation = storeGeneration
        loadingThreads.insert(rootId)
        defer {
            if generation == storeGeneration {
                loadingThreads.remove(rootId)
            }
        }

        do {
            let page = try await httpClient.fetchThread(
                postId: rootId,
                from: postId,
                limit: Self.defaultPageLimit
            )
            guard generation == storeGeneration else { return }

            threadRootByPost[rootId] = page.root
            let existing = threadRepliesByPost[rootId] ?? []
            threadRepliesByPost[rootId] = Self.mergeOldestFirst(existing: existing, incoming: page.posts)
            if threadNextCursorByPost[rootId] == nil {
                threadNextCursorByPost[rootId] = page.next
            }
            threadRefreshErrors[rootId] = nil
        } catch is CancellationError {
            return
        } catch {
            guard generation == storeGeneration else { return }
            threadRefreshErrors[rootId] = error.localizedDescription
            lastError = error.localizedDescription
        }
    }

    // Pattern: one-store-one-index (docs/patterns.md#one-store-one-index)
    // Both scopes read the same pages. UUIDv7 ord, not the root's date, orders recent activity.
    public func followedThreads(in scopes: [ThreadScope], includeHidden: Bool = false) -> [FollowedThread] {
        scopes.flatMap { followedPages[$0]?.threads ?? [] }
            .filter { includeHidden || !isThreadHidden($0) }
            .sorted { lhs, rhs in
                if lhs.needsOwnerReply != rhs.needsOwnerReply { return lhs.needsOwnerReply }
                if lhs.isUnread != rhs.isUnread { return lhs.isUnread }
                let a = lhs.latestActivityOrd
                let b = rhs.latestActivityOrd
                return a == b ? lhs.root.id > rhs.root.id : a > b
            }
    }

    /// Followed threads in `scopes` currently hidden by the user, newest activity first.
    public func hiddenFollowedThreads(in scopes: [ThreadScope]) -> [FollowedThread] {
        scopes.flatMap { followedPages[$0]?.threads ?? [] }
            .filter { isThreadHidden($0) }
            .sorted { lhs, rhs in
                let a = lhs.latestActivityOrd
                let b = rhs.latestActivityOrd
                return a == b ? lhs.root.id > rhs.root.id : a > b
            }
    }

    public func loadFollowedThreads(scopes: [ThreadScope], loadMore: Bool = false) async {
        // Keep at most four requests in flight even for a large roster. Publish each page as it arrives.
        await withTaskGroup(of: Void.self) { group in
            for (index, scope) in scopes.enumerated() {
                if index >= 4 { await group.next() }
                guard !Task.isCancelled else { break }
                group.addTask { await self.loadFollowedThreads(scope, loadMore: loadMore) }
            }
        }
    }

    public func loadFollowedThreads(_ scope: ThreadScope, loadMore: Bool = false) async {
        guard let httpClient, !Task.isCancelled else { return }
        let request = UUID()
        followedRequests[scope] = request
        let loaded = followedPages[scope]?.threads.count ?? 0
        let limit = min(200, max(Self.defaultFollowedThreadsLimit, loadMore ? loaded * 2 : loaded))
        do {
            let page = try await httpClient.fetchFollowedThreads(scope, limit: limit)
            guard followedRequests[scope] == request, !Task.isCancelled else { return }
            followedPages[scope] = page
            followedErrors[scope] = nil
            pruneReactivatedHiddenThreads(against: page.threads)
        } catch {
            guard followedRequests[scope] == request, !Task.isCancelled else { return }
            if scope == .all, case BuddiesHTTPError.notFound = error {
                // A pre-upgrade server has only project routes. The view switches its task
                // to those keys; network and auth errors must never trigger fan-out.
                needsProjectFanout = true
                followedErrors[scope] = nil
                return
            }
            followedErrors[scope] = error.localizedDescription
        }
    }

    public func loadReplyingRoots() async {
        guard let httpClient, supportsResponding else { return }
        let request = UUID()
        respondingRequest = request
        do {
            let entries = try await httpClient.fetchResponding()
            guard request == respondingRequest, !Task.isCancelled else { return }
            // A stalled provider is still classified as replying by the transport. Preserve the
            // server's silence notice so a stale turn never earns a green live indicator.
            let running = entries.filter { $0.state == .replying }
            replyingRoots = Set(running.filter { $0.silence == nil }.map(\.threadRootId))
            silentMinutes = Dictionary(running.compactMap { entry in
                entry.silence.map { (entry.threadRootId, $0.minutes) }
            }, uniquingKeysWith: max)
        } catch {
            guard request == respondingRequest, !Task.isCancelled else { return }
            replyingRoots = []
            silentMinutes = [:]
            if case BuddiesHTTPError.notFound = error { supportsResponding = false }
            else { lastError = error.localizedDescription }
        }
    }

    public func loadResponding(channelId: String) async {
        guard let httpClient else { return }
        let generation = storeGeneration
        do {
            let entries = try await httpClient.fetchResponding(channelId: channelId)
            guard generation == storeGeneration else { return }
            responsesByChannel[channelId] = entries
        } catch is CancellationError {
            return
        } catch {
            guard generation == storeGeneration else { return }
            lastError = error.localizedDescription
        }
    }

    public func loadSeats(rootId: String) async {
        if case .loading = seats(for: rootId) { return }
        guard let httpClient else {
            seatsByRoot[rootId] = .failed(ChannelsStoreError.notConnected.localizedDescription)
            return
        }
        let generation = storeGeneration
        seatsByRoot[rootId] = .loading
        let next: ThreadSeatsState
        do {
            switch try await httpClient.fetchThreadSeats(roots: [rootId])[rootId] {
            case .seats(let seats): next = .loaded(seats)
            case .failed(let message): next = .failed(message)
            case .unknown(let kind): next = .failed("Unknown seats answer: \(kind)")
            case nil: next = .failed("No seats were returned")
            }
        } catch {
            next = .failed(error.localizedDescription)
        }
        guard generation == storeGeneration else { return }
        seatsByRoot[rootId] = next
    }

    // MARK: - Media Framing

    private nonisolated static let imageExtensions: Set<String> = [".png", ".jpg", ".jpeg", ".gif", ".webp"]
    private nonisolated static let videoExtensions: Set<String> = [".mp4", ".webm", ".mov"]

    /// Formats an uploaded file as Markdown matching web `mediaMarkdown`
    /// (`client/src/components/buddies/channel-text.ts`): images and videos render with `![name](path)`,
    /// other files as `[name](path)`, and targets containing spaces, parens, or angle brackets are `<...>` wrapped.
    public nonisolated static func mediaMarkdown(
        originalName: String,
        absolutePath: String,
        mimeType: String? = nil
    ) -> String {
        let lowerMime = mimeType?.lowercased() ?? ""
        let pathOnly = absolutePath.split(whereSeparator: { $0 == "?" || $0 == "#" }).first.map(String.init) ?? absolutePath
        let lowerPath = pathOnly.lowercased()
        let ext: String
        if let dot = lowerPath.lastIndex(of: ".") {
            ext = String(lowerPath[dot...])
        } else {
            ext = ""
        }
        let preview = imageExtensions.contains(ext)
            || videoExtensions.contains(ext)
            || lowerMime.hasPrefix("image/")
            || lowerMime.hasPrefix("video/")

        let strippedName: String
        if preview, let dot = originalName.lastIndex(of: "."), dot < originalName.endIndex {
            strippedName = String(originalName[..<dot])
        } else {
            strippedName = originalName
        }
        let label = strippedName
            .replacingOccurrences(of: "[", with: "")
            .replacingOccurrences(of: "]", with: "")

        let needsAngles = absolutePath.contains(where: { $0.isWhitespace || $0 == "(" || $0 == ")" || $0 == "<" || $0 == ">" })
        let target: String
        if needsAngles {
            let escaped = absolutePath
                .replacingOccurrences(of: "<", with: "%3C")
                .replacingOccurrences(of: ">", with: "%3E")
            target = "<\(escaped)>"
        } else {
            target = absolutePath
        }
        return "\(preview ? "!" : "")[\(label)](\(target))"
    }

    // MARK: - Mutations

    /// Uploads any attachments first, appends markdown image/file links to `body`, submits with a
    /// stable UUID idempotency `key`, and immediately inserts the returned ``Post`` into state.
    @discardableResult
    public func sendPost(
        channelId: String,
        body: String,
        replyToId: String? = nil,
        kind: PostKind = .inform,
        attachments: [MediaAttachmentUpload] = [],
        mentionConfigs: [OwnerPostMentionConfig] = [],
        answers: String? = nil
    ) async throws -> Post {
        guard let httpClient else {
            let error = ChannelsStoreError.notConnected
            lastError = error.localizedDescription
            throw error
        }

        let generation = storeGeneration
        let idempotencyKey = UUID().uuidString

        let composedBody = try await httpClient.attach(attachments, to: body, in: .channel(channelId))

        do {
            let post = try await httpClient.createPost(
                channelId: channelId,
                body: composedBody,
                replyToId: replyToId,
                kind: kind,
                mentionConfigs: mentionConfigs,
                answers: answers,
                key: idempotencyKey
            )
            if generation == storeGeneration {
                insertCreatedPost(post, channelId: channelId, replyToId: replyToId)
                // A post with mentions can open or move seats; the next mention reads them again.
                if let replyToId { seatsByRoot[replyToId] = nil }
            }
            return post
        } catch {
            if generation == storeGeneration {
                lastError = error.localizedDescription
            }
            throw error
        }
    }

    /// Inserts an optimistic `.sending` outbox entry, uploads and posts in the background, and
    /// drops the entry on success or marks it `.failed` with Retry/Dismiss.
    @discardableResult
    public func sendChannelMessage(
        channelId: String,
        body: String,
        kind: PostKind? = nil,
        answers: String? = nil,
        attachments: [MediaAttachmentUpload] = [],
        mentionConfigs: [OwnerPostMentionConfig] = []
    ) async -> Post? {
        let entry = OutboxEntry(
            channelId: channelId,
            rootId: nil,
            body: body,
            kind: kind ?? .inform,
            answers: answers,
            attachments: attachments,
            mentionConfigs: mentionConfigs,
            status: .sending
        )
        outboxEntries.append(entry)
        return await deliverOutboxEntry(entry)
    }

    /// Inserts an optimistic `.sending` outbox entry in a thread, uploads and posts in the
    /// background, and drops the entry on success or marks it `.failed` with Retry/Dismiss.
    @discardableResult
    public func sendThreadReply(
        channelId: String,
        rootId: String,
        body: String,
        kind: PostKind? = nil,
        answers: String? = nil,
        attachments: [MediaAttachmentUpload] = [],
        mentionConfigs: [OwnerPostMentionConfig] = []
    ) async -> Post? {
        let entry = OutboxEntry(
            channelId: channelId,
            rootId: rootId,
            body: body,
            kind: kind ?? .inform,
            answers: answers,
            attachments: attachments,
            mentionConfigs: mentionConfigs,
            status: .sending
        )
        outboxEntries.append(entry)
        return await deliverOutboxEntry(entry)
    }

    /// Retries a failed optimistic outbox entry using its original idempotency key.
    @discardableResult
    public func retryOutboxEntry(id: String) async -> Post? {
        guard let index = outboxEntries.firstIndex(where: { $0.id == id }) else { return nil }
        outboxEntries[index].status = .sending
        let entry = outboxEntries[index]
        return await deliverOutboxEntry(entry)
    }

    /// Dismisses an outbox entry (typically after a failed send).
    public func dismissOutboxEntry(id: String) {
        outboxEntries.removeAll { $0.id == id }
    }

    private func deliverOutboxEntry(_ entry: OutboxEntry) async -> Post? {
        guard let httpClient else {
            let error = ChannelsStoreError.notConnected
            lastError = error.localizedDescription
            updateOutboxStatus(id: entry.id, status: .failed(error.localizedDescription))
            return nil
        }

        let generation = storeGeneration
        do {
            let composedBody = try await httpClient.attach(
                entry.attachments,
                to: entry.body,
                in: .channel(entry.channelId)
            )
            let post = try await httpClient.createPost(
                channelId: entry.channelId,
                body: composedBody,
                replyToId: entry.rootId,
                kind: entry.kind,
                mentionConfigs: entry.mentionConfigs,
                answers: entry.answers,
                key: entry.id
            )
            guard generation == storeGeneration else { return nil }
            insertCreatedPost(post, channelId: entry.channelId, replyToId: entry.rootId)
            if let rootId = entry.rootId {
                seatsByRoot[rootId] = nil
            }
            outboxEntries.removeAll { $0.id == entry.id }
            return post
        } catch {
            guard generation == storeGeneration else { return nil }
            let message = error.localizedDescription
            lastError = message
            updateOutboxStatus(id: entry.id, status: .failed(message))
            return nil
        }
    }

    private func updateOutboxStatus(id: String, status: OutboxStatus) {
        guard let index = outboxEntries.firstIndex(where: { $0.id == id }) else { return }
        outboxEntries[index].status = status
    }

    @discardableResult
    public func editPost(
        postId: String,
        channelId: String,
        body: String,
        baseRevision: Int
    ) async throws -> Post {
        guard let httpClient else {
            let error = ChannelsStoreError.notConnected
            lastError = error.localizedDescription
            throw error
        }

        let generation = storeGeneration
        do {
            let updated = try await httpClient.editPost(
                postId: postId,
                body: body,
                baseRevision: baseRevision,
                key: UUID().uuidString
            )
            if generation == storeGeneration {
                replacePostInState(updated, channelId: channelId)
            }
            return updated
        } catch {
            if generation == storeGeneration {
                lastError = error.localizedDescription
            }
            throw error
        }
    }

    public func toggleReaction(
        postId: String,
        channelId: String,
        emoji: String,
        currentlyActive: Bool
    ) async {
        try? await toggleReactionOrThrow(
            postId: postId,
            channelId: channelId,
            emoji: emoji,
            currentlyActive: currentlyActive
        )
    }

    public func toggleReactionOrThrow(
        postId: String,
        channelId: String,
        emoji: String,
        currentlyActive: Bool
    ) async throws {
        guard let httpClient else {
            let error = ChannelsStoreError.notConnected
            lastError = error.localizedDescription
            throw error
        }
        let generation = storeGeneration
        do {
            let updated = try await httpClient.react(
                postId: postId,
                emoji: emoji,
                active: !currentlyActive,
                key: UUID().uuidString
            )
            guard generation == storeGeneration else { return }
            replacePostInState(updated, channelId: channelId)
        } catch is CancellationError {
            return
        } catch {
            guard generation == storeGeneration else { throw error }
            lastError = error.localizedDescription
            throw error
        }
    }

    public func retryReply(
        postId: String,
        channelId: String,
        config: ConversationConfig = .defaultConfig()
    ) async {
        try? await retryReplyOrThrow(postId: postId, channelId: channelId, config: config)
    }

    public func retryReplyOrThrow(
        postId: String,
        channelId: String,
        config: ConversationConfig
    ) async throws {
        guard let httpClient else {
            let error = ChannelsStoreError.notConnected
            lastError = error.localizedDescription
            throw error
        }
        let generation = storeGeneration
        do {
            let result = try await httpClient.retryReply(
                postId: postId,
                config: config,
                key: UUID().uuidString
            )
            guard generation == storeGeneration else { return }
            switch result {
            case let .rejected(_, reason):
                lastError = reason
                throw ChannelsStoreError.retryRejected(reason)
            case .started:
                await loadResponding(channelId: channelId)
            case let .unknown(status):
                let reason = "Unexpected retry response: \(status)"
                lastError = reason
                throw ChannelsStoreError.retryRejected(reason)
            }
        } catch is CancellationError {
            return
        } catch {
            if generation == storeGeneration {
                lastError = error.localizedDescription
            }
            throw error
        }
    }

    @discardableResult
    public func createChannel(
        workspaceId: String,
        name: String,
        purpose: String
    ) async throws -> Channel {
        guard let httpClient else {
            let error = ChannelsStoreError.notConnected
            lastError = error.localizedDescription
            throw error
        }

        let generation = storeGeneration
        do {
            let channel = try await httpClient.createChannel(
                workspaceId: workspaceId,
                name: name,
                purpose: purpose,
                key: UUID().uuidString
            )
            if generation == storeGeneration {
                var list = channelsByWorkspace[workspaceId] ?? []
                if let index = list.firstIndex(where: { $0.id == channel.id }) {
                    list[index] = channel
                } else {
                    list.append(channel)
                }
                channelsByWorkspace[workspaceId] = list
            }
            return channel
        } catch {
            if generation == storeGeneration {
                lastError = error.localizedDescription
            }
            throw error
        }
    }

    public func openBuddyDirect(buddyId: String) async throws -> DirectOpenResponse {
        guard let httpClient else {
            let error = ChannelsStoreError.notConnected
            lastError = error.localizedDescription
            throw error
        }
        do {
            return try await httpClient.openBuddyDirect(buddyId: buddyId)
        } catch {
            lastError = error.localizedDescription
            throw error
        }
    }

    @discardableResult
    public func markChannelRead(channelId: String, postId: String) async -> Bool {
        guard let httpClient else { return false }
        let generation = storeGeneration
        do {
            let result = try await httpClient.markChannelRead(channelId: channelId, postId: postId)
            return generation == storeGeneration && result.ok
        } catch is CancellationError {
            return false
        } catch {
            if generation == storeGeneration {
                lastError = error.localizedDescription
            }
            return false
        }
    }

    /// Coalesces thread read marks within a 50ms window and sends one batched
    /// `markThreadsRead` request. A thread marked twice keeps the later `postId`.
    public func markThreadRead(rootId: String, postId: String) async -> Bool {
        guard httpClient != nil else { return false }
        let generation = storeGeneration
        return await withCheckedContinuation { continuation in
            var entry = pendingThreadReads[rootId] ?? PendingThreadRead(postId: postId, waiters: [])
            entry.postId = postId
            entry.waiters.append(continuation)
            pendingThreadReads[rootId] = entry

            guard readBatchTask == nil else { return }
            readBatchTask = Task { [weak self] in
                do {
                    try await Task.sleep(for: Self.readBatchDebounce)
                } catch {
                    await self?.cancelPendingThreadReads(expectedGeneration: generation)
                    return
                }
                await self?.flushThreadReads(generation: generation)
            }
        }
    }

    private struct PendingThreadRead {
        var postId: String
        var waiters: [CheckedContinuation<Bool, Never>]
    }

    private func cancelPendingThreadReads(expectedGeneration: UInt64? = nil) {
        if let expectedGeneration, expectedGeneration != storeGeneration { return }
        readBatchTask = nil
        let batch = pendingThreadReads
        pendingThreadReads.removeAll()
        for entry in batch.values {
            for waiter in entry.waiters {
                waiter.resume(returning: false)
            }
        }
    }

    private func flushThreadReads(generation: UInt64) async {
        readBatchTask = nil
        let batch = pendingThreadReads
        pendingThreadReads.removeAll()
        guard !batch.isEmpty else { return }

        guard let httpClient, generation == storeGeneration else {
            for entry in batch.values {
                for waiter in entry.waiters {
                    waiter.resume(returning: false)
                }
            }
            return
        }

        let ordered = batch.map { (rootId: $0.key, postId: $0.value.postId, waiters: $0.value.waiters) }
        var offset = 0
        while offset < ordered.count {
            let end = min(offset + Self.readBatchMaxItems, ordered.count)
            let chunk = ordered[offset..<end]
            offset = end

            let reads = chunk.map { (rootId: $0.rootId, postId: $0.postId) }
            let ok: Bool
            do {
                let result = try await httpClient.markThreadsRead(reads)
                ok = generation == storeGeneration && result.ok
                if ok {
                    for item in chunk {
                        updateReadTail(rootId: item.rootId, postId: item.postId)
                    }
                }
            } catch {
                ok = false
                if generation == storeGeneration, !Task.isCancelled {
                    lastError = error.localizedDescription
                }
            }
            for item in chunk {
                for waiter in item.waiters {
                    waiter.resume(returning: ok)
                }
            }
        }
    }

    // Never clear a newer reply that arrived while the read mark or send was in flight.
    private func updateReadTail(rootId: String, postId: String, sent: Post? = nil) {
        for (scope, page) in followedPages {
            guard let index = page.threads.firstIndex(where: { $0.root.id == rootId }) else { continue }
            var row = page.threads[index]
            if let sent, sent.ord > (row.latestReply?.ord ?? row.root.ord) {
                row.replies += 1
                let posts = [row.latestReply, sent].compactMap { $0 }
                row.tail = .caughtUp(hidden: row.replies - posts.count, posts: posts)
            } else if case .unread(_, let posts) = row.tail, posts.last?.id == postId {
                let visible = Array(posts.suffix(2))
                row.tail = .caughtUp(hidden: row.replies - visible.count, posts: visible)
            } else {
                continue
            }
            row.unread = 0
            followedPages[scope]?.threads[index] = row
            followedRequests[scope] = nil
        }
    }

    // MARK: - WebSocket Invalidations

    /// Schedules debounced refreshes for currently loaded channels and threads affected by a ``BuddyFrame``.
    public func handleBuddyFrame(_ frame: BuddyFrame) async {
        switch frame {
        case .buddyArchived:
            // Handled by AppConnectionStore / ConversationsStore.
            return
        case .buddiesChanged:
            scheduleBuddiesChangedInvalidation()
        case let .channelChanged(channelId, threads):
            scheduleChannelInvalidation(channelId: channelId, threads: threads)
            scheduleInboxRefresh()
        }
    }

    public func clearAll() {
        storeGeneration &+= 1
        for task in channelDebounceTasks.values {
            task.cancel()
        }
        channelDebounceTasks.removeAll()
        pendingChannelInvalidations.removeAll()
        buddiesChangedDebounceTask?.cancel()
        buddiesChangedDebounceTask = nil
        readBatchTask?.cancel()
        cancelPendingThreadReads()

        channelsByWorkspace.removeAll()
        postsByChannel.removeAll()
        nextCursorByChannel.removeAll()
        paginatedChannels.removeAll()
        threadStatsByChannel.removeAll()
        threadRootByPost.removeAll()
        threadRepliesByPost.removeAll()
        threadNextCursorByPost.removeAll()
        paginatedThreads.removeAll()
        seatsByRoot.removeAll()
        outboxEntries.removeAll()
        arrivalLastReadOrdByChannel.removeAll()
        inboxRefresh?.cancel()
        inboxRefresh = nil
        respondingRequest = nil
        replyingRoots.removeAll()
        silentMinutes.removeAll()
        needsProjectFanout = false
        followedPages.removeAll()
        followedErrors.removeAll()
        followedRequests.removeAll()
        responsesByChannel.removeAll()
        loadingChannels.removeAll()
        loadingThreads.removeAll()
        channelRefreshErrors.removeAll()
        threadRefreshErrors.removeAll()
        lastError = nil
    }

    // MARK: - Internal Debounce & Merge Helpers

    private struct PendingChannelInvalidation {
        var reloadAllThreads = false
        var threadIds: Set<String> = []
    }

    private func scheduleChannelInvalidation(channelId: String, threads: ChannelThreads) {
        var pending = pendingChannelInvalidations[channelId] ?? PendingChannelInvalidation()
        switch threads {
        case .all:
            pending.reloadAllThreads = true
        case let .ids(ids):
            pending.threadIds.formUnion(ids)
        }
        pendingChannelInvalidations[channelId] = pending

        channelDebounceTasks[channelId]?.cancel()
        let generation = storeGeneration
        channelDebounceTasks[channelId] = Task { [weak self] in
            do {
                try await Task.sleep(for: Self.invalidationDebounce)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.flushChannelInvalidation(channelId: channelId, generation: generation)
        }
    }

    private func flushChannelInvalidation(channelId: String, generation: UInt64) async {
        guard generation == storeGeneration else { return }
        channelDebounceTasks.removeValue(forKey: channelId)
        guard let pending = pendingChannelInvalidations.removeValue(forKey: channelId) else { return }

        // Read marks deliberately emit channel_changed with no root IDs. Refresh the affected
        // inbox even then, without reloading unrelated projects or any detail for a read mark.
        // Guard: followedThreadsAcrossProjects.
        if let scope = followedPages.first(where: { scope, page in
            guard case .project(let id) = scope else { return false }
            return page.threads.contains { $0.channel.id == channelId } ||
                channelsByWorkspace[id]?.contains { $0.id == channelId } == true
        })?.key {
            await loadFollowedThreads(scope)
            guard generation == storeGeneration else { return }
        }

        let channelIsLoaded = postsByChannel[channelId] != nil || responsesByChannel[channelId] != nil
        if channelIsLoaded {
            async let postsRefresh: Void = loadChannelPosts(channelId: channelId, refresh: true)
            async let respondingRefresh: Void = loadResponding(channelId: channelId)
            _ = await (postsRefresh, respondingRefresh)
        }

        let threadsToReload: [String]
        if pending.reloadAllThreads {
            threadsToReload = threadRootByPost.compactMap { rootId, root in
                root.channelId == channelId ? rootId : nil
            }
        } else {
            threadsToReload = pending.threadIds.filter {
                threadRootByPost[$0] != nil || threadRepliesByPost[$0] != nil
            }
        }

        for rootId in threadsToReload {
            await loadThread(rootPostId: rootId, refresh: true)
        }
    }

    // Pattern: debounced-change-feed (docs/patterns.md#debounced-change-feed)
    // Multiple channels changing in a burst invalidate just one global page.
    private func scheduleInboxRefresh() {
        guard inboxRefresh == nil, followedPages[.all] != nil || respondingRequest != nil else { return }
        inboxRefresh = Task { [weak self] in
            do { try await Task.sleep(for: Self.invalidationDebounce) } catch { return }
            guard let self else { return }
            self.inboxRefresh = nil
            if self.followedPages[.all] != nil { await self.loadFollowedThreads(.all) }
            if self.respondingRequest != nil { await self.loadReplyingRoots() }
        }
    }

    private func scheduleBuddiesChangedInvalidation() {
        buddiesChangedDebounceTask?.cancel()
        let generation = storeGeneration
        buddiesChangedDebounceTask = Task { [weak self] in
            do {
                try await Task.sleep(for: Self.invalidationDebounce)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.flushBuddiesChangedInvalidation(generation: generation)
        }
    }

    private func flushBuddiesChangedInvalidation(generation: UInt64) async {
        guard generation == storeGeneration else { return }
        buddiesChangedDebounceTask = nil

        if respondingRequest != nil { await loadReplyingRoots() }
        let loadedChannelIds = Array(postsByChannel.keys)

        for channelId in loadedChannelIds {
            await loadResponding(channelId: channelId)
        }
    }

    private func insertCreatedPost(_ post: Post, channelId: String, replyToId: String?) {
        let rootId = post.rootId ?? replyToId
        if let rootId {
            if let hiddenAtOrd = hiddenThreadOrds[rootId], post.ord > hiddenAtOrd {
                unhideThread(rootId: rootId)
            }
            var replies = threadRepliesByPost[rootId] ?? []
            replies = Self.mergeOldestFirst(existing: replies, incoming: [post])
            threadRepliesByPost[rootId] = replies

            updateReadTail(rootId: rootId, postId: post.id, sent: post)
            var stats = threadStatsByChannel[channelId] ?? [:]
            if var stat = stats[rootId] {
                // A WS refresh may already include the POST response, or even a newer reply.
                if post.ord > stat.lastReplyOrd {
                    stat.replies += 1
                    stat.lastReplyAt = post.createdAt
                    stat.lastReplyOrd = post.ord
                    stat.lastReplyAuthor = post.author
                    stats[rootId] = stat
                }
            } else {
                stats[rootId] = ThreadStat(
                    rootId: rootId,
                    replies: replies.count,
                    lastReplyAt: post.createdAt,
                    lastReplyOrd: post.ord,
                    lastReplyAuthor: post.author
                )
            }
            threadStatsByChannel[channelId] = stats

            if post.broadcast {
                let existing = postsByChannel[channelId] ?? []
                postsByChannel[channelId] = Self.mergeOldestFirst(existing: existing, incoming: [post])
            }
        } else {
            let existing = postsByChannel[channelId] ?? []
            postsByChannel[channelId] = Self.mergeOldestFirst(existing: existing, incoming: [post])
        }
    }

    private func replacePostInState(_ updated: Post, channelId: String) {
        if var channelPosts = postsByChannel[channelId],
           let index = channelPosts.firstIndex(where: { $0.id == updated.id }) {
            channelPosts[index] = updated
            postsByChannel[channelId] = channelPosts
        }
        if threadRootByPost[updated.id] != nil {
            threadRootByPost[updated.id] = updated
        }
        if let rootId = updated.rootId,
           var replies = threadRepliesByPost[rootId],
           let index = replies.firstIndex(where: { $0.id == updated.id }) {
            replies[index] = updated
            threadRepliesByPost[rootId] = replies
        }
    }

    private func mergeThreadStats(_ incoming: [ThreadStat], into channelId: String) {
        guard !incoming.isEmpty else { return }
        var map = threadStatsByChannel[channelId] ?? [:]
        for stat in incoming {
            map[stat.rootId] = stat
        }
        threadStatsByChannel[channelId] = map
    }

    /// Hides older `reply_failed` posts superseded by a later reply (failed or successful) from
    /// the same Buddy to the same `replyToId` (`channel-data.ts` `channelRows`).
    public static func withoutSupersededFailures(_ posts: [Post]) -> [Post] {
        // Pattern: fix-guards (docs/patterns.md#fix-guards)
        // Repeated delivery attempts left permanent failure posts beside a successful answer:
        // project one status per trigger/Buddy. Guard: supersededReplyFailures.
        var statuses: [String: Post] = [:]
        var superseded = Set<String>()
        for post in posts {
            guard case .buddy(let buddyId) = post.author, let replyToId = post.replyToId else {
                continue
            }
            let key = "\(replyToId):\(buddyId)"
            if let previous = statuses[key] {
                superseded.insert(previous.id)
            }
            if post.purpose == "reply_failed" {
                statuses[key] = post
            } else {
                statuses.removeValue(forKey: key)
            }
        }
        guard !superseded.isEmpty else { return posts }
        return posts.filter { !superseded.contains($0.id) }
    }

    private static func loadHiddenThreadOrds(from defaults: UserDefaults) -> [String: String] {
        guard let data = defaults.data(forKey: hiddenThreadsKey) else { return [:] }
        guard let decoded = try? JSONDecoder().decode([String: String].self, from: data) else {
            defaults.removeObject(forKey: hiddenThreadsKey)
            return [:]
        }
        return decoded
    }

    private func persistHiddenThreadOrds() {
        if hiddenThreadOrds.isEmpty {
            defaults.removeObject(forKey: Self.hiddenThreadsKey)
            return
        }
        if let data = try? JSONEncoder().encode(hiddenThreadOrds) {
            defaults.set(data, forKey: Self.hiddenThreadsKey)
        }
    }

    private func pruneReactivatedHiddenThreads(against threads: [FollowedThread]) {
        guard !hiddenThreadOrds.isEmpty else { return }
        var changed = false
        for thread in threads {
            if let hiddenAtOrd = hiddenThreadOrds[thread.root.id],
               thread.latestActivityOrd > hiddenAtOrd {
                hiddenThreadOrds.removeValue(forKey: thread.root.id)
                changed = true
            }
        }
        if changed {
            persistHiddenThreadOrds()
        }
    }

    private static func sortedOldestFirst(_ posts: [Post]) -> [Post] {
        mergeOldestFirst(existing: [], incoming: posts)
    }

    private static func mergeOldestFirst(existing: [Post], incoming: [Post]) -> [Post] {
        var byId: [String: Post] = [:]
        byId.reserveCapacity(existing.count + incoming.count)
        for post in existing {
            byId[post.id] = post
        }
        // Incoming wins on id collision so edits/reactions update existing rows.
        for post in incoming {
            byId[post.id] = post
        }
        return byId.values.sorted { lhs, rhs in
            if lhs.ord != rhs.ord {
                return lhs.ord < rhs.ord
            }
            return lhs.id < rhs.id
        }
    }
}

/// A thread's Buddy seats as a composer holds them (desktop `ThreadSeats`, channel-text.ts).
public enum ThreadSeatsState: Sendable, Equatable {
    /// Not read yet, or invalidated by a post in the thread.
    case idle
    case loading
    case loaded([ThreadSeat])
    case failed(String)
}
