import BuddiesWire
import Foundation
import Observation

/// Pending local file or image upload to attach to a channel or thread post.
public struct MediaAttachmentUpload: Sendable, Equatable {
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

/// Errors thrown by ``ChannelsStore`` mutation methods when preconditions are not met.
public enum ChannelsStoreError: Error, LocalizedError, Sendable, Equatable {
    case notConnected

    public var errorDescription: String? {
        switch self {
        case .notConnected:
            return "Not connected to a Buddies server."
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

    private var followedThreadsByWorkspace: [String: [FollowedThread]] = [:]
    private var responsesByChannel: [String: [ChannelResponse]] = [:]

    private var loadingChannels: Set<String> = []
    private var loadingThreads: Set<String> = []

    // Debounce bookkeeping (not read by views)
    @ObservationIgnored private var pendingChannelInvalidations: [String: PendingChannelInvalidation] = [:]
    @ObservationIgnored private var channelDebounceTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var buddiesChangedDebounceTask: Task<Void, Never>?

    public var lastError: String?

    public init() {}

    public func attach(httpClient: BuddiesHTTPClient?) {
        self.httpClient = httpClient
    }

    // MARK: - Getters

    public func channels(for workspaceId: String) -> [Channel] {
        channelsByWorkspace[workspaceId] ?? []
    }

    /// Returns channel posts sorted oldest-first and deduplicated by `id`.
    public func posts(for channelId: String) -> [Post] {
        postsByChannel[channelId] ?? []
    }

    public func threadStats(for channelId: String) -> [String: ThreadStat] {
        threadStatsByChannel[channelId] ?? [:]
    }

    public func threadRoot(for postId: String) -> Post? {
        threadRootByPost[postId]
    }

    /// Returns thread replies sorted oldest-first and deduplicated by `id`.
    public func threadReplies(for postId: String) -> [Post] {
        threadRepliesByPost[postId] ?? []
    }

    public func followedThreads(for workspaceId: String) -> [FollowedThread] {
        followedThreadsByWorkspace[workspaceId] ?? []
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
        } catch is CancellationError {
            return
        } catch {
            guard generation == storeGeneration else { return }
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
        } catch is CancellationError {
            return
        } catch {
            guard generation == storeGeneration else { return }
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
        } catch is CancellationError {
            return
        } catch {
            guard generation == storeGeneration else { return }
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

    public func loadFollowedThreads(workspaceId: String) async {
        guard let httpClient else { return }
        let generation = storeGeneration
        do {
            let result = try await httpClient.fetchFollowedThreads(
                workspaceId: workspaceId,
                limit: Self.defaultFollowedThreadsLimit
            )
            guard generation == storeGeneration else { return }
            followedThreadsByWorkspace[workspaceId] = result.threads
        } catch is CancellationError {
            return
        } catch {
            guard generation == storeGeneration else { return }
            lastError = error.localizedDescription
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

    // MARK: - Mutations

    /// Uploads any attachments first, appends markdown image/file links to `body`, submits with a
    /// stable UUID idempotency `key`, and immediately inserts the returned ``Post`` into state.
    @discardableResult
    public func sendPost(
        channelId: String,
        body: String,
        replyToId: String? = nil,
        kind: PostKind = .inform,
        attachments: [MediaAttachmentUpload] = []
    ) async throws -> Post {
        guard let httpClient else {
            let error = ChannelsStoreError.notConnected
            lastError = error.localizedDescription
            throw error
        }

        let generation = storeGeneration
        let idempotencyKey = UUID().uuidString

        var composedBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if !attachments.isEmpty {
            var markdownLinks: [String] = []
            for attachment in attachments {
                let uploaded = try await httpClient.uploadChannelMedia(
                    channelId: channelId,
                    filename: attachment.filename,
                    mimeType: attachment.mimeType,
                    data: attachment.data
                )
                for file in uploaded.files {
                    let safeName = file.originalName
                        .replacingOccurrences(of: "[", with: "(")
                        .replacingOccurrences(of: "]", with: ")")
                    let isImage = file.mimeType.lowercased().hasPrefix("image/")
                    markdownLinks.append(isImage ? "![\(safeName)](\(file.absolutePath))" : "[\(safeName)](\(file.absolutePath))")
                }
            }
            if !markdownLinks.isEmpty {
                let linksBlock = markdownLinks.joined(separator: "\n")
                composedBody = composedBody.isEmpty ? linksBlock : "\(composedBody)\n\n\(linksBlock)"
            }
        }

        do {
            let post = try await httpClient.createPost(
                channelId: channelId,
                body: composedBody,
                replyToId: replyToId,
                kind: kind,
                key: idempotencyKey
            )
            if generation == storeGeneration {
                insertCreatedPost(post, channelId: channelId, replyToId: replyToId)
            }
            return post
        } catch {
            if generation == storeGeneration {
                lastError = error.localizedDescription
            }
            throw error
        }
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
        guard let httpClient else { return }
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
            guard generation == storeGeneration else { return }
            lastError = error.localizedDescription
        }
    }

    public func retryReply(
        postId: String,
        channelId: String,
        config: ConversationConfig = .defaultConfig()
    ) async {
        guard let httpClient else { return }
        let generation = storeGeneration
        do {
            let result = try await httpClient.retryReply(
                postId: postId,
                config: config,
                key: UUID().uuidString
            )
            guard generation == storeGeneration else { return }
            if case let .rejected(_, reason) = result {
                lastError = reason
            } else {
                await loadResponding(channelId: channelId)
            }
        } catch is CancellationError {
            return
        } catch {
            guard generation == storeGeneration else { return }
            lastError = error.localizedDescription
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

    public func markChannelRead(channelId: String, postId: String) async {
        guard let httpClient else { return }
        do {
            try await httpClient.markChannelRead(channelId: channelId, postId: postId)
        } catch is CancellationError {
            return
        } catch {
            lastError = error.localizedDescription
        }
    }

    public func markThreadRead(rootId: String, postId: String) async {
        guard let httpClient else { return }
        do {
            try await httpClient.markThreadRead(rootId: rootId, postId: postId)
        } catch is CancellationError {
            return
        } catch {
            lastError = error.localizedDescription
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

        channelsByWorkspace.removeAll()
        postsByChannel.removeAll()
        nextCursorByChannel.removeAll()
        paginatedChannels.removeAll()
        threadStatsByChannel.removeAll()
        threadRootByPost.removeAll()
        threadRepliesByPost.removeAll()
        threadNextCursorByPost.removeAll()
        paginatedThreads.removeAll()
        followedThreadsByWorkspace.removeAll()
        responsesByChannel.removeAll()
        loadingChannels.removeAll()
        loadingThreads.removeAll()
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

        let loadedChannelIds = Array(postsByChannel.keys)
        let loadedWorkspaceIds = Array(followedThreadsByWorkspace.keys)

        for channelId in loadedChannelIds {
            await loadResponding(channelId: channelId)
        }
        for workspaceId in loadedWorkspaceIds {
            await loadFollowedThreads(workspaceId: workspaceId)
        }
    }

    private func insertCreatedPost(_ post: Post, channelId: String, replyToId: String?) {
        let rootId = post.rootId ?? replyToId
        if let rootId {
            var replies = threadRepliesByPost[rootId] ?? []
            replies = Self.mergeOldestFirst(existing: replies, incoming: [post])
            threadRepliesByPost[rootId] = replies

            var stats = threadStatsByChannel[channelId] ?? [:]
            if var stat = stats[rootId] {
                stat.replies += 1
                stat.lastReplyAt = post.createdAt
                stat.lastReplyOrd = post.ord
                stat.lastReplyAuthor = post.author
                stats[rootId] = stat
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
