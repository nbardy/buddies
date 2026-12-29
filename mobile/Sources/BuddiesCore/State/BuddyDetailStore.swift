import BuddiesWire
import Foundation
import Observation

/// `@MainActor` observable store driving the native Buddy Detail 10-tab screen,
/// Memory editor + 3-way conflict resolution, Schedules, Runs, Messages, Tasks, and Workers.
@MainActor
@Observable
public final class BuddyDetailStore {
    public let buddyId: String

    // Core detail
    public private(set) var detail: BuddyDetail?
    public private(set) var buddy: Buddy?
    public private(set) var tasks: [TaskSummary] = []
    public private(set) var fullTasks: [BuddyTask] = []
    public private(set) var runs: [BuddyRunRecord] = []
    public private(set) var schedules: [BuddyScheduleRecord] = []
    public private(set) var workers: [BuddyWorkerSummary] = []

    // Memory docs
    public private(set) var docsByKind: [DocKind: BuddyMemoryDoc] = [:]
    public private(set) var sharedDocs: [BuddyMemoryDoc] = []
    public private(set) var revisionsByDocId: [String: [BuddyDocRevision]] = [:]
    public private(set) var memoryReviews: BuddyMemoryReviewList?
    public var activeConflict: BuddyDocConflict?

    // Messages tab
    public private(set) var inbox: Inbox?
    public private(set) var directChannel: Channel?
    public private(set) var directPosts: [Post] = []

    // Loading & feedback states
    public private(set) var isLoading = false
    public private(set) var isRefreshing = false
    public private(set) var isPerformingAction = false
    public private(set) var isLoadingWorkers = false
    public private(set) var isLoadingMemory = false
    public private(set) var isLoadingMessages = false
    public private(set) var isWaking = false
    public var statusMessage: String?
    public var errorMessage: String?
    public private(set) var didArchive = false

    @ObservationIgnored private var httpClient: BuddiesHTTPClient?
    @ObservationIgnored private var generation: UInt64 = 0

    public init(buddyId: String) {
        self.buddyId = buddyId
    }

    public func attach(httpClient: BuddiesHTTPClient?) {
        if self.httpClient !== httpClient {
            generation &+= 1
            self.httpClient = httpClient
        }
    }

    // MARK: - Loaders

    public func loadAll(force: Bool = false) async {
        guard let httpClient else { return }
        if isLoading && !force { return }

        generation &+= 1
        let currentGen = generation
        let hadData = buddy != nil
        if hadData {
            isRefreshing = true
        } else {
            isLoading = true
        }
        errorMessage = nil

        defer {
            if generation == currentGen {
                isLoading = false
                isRefreshing = false
            }
        }

        do {
            let loaded = try await httpClient.fetchBuddy(id: buddyId)
            guard generation == currentGen else { return }
            applyDetail(loaded)
        } catch {
            guard generation == currentGen else { return }
            errorMessage = error.localizedDescription
        }
    }

    public func refreshRuns() async {
        guard let httpClient else { return }
        let currentGen = generation
        do {
            let fetched = try await httpClient.fetchBuddyRuns(buddyId: buddyId)
            guard generation == currentGen else { return }
            let taskTitles = Dictionary(uniqueKeysWithValues: tasks.map { ($0.id, $0.title) })
            runs = fetched.map { BuddyRunRecord(run: $0, taskTitle: $0.taskId.flatMap { taskTitles[$0] }) }
            rebuildScheduleLastRuns()
        } catch {
            guard generation == currentGen else { return }
            errorMessage = error.localizedDescription
        }
    }

