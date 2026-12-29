import BuddiesWire
import Foundation
import Observation

/// Errors thrown by ``TasksStore`` mutation methods when preconditions are not met.
public enum TasksStoreError: Error, LocalizedError, Sendable, Equatable {
    case notConnected

    public var errorDescription: String? {
        switch self {
        case .notConnected:
            return "Not connected to a Buddies server."
        }
    }
}

/// `@MainActor` observable store for Buddy task details, cross-channel task posts,
/// subtask mutations, and task run cancellations.
///
/// Posts are stored deduplicated by `id` and sorted oldest-first by `(ord, id)` to match
/// `TaskPage.tsx` reading order. Generation guards discard stale responses after disconnect
/// or server profile switch.
@MainActor
@Observable
public final class TasksStore {
    private static let defaultPostsLimit = 50

    private var httpClient: BuddiesHTTPClient?
    @ObservationIgnored private var session: URLSession
    private var storeGeneration: UInt64 = 0

    private var detailById: [String: TaskDetailResponse] = [:]
    private var detailErrorById: [String: String] = [:]
    private var loadingTaskIds: Set<String> = []

    private var postsByTaskId: [String: [Post]] = [:]
    private var nextCursorByTaskId: [String: Cursor] = [:]
    private var paginatedTaskIds: Set<String> = []
    private var postsLoadedTaskIds: Set<String> = []
    private var postsErrorByTaskId: [String: String] = [:]
    private var loadingPostTaskIds: Set<String> = []

    public var lastError: String?

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func attach(httpClient: BuddiesHTTPClient?) {
        let changed = self.httpClient !== httpClient
        self.httpClient = httpClient
        if changed && httpClient == nil {
            reset()
        }
    }

    /// Rebinds to a new HTTP client, clearing cached task data when switching clients.
    public func sync(httpClient: BuddiesHTTPClient?) {
        if self.httpClient !== httpClient {
            storeGeneration &+= 1
            reset()
            self.httpClient = httpClient
        }
    }

    public func reset() {
        storeGeneration &+= 1
        detailById = [:]
        detailErrorById = [:]
        loadingTaskIds = []
        postsByTaskId = [:]
        nextCursorByTaskId = [:]
        paginatedTaskIds = []
        postsLoadedTaskIds = []
        postsErrorByTaskId = [:]
        loadingPostTaskIds = []
        lastError = nil
    }

    // MARK: - Getters

    public func detail(for taskId: String) -> TaskDetailResponse? {
        detailById[taskId]
    }

    public func detailError(for taskId: String) -> String? {
        detailErrorById[taskId]
    }

    public func isLoadingDetail(_ taskId: String) -> Bool {
        loadingTaskIds.contains(taskId)
    }

    /// Returns task discussion posts sorted oldest-first and deduplicated by `id`,
    /// or `nil` while the initial page has not yet loaded.
    public func posts(for taskId: String) -> [Post]? {
        if postsLoadedTaskIds.contains(taskId) {
            return postsByTaskId[taskId] ?? []
        }
        return nil
    }

    public func postsError(for taskId: String) -> String? {
        postsErrorByTaskId[taskId]
    }

    public func isLoadingPosts(_ taskId: String) -> Bool {
        loadingPostTaskIds.contains(taskId)
    }

    public func hasMorePosts(for taskId: String) -> Bool {
        nextCursorByTaskId[taskId] != nil
    }

    /// Best-effort title lookup across loaded task details and their direct children.
    public func knownTitle(for taskId: String) -> String? {
        if let direct = detailById[taskId] {
            return direct.task.title
        }
        for detail in detailById.values {
            if let child = detail.children.first(where: { $0.id == taskId }) {
                return child.title
            }
        }
        return nil
    }

    // MARK: - Reads