    public func refreshTasks() async {
        guard let httpClient else { return }
        let currentGen = generation
        do {
            let fetched = try await httpClient.fetchBuddyTasks(buddyId: buddyId)
            guard generation == currentGen else { return }
            fullTasks = fetched
            tasks = fetched.map {
                TaskSummary(
                    id: $0.id,
                    workspaceId: $0.workspaceId,
                    ownerId: $0.ownerId,
                    parentId: $0.parentId,
                    title: $0.title,
                    status: $0.status,
                    paused: $0.paused,
                    nextAction: $0.nextAction,
                    blockedReason: $0.blockedReason,
                    position: $0.position,
                    pin: $0.pin,
                    revision: $0.revision,
                    createdAt: $0.createdAt,
                    updatedAt: $0.updatedAt
                )
            }
        } catch {
            guard generation == currentGen else { return }
            errorMessage = error.localizedDescription
        }
    }

    public func loadWorkers() async {
        guard let httpClient else { return }
        let currentGen = generation
        isLoadingWorkers = true
        defer {
            if generation == currentGen {
                isLoadingWorkers = false
            }
        }
        do {
            let sessionWorkers = try await httpClient.fetchBuddyWorkers(buddyId: buddyId)
            guard generation == currentGen else { return }
            workers = sessionWorkers
        } catch {
            guard generation == currentGen else { return }
            errorMessage = error.localizedDescription
        }
    }

    public func loadMemory() async {
        guard let httpClient else { return }
        let currentGen = generation
        isLoadingMemory = true
        defer {
            if generation == currentGen {
                isLoadingMemory = false
            }
        }

        async let soulReq = try? httpClient.fetchBuddyDoc(buddyId: buddyId, kind: .soul)
        async let workingReq = try? httpClient.fetchBuddyDoc(buddyId: buddyId, kind: .working)
        async let longTermReq = try? httpClient.fetchBuddyDoc(buddyId: buddyId, kind: .longTerm)
        async let sharedReq = try? httpClient.fetchAllBuddyDocs(buddyId: buddyId, kind: .shared)
        async let reviewsReq = try? httpClient.fetchBuddyMemoryReviews(buddyId: buddyId, limit: 15)

        let (soul, working, longTerm, shared, reviews) = await (soulReq, workingReq, longTermReq, sharedReq, reviewsReq)
        guard generation == currentGen else { return }

        docsByKind[.soul] = soul ?? .empty(kind: .soul)
        docsByKind[.working] = working ?? .empty(kind: .working)
        docsByKind[.longTerm] = longTerm ?? .empty(kind: .longTerm)
        if let shared {
            sharedDocs = shared
        }
        if let reviews {
            memoryReviews = reviews
        }
    }

    public func loadDoc(kind: DocKind) async {
        guard let httpClient else { return }
        let currentGen = generation
        do {
            let doc = try await httpClient.fetchBuddyDoc(buddyId: buddyId, kind: kind)
            guard generation == currentGen else { return }
            docsByKind[kind] = doc ?? .empty(kind: kind)
        } catch {
            guard generation == currentGen else { return }
            errorMessage = error.localizedDescription
        }
    }

    public func loadDocRevisions(docId: String) async {
        guard let httpClient, !docId.isEmpty else { return }
        let currentGen = generation
        do {
            let revs = try await httpClient.fetchDocRevisions(docId: docId)
            guard generation == currentGen else { return }
            revisionsByDocId[docId] = revs
        } catch {
            guard generation == currentGen else { return }
            errorMessage = error.localizedDescription
        }
    }

    public func loadMessages(workspaceId: String) async {
        guard let httpClient else { return }
        let currentGen = generation
        isLoadingMessages = true
        defer {
            if generation == currentGen {
                isLoadingMessages = false
            }
        }

        do {
            let loadedInbox = try await httpClient.fetchWorkspaceInbox(workspaceId: workspaceId)
            guard generation == currentGen else { return }
            inbox = loadedInbox

            let dm = loadedInbox.channels.first { unread in
                guard case .direct(let members) = unread.channel.kind else { return false }
                return members.count == 2
                    && members.contains(.owner)
                    && members.contains(.buddy(id: buddyId))
            }?.channel
            directChannel = dm

            if let dm {
                let page = try await httpClient.fetchChannelPosts(channelId: dm.id, limit: 50)
                guard generation == currentGen else { return }
                directPosts = page.posts
            } else {
                directPosts = []
            }
        } catch {
            guard generation == currentGen else { return }
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Hero Actions

    public func wake() async -> String? {
        guard let httpClient else { return nil }
        isWaking = true
        errorMessage = nil
        statusMessage = nil
        defer { isWaking = false }
        do {
            let res = try await httpClient.wakeBuddy(buddyId: buddyId)
            statusMessage = "\(buddy?.name ?? "Buddy") is catching up in your chat."
            await refreshRuns()
            return res.conversationId
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    public func startDirectConversation() async -> String? {
        guard let httpClient else { return nil }
        isPerformingAction = true
        errorMessage = nil
        defer { isPerformingAction = false }
        do {
            let res = try await httpClient.newBuddyDirectChat(buddyId: buddyId)
            return res.conversationId
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    public func openExistingDirectChat() async -> DirectOpenResponse? {
        guard let httpClient else { return nil }
        isPerformingAction = true
        errorMessage = nil
        defer { isPerformingAction = false }
        do {
            return try await httpClient.openBuddyDirect(buddyId: buddyId)
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    // MARK: - Work / Tasks Mutations

    @discardableResult
    public func createTask(title: String, doneCriteria: String, parentId: String? = nil) async -> BuddyTask? {
        guard let httpClient else { return nil }
        isPerformingAction = true
        errorMessage = nil
        defer { isPerformingAction = false }
        do {
            let created = try await httpClient.createTask(
                ownerId: buddyId,
                parentId: parentId,
                title: title,
                doneCriteria: doneCriteria
            )
            statusMessage = "Created task “\(created.title)”."
            await refreshTasks()
            return created
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    @discardableResult
    public func updateTask(
        id: String,
        baseRevision: Int,
        status: TaskStatus? = nil,
        paused: Bool? = nil,
        title: String? = nil
    ) async -> Bool {
        guard let httpClient else { return false }
        isPerformingAction = true
        errorMessage = nil
        defer { isPerformingAction = false }
        let changes = TaskChangesPayload(
            title: title,
            status: status,
            paused: paused
        )
        do {
            _ = try await httpClient.updateTask(id: id, baseRevision: baseRevision, changes: changes)
            await refreshTasks()
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    // MARK: - Messages Mutations

    @discardableResult
    public func sendDirectMessage(body: String, asRequest: Bool = false) async -> Bool {
        guard let httpClient, let workspaceId = buddy?.workspaceId else { return false }
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        isPerformingAction = true
        errorMessage = nil
        defer { isPerformingAction = false }
        do {
            let channelId: String
            if let existing = directChannel {
                channelId = existing.id
            } else {
                let opened = try await httpClient.openBuddyDirect(buddyId: buddyId)
                channelId = opened.channelId
            }
            _ = try await httpClient.createPost(
                channelId: channelId,
                body: trimmed,
                kind: asRequest ? .request : .inform
            )
            await loadMessages(workspaceId: workspaceId)
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    @discardableResult
    public func answerRequest(channelId: String, requestId: String, body: String) async -> Bool {
        guard let httpClient, let workspaceId = buddy?.workspaceId else { return false }
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        isPerformingAction = true
        errorMessage = nil
        defer { isPerformingAction = false }
        do {
            _ = try await httpClient.createPost(
                channelId: channelId,
                body: trimmed,
                answers: requestId
            )
            statusMessage = "Answer sent."
            await loadMessages(workspaceId: workspaceId)
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    @discardableResult
    public func postAsBuddy(channelId: String, purpose: String, body: String) async -> Bool {
        guard let httpClient, let workspaceId = buddy?.workspaceId else { return false }
        let trimmedBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPurpose = purpose.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBody.isEmpty, !trimmedPurpose.isEmpty else { return false }
        isPerformingAction = true
        errorMessage = nil
        defer { isPerformingAction = false }
        do {
            _ = try await httpClient.createPost(
                channelId: channelId,
                body: trimmedBody,
                purpose: trimmedPurpose,
                asBuddyId: buddyId
            )
            statusMessage = "Posted as \(buddy?.name ?? "Buddy")."
            await loadMessages(workspaceId: workspaceId)
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    // MARK: - Runs Mutations

    @discardableResult
    public func cancelRun(id: String) async -> Bool {
        guard let httpClient else { return false }
        isPerformingAction = true
        errorMessage = nil
        defer { isPerformingAction = false }
        do {
            let updated = try await httpClient.cancelRun(id: id)
            let taskTitle = updated.taskId.flatMap { tid in tasks.first(where: { $0.id == tid })?.title }
            if let idx = runs.firstIndex(where: { $0.id == id }) {
                runs[idx] = BuddyRunRecord(run: updated, taskTitle: taskTitle)
            }
            statusMessage = "Cancellation requested."
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    // MARK: - Schedules Mutations

    @discardableResult
    public func createSchedule(input: BuddyScheduleInput) async -> Bool {
        guard let httpClient else { return false }
        isPerformingAction = true
        errorMessage = nil
        defer { isPerformingAction = false }
        do {
            let created = try await httpClient.createBuddySchedule(buddyId: buddyId, input: input)
            schedules.append(BuddyScheduleRecord(schedule: created))
            statusMessage = "Schedule “\(created.name)” created."
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    @discardableResult
    public func updateSchedule(scheduleId: String, input: BuddyScheduleInput) async -> Bool {
        guard let httpClient else { return false }
        isPerformingAction = true
        errorMessage = nil
        defer { isPerformingAction = false }
        do {
            let updated = try await httpClient.updateBuddySchedule(buddyId: buddyId, scheduleId: scheduleId, input: input)
            if let idx = schedules.firstIndex(where: { $0.id == scheduleId }) {
                schedules[idx] = BuddyScheduleRecord(schedule: updated, lastRunAt: schedules[idx].lastRunAt)
            }
            statusMessage = "Schedule “\(updated.name)” updated."
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    @discardableResult
    public func disableSchedule(_ schedule: BuddyScheduleRecord) async -> Bool {
        guard let httpClient else { return false }
        isPerformingAction = true
        errorMessage = nil
        defer { isPerformingAction = false }
        do {
            let updated = try await httpClient.disableBuddySchedule(buddyId: buddyId, schedule: schedule)
            if let idx = schedules.firstIndex(where: { $0.id == schedule.id }) {
                schedules[idx] = BuddyScheduleRecord(schedule: updated, lastRunAt: schedules[idx].lastRunAt)
            }
            statusMessage = "Schedule “\(updated.name)” disabled."
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    @discardableResult
    public func runScheduleNow(scheduleId: String) async -> Bool {
        guard let httpClient else { return false }
        isPerformingAction = true
        errorMessage = nil
        defer { isPerformingAction = false }
        do {
            _ = try await httpClient.runBuddyScheduleNow(buddyId: buddyId, scheduleId: scheduleId)
            statusMessage = "Schedule triggered."
            await refreshRuns()
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    // MARK: - Memory Mutations

    /// Saves a memory doc. Returns `true` on save, `false` on error or 409 conflict
    /// (in which case `activeConflict` is populated for 3-way resolution).
    @discardableResult
    public func saveDoc(
        doc: BuddyMemoryDoc,
        newContent: String,
        baseRevision: Int,
        baseContent: String,
        reason: String
    ) async -> Bool {
        guard let httpClient else { return false }
        let trimmedReason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        let scopeString: String
        let scopeId: String?
        let docName: String
        switch doc.scope {
        case .workspace(let wsId):
            scopeString = "workspace"
            scopeId = wsId
            docName = doc.slug
        case .buddy, .unknown, .none:
            scopeString = "buddy"
            scopeId = nil
            docName = doc.kind == .shared ? doc.slug : ""
        }

        let req = BuddyDocWriteRequest(
            scope: scopeString,
            scopeId: scopeId,
            name: docName,
            content: newContent,
            baseRevision: baseRevision,
            reason: trimmedReason.isEmpty ? "Updated from native app" : trimmedReason
        )

        isPerformingAction = true
        errorMessage = nil
        defer { isPerformingAction = false }

        do {
            let saved = try await httpClient.writeBuddyDoc(
                buddyId: buddyId,
                kind: doc.kind,
                request: req,
                baseContent: baseContent
            )
            if doc.kind == .shared {
                if let idx = sharedDocs.firstIndex(where: { $0.id == saved.id || $0.slug == saved.slug }) {
                    sharedDocs[idx] = saved
                } else {
                    sharedDocs.append(saved)
                }
            } else {
                docsByKind[doc.kind] = saved
            }
            activeConflict = nil
            statusMessage = "\(saved.title) saved as revision \(saved.revision)."
            return true
        } catch let conflict as BuddyDocConflict {
            activeConflict = conflict
            return false
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    public func clearConflict() {
        activeConflict = nil
    }

    @discardableResult
    public func refineMemory() async -> Bool {
        guard let httpClient else { return false }
        isPerformingAction = true
        errorMessage = nil
        defer { isPerformingAction = false }
        do {
            _ = try await httpClient.refineBuddyMemory(buddyId: buddyId)
            statusMessage = "Memory refine started."
            if let reviews = try? await httpClient.fetchBuddyMemoryReviews(buddyId: buddyId, limit: 15) {
                memoryReviews = reviews
            }
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    // MARK: - Settings & Archive

    @discardableResult
    public func saveSettings(_ request: BuddyPatchRequest) async -> Bool {
        guard let httpClient, request.hasChanges else { return false }
        isPerformingAction = true
        errorMessage = nil
        defer { isPerformingAction = false }
        do {
            let updated = try await httpClient.patchBuddy(id: buddyId, request: request)
            buddy = updated
            if let currentDetail = detail {
                detail = BuddyDetail(
                    buddy: updated,
                    tasks: currentDetail.tasks,
                    schedules: currentDetail.schedules,
                    runs: currentDetail.runs
                )
            }
            statusMessage = "Settings saved."
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    @discardableResult
    public func archive() async -> Bool {
        guard let httpClient else { return false }
        isPerformingAction = true
        errorMessage = nil
        defer { isPerformingAction = false }
        do {
            let archived = try await httpClient.archiveBuddy(id: buddyId)
            buddy = archived
            didArchive = true
            statusMessage = "\(archived.name) archived."
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    // MARK: - Helpers

    private func applyDetail(_ loaded: BuddyDetail) {
        detail = loaded
        buddy = loaded.buddy
        tasks = loaded.tasks
        let taskTitles = Dictionary(uniqueKeysWithValues: loaded.tasks.map { ($0.id, $0.title) })
        runs = loaded.runs.map { BuddyRunRecord(run: $0, taskTitle: $0.taskId.flatMap { taskTitles[$0] }) }
        schedules = loaded.schedules.filter { $0.archivedAt == nil }.map { BuddyScheduleRecord(schedule: $0) }
        rebuildScheduleLastRuns()
    }

    private func rebuildScheduleLastRuns() {
        var latestBySchedule: [String: String] = [:]
        for run in runs {
            guard case .chat(let turnId) = run.input, turnId.hasPrefix("schedule:") else { continue }
            let parts = turnId.split(separator: ":")
            guard parts.count >= 2 else { continue }
            let schedId = String(parts[1])
            let stamp = run.startedAt ?? run.endedAt ?? run.createdAt ?? ""
            if let existing = latestBySchedule[schedId], existing >= stamp { continue }
            latestBySchedule[schedId] = stamp
        }
        schedules = schedules.map { sched in
            var copy = sched
            copy.lastRunAt = latestBySchedule[sched.id] ?? sched.lastRunAt
            return copy
        }
    }
}