    public func loadTaskDetail(taskId: String, refresh: Bool = true) async {
        guard let httpClient else {
            detailErrorById[taskId] = TasksStoreError.notConnected.localizedDescription
            lastError = TasksStoreError.notConnected.localizedDescription
            return
        }
        if !refresh, detailById[taskId] != nil {
            return
        }
        let generation = storeGeneration
        loadingTaskIds.insert(taskId)
        defer {
            if generation == storeGeneration {
                loadingTaskIds.remove(taskId)
            }
        }

        do {
            let response = try await httpClient.fetchTaskDetail(id: taskId, session: session)
            guard generation == storeGeneration else { return }
            detailById[taskId] = response
            detailErrorById[taskId] = nil
        } catch is CancellationError {
            return
        } catch {
            guard generation == storeGeneration else { return }
            detailErrorById[taskId] = error.localizedDescription
            lastError = error.localizedDescription
        }
    }

    public func loadTaskPosts(taskId: String, refresh: Bool = true) async {
        guard let httpClient else {
            postsErrorByTaskId[taskId] = TasksStoreError.notConnected.localizedDescription
            lastError = TasksStoreError.notConnected.localizedDescription
            return
        }
        if !refresh, postsLoadedTaskIds.contains(taskId) {
            return
        }
        let generation = storeGeneration
        loadingPostTaskIds.insert(taskId)
        defer {
            if generation == storeGeneration {
                loadingPostTaskIds.remove(taskId)
            }
        }

        do {
            let page = try await httpClient.fetchTaskPosts(
                taskId: taskId,
                before: nil,
                limit: Self.defaultPostsLimit,
                session: session
            )
            guard generation == storeGeneration else { return }

            let freshOldestFirst = Self.sortedOldestFirst(page.posts)
            if paginatedTaskIds.contains(taskId),
               let existing = postsByTaskId[taskId],
               let oldestFreshOrd = freshOldestFirst.first?.ord {
                let olderKept = existing.filter { $0.ord < oldestFreshOrd }
                postsByTaskId[taskId] = Self.mergeOldestFirst(existing: olderKept, incoming: freshOldestFirst)
            } else {
                postsByTaskId[taskId] = freshOldestFirst
                nextCursorByTaskId[taskId] = page.next
            }
            postsLoadedTaskIds.insert(taskId)
            postsErrorByTaskId[taskId] = nil
        } catch is CancellationError {
            return
        } catch {
            guard generation == storeGeneration else { return }
            postsErrorByTaskId[taskId] = error.localizedDescription
            lastError = error.localizedDescription
        }
    }

    public func loadOlderTaskPosts(taskId: String) async {
        guard let httpClient else { return }
        guard !loadingPostTaskIds.contains(taskId) else { return }
        guard let cursor = nextCursorByTaskId[taskId] else { return }

        let generation = storeGeneration
        loadingPostTaskIds.insert(taskId)
        defer {
            if generation == storeGeneration {
                loadingPostTaskIds.remove(taskId)
            }
        }

        do {
            let page = try await httpClient.fetchTaskPosts(
                taskId: taskId,
                before: cursor.ord,
                limit: Self.defaultPostsLimit,
                session: session
            )
            guard generation == storeGeneration else { return }

            paginatedTaskIds.insert(taskId)
            let existing = postsByTaskId[taskId] ?? []
            postsByTaskId[taskId] = Self.mergeOldestFirst(existing: existing, incoming: page.posts)
            nextCursorByTaskId[taskId] = page.next
            postsLoadedTaskIds.insert(taskId)
            postsErrorByTaskId[taskId] = nil
        } catch is CancellationError {
            return
        } catch {
            guard generation == storeGeneration else { return }
            postsErrorByTaskId[taskId] = error.localizedDescription
            lastError = error.localizedDescription
        }
    }

    // MARK: - Mutations

    @discardableResult
    public func createTask(
        ownerId: String,
        parentId: String? = nil,
        title: String,
        doneCriteria: String
    ) async throws -> BuddyTask {
        guard let httpClient else {
            let error = TasksStoreError.notConnected
            lastError = error.localizedDescription
            throw error
        }
        let generation = storeGeneration
        do {
            let created = try await httpClient.createTask(
                ownerId: ownerId,
                parentId: parentId,
                title: title,
                doneCriteria: doneCriteria,
                session: session
            )
            if generation == storeGeneration, let parentId, var parentDetail = detailById[parentId] {
                if !parentDetail.children.contains(where: { $0.id == created.id }) {
                    parentDetail.children.append(created)
                    parentDetail.children.sort { ($0.position, $0.id) < ($1.position, $1.id) }
                    detailById[parentId] = parentDetail
                }
            }
            return created
        } catch {
            if generation == storeGeneration {
                lastError = error.localizedDescription
            }
            throw error
        }
    }

    @discardableResult
    public func updateTask(
        id: String,
        baseRevision: Int,
        changes: TaskChangesPayload
    ) async throws -> BuddyTask {
        guard let httpClient else {
            let error = TasksStoreError.notConnected
            lastError = error.localizedDescription
            throw error
        }
        let generation = storeGeneration
        do {
            let updated = try await httpClient.updateTask(
                id: id,
                baseRevision: baseRevision,
                changes: changes,
                session: session
            )
            if generation == storeGeneration {
                applyUpdatedTask(updated)
            }
            return updated
        } catch {
            if generation == storeGeneration {
                lastError = error.localizedDescription
            }
            throw error
        }
    }

    @discardableResult
    public func cancelRun(runId: String, taskId: String) async throws -> Run {
        guard let httpClient else {
            let error = TasksStoreError.notConnected
            lastError = error.localizedDescription
            throw error
        }
        let generation = storeGeneration
        do {
            let updatedRun = try await httpClient.cancelRun(id: runId, session: session)
            if generation == storeGeneration, var detail = detailById[taskId] {
                if let index = detail.runs.firstIndex(where: { $0.id == updatedRun.id }) {
                    detail.runs[index] = updatedRun
                    detailById[taskId] = detail
                }
            }
            return updatedRun
        } catch {
            if generation == storeGeneration {
                lastError = error.localizedDescription
            }
            throw error
        }
    }

    /// Inserts a newly created post into a task's discussion list immediately while refresh runs.
    public func recordCreatedPost(_ post: Post, forTaskId taskId: String) {
        let existing = postsByTaskId[taskId] ?? []
        postsByTaskId[taskId] = Self.mergeOldestFirst(existing: existing, incoming: [post])
        postsLoadedTaskIds.insert(taskId)
        if var detail = detailById[taskId], post.channelId == detail.channel.id {
            if !detail.comments.contains(where: { $0.id == post.id }) {
                detail.comments.insert(post, at: 0)
                detailById[taskId] = detail
            }
        }
    }

    /// Updates an edited or reacted post inside any loaded task discussion cache.
    public func replacePost(_ updated: Post, inTaskId taskId: String) {
        if let existing = postsByTaskId[taskId],
           let index = existing.firstIndex(where: { $0.id == updated.id }) {
            var next = existing
            next[index] = updated
            postsByTaskId[taskId] = next
        }
        if var detail = detailById[taskId],
           let index = detail.comments.firstIndex(where: { $0.id == updated.id }) {
            detail.comments[index] = updated
            detailById[taskId] = detail
        }
    }

    // MARK: - Helpers

    private func applyUpdatedTask(_ updated: BuddyTask) {
        if var detail = detailById[updated.id] {
            detail.task = updated
            detailById[updated.id] = detail
        }
        for (parentId, var detail) in detailById {
            if let index = detail.children.firstIndex(where: { $0.id == updated.id }) {
                detail.children[index] = updated
                detail.children.sort { ($0.position, $0.id) < ($1.position, $1.id) }
                detailById[parentId] = detail
            }
        }
    }

    public static func sortedOldestFirst(_ posts: [Post]) -> [Post] {
        var deduped: [String: Post] = [:]
        deduped.reserveCapacity(posts.count)
        for post in posts {
            deduped[post.id] = post
        }
        return deduped.values.sorted { lhs, rhs in
            if lhs.ord != rhs.ord {
                return lhs.ord < rhs.ord
            }
            return lhs.id < rhs.id
        }
    }

    public static func mergeOldestFirst(existing: [Post], incoming: [Post]) -> [Post] {
        var deduped: [String: Post] = [:]
        deduped.reserveCapacity(existing.count + incoming.count)
        for post in existing {
            deduped[post.id] = post
        }
        for post in incoming {
            deduped[post.id] = post
        }
        return deduped.values.sorted { lhs, rhs in
            if lhs.ord != rhs.ord {
                return lhs.ord < rhs.ord
            }
            return lhs.id < rhs.id
        }
    }
}
