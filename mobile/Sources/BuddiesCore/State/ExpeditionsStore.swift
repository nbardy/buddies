import BuddiesWire
import Foundation
import Observation

/// Store managing expedition lists, per-workspace attribution, detail caches, and owner actions
/// (`approve`, `decline`, `answer`, `pause`, `resume`) against `/api/expeditions`.
@MainActor
@Observable
public final class ExpeditionsStore {
    public private(set) var allExpeditions: [ExpeditionRow] = []
    public private(set) var byWorkspace: [String: [ExpeditionRow]] = [:]
    public private(set) var detailById: [String: ExpeditionView] = [:]
    public private(set) var isLoading: Bool = false
    public private(set) var loadingDetailIds: Set<String> = []
    public private(set) var mutatingIds: Set<String> = []
    public private(set) var lastError: String?
    public private(set) var actionError: String?
    public private(set) var detailErrors: [String: String] = [:]

    @ObservationIgnored private var httpClient: BuddiesHTTPClient?
    @ObservationIgnored private var knownWorkspaces: [WorkspaceRoster] = []
    @ObservationIgnored private var refreshGeneration: UInt64 = 0

    public init() {}

    public func attach(httpClient: BuddiesHTTPClient?) {
        self.httpClient = httpClient
    }

    public func clearAll() {
        refreshGeneration &+= 1
        allExpeditions = []
        byWorkspace = [:]
        detailById = [:]
        isLoading = false
        loadingDetailIds = []
        mutatingIds = []
        lastError = nil
        actionError = nil
        detailErrors = [:]
        knownWorkspaces = []
    }

    // MARK: - Derived State

    /// Expeditions currently executing or awaiting an owner answer mid-run, sorted by urgency.
    public var runningExpeditions: [ExpeditionRow] {
        allExpeditions.filter { row in
            let state = row.displayState
            return state == .running || state == .waiting
        }
    }

    /// Count of non-settled expeditions (proposed, running, waiting, paused, held, or unknown).
    public var activeCount: Int {
        allExpeditions.count { !Self.isSettled($0) }
    }

    /// Count of expeditions waiting for an owner decision (approval or pending question).
    public var needsAttentionCount: Int {
        allExpeditions.count { Self.needsAttention($0) }
    }

    /// Expeditions belonging to `workspaceId`. Uses `byWorkspace` when cached, otherwise
    /// resolves standalone `"local"` runs against `workspaces` by longest matching `rootPath`.
    public func expeditions(for workspaceId: String, workspaces: [WorkspaceRoster]? = nil) -> [ExpeditionRow] {
        if let cached = byWorkspace[workspaceId], workspaces == nil {
            return cached
        }
        let roster = workspaces ?? knownWorkspaces
        return allExpeditions.filter { row in
            Self.belongsToWorkspace(row, workspaceId: workspaceId, workspaces: roster)
        }
    }

    /// Human-readable project label for an expedition row in cross-project lists.
    public static func projectLabel(
        for row: ExpeditionRow,
        workspaces: [WorkspaceRoster] = []
    ) -> String {
        if let matched = resolveWorkspace(for: row, in: workspaces) {
            return matched.name
        }
        if let name = row.workspaceName, !name.isEmpty {
            return name
        }
        if let repo = row.mainRepo ?? row.repo, !repo.isEmpty {
            let base = URL(fileURLWithPath: repo).lastPathComponent
            if !base.isEmpty {
                return base
            }
        }
        return "Local"
    }

    nonisolated public static func isSettled(_ row: ExpeditionRow) -> Bool {
        switch row.displayState {
        case .done, .stopped, .declined:
            return true
        case .proposed, .running, .waiting, .paused, .held, .unknown:
            return false
        }
    }

    /// Polling interval for `ExpeditionDetailView`: `3s` while open/active, `10s` once terminal.
    nonisolated public static func detailPollInterval(for status: ExpeditionStatus) -> Duration {
        switch status {
        case .running, .proposed, .paused, .held, .unknown:
            return .seconds(3)
        case .met, .stopped, .declined:
            return .seconds(10)
        }
    }

    nonisolated public static func needsAttention(_ row: ExpeditionRow) -> Bool {
        switch row.displayState {
        case .proposed, .waiting:
            return true
        case .declined, .running, .paused, .held, .done, .stopped, .unknown:
            return false
        }
    }

    /// Step counts matching `expeditionStepCounts` in `client/src/components/buddies/expedition-data.ts`.
    nonisolated public static func stepProgress(for steps: [ExpeditionStep]) -> (completed: Int, running: Int, failed: Int, total: Int) {
        var running = 0
        var failed = 0
        var completed = 0
        for step in steps {
            switch step.state {
            case "running":
                running += 1
            case "queued":
                break
            case "failed", "errored":
                failed += 1
                completed += 1
            default:
                completed += 1
            }
        }
        return (completed: completed, running: running, failed: failed, total: steps.count)
    }

    nonisolated public static func formatUSD(_ amount: Double) -> String {
        if amount >= 1000 && amount.rounded() == amount {
            return "$" + Int(amount).formatted(.number.grouping(.automatic))
        }
        if amount >= 100 {
            return String(format: "$%.0f", amount)
        }
        return String(format: "$%.2f", amount)
    }

    nonisolated public static func sorted(_ rows: [ExpeditionRow]) -> [ExpeditionRow] {
        rows.sorted { lhs, rhs in
            let leftRank = stateRank(lhs.displayState)
            let rightRank = stateRank(rhs.displayState)
            if leftRank != rightRank {
                return leftRank < rightRank
            }
            return (lhs.updatedAt ?? lhs.at) > (rhs.updatedAt ?? rhs.at)
        }
    }

    // MARK: - Loading

    public func refreshAll(workspaces: [WorkspaceRoster] = []) async {
        guard let httpClient else { return }
        if !workspaces.isEmpty {
            knownWorkspaces = workspaces
        }
        refreshGeneration &+= 1
        let generation = refreshGeneration
        isLoading = true
        lastError = nil
        defer {
            if refreshGeneration == generation {
                isLoading = false
            }
        }

        do {
            let rows = try await httpClient.listExpeditions()
            guard refreshGeneration == generation, self.httpClient === httpClient else { return }
            applyAllRows(rows)
        } catch {
            guard refreshGeneration == generation, self.httpClient === httpClient else { return }
            lastError = error.localizedDescription
        }
    }

    public func refreshWorkspace(_ workspaceId: String, workspaces: [WorkspaceRoster] = []) async {
        guard let httpClient else { return }
        if !workspaces.isEmpty {
            knownWorkspaces = workspaces
        }
        isLoading = true
        lastError = nil
        defer { isLoading = false }

        do {
            let rows = try await httpClient.listExpeditions(workspaceId: workspaceId)
            guard self.httpClient === httpClient else { return }
            byWorkspace[workspaceId] = Self.sorted(rows)
            // Merge updated workspace rows into allExpeditions without dropping other projects.
            var mergedById = Dictionary(uniqueKeysWithValues: allExpeditions.map { ($0.id, $0) })
            for row in rows {
                mergedById[row.id] = row
            }
            allExpeditions = Self.sorted(Array(mergedById.values))
        } catch {
            guard self.httpClient === httpClient else { return }
            lastError = error.localizedDescription
        }
    }

    public func loadDetail(id: String) async {
        guard let httpClient else { return }
        loadingDetailIds.insert(id)
        detailErrors[id] = nil
        defer { loadingDetailIds.remove(id) }

        do {
            var view = try await httpClient.getExpedition(id: id)
            guard self.httpClient === httpClient else { return }
            if view.chat == nil, let cached = detailById[id]?.chat {
                view.chat = cached
            }
            detailById[id] = view
        } catch {
            guard self.httpClient === httpClient else { return }
            detailErrors[id] = error.localizedDescription
        }
    }

    // MARK: - Owner Actions

    @discardableResult
    public func approve(id: String, hash: String? = nil) async throws -> ExpeditionRow {
        guard let httpClient else {
            throw BuddiesHTTPError.badRequest("Not connected to a server.")
        }
        let resolvedHash = hash
            ?? detailById[id]?.proposal?.hash
            ?? allExpeditions.first(where: { $0.id == id })?.proposal?.hash
        guard let resolvedHash, !resolvedHash.isEmpty else {
            throw BuddiesHTTPError.badRequest("Missing proposal hash required to approve this expedition.")
        }

        mutatingIds.insert(id)
        defer { mutatingIds.remove(id) }

        let updated = try await httpClient.approveExpedition(id: id, hash: resolvedHash)
        upsertRow(updated)
        await loadDetail(id: id)
        return updated
    }

    @discardableResult
    public func decline(id: String, reason: String? = nil) async throws -> ExpeditionRow {
        guard let httpClient else {
            throw BuddiesHTTPError.badRequest("Not connected to a server.")
        }
        mutatingIds.insert(id)
        defer { mutatingIds.remove(id) }

        let updated = try await httpClient.declineExpedition(id: id, reason: reason)
        upsertRow(updated)
        await loadDetail(id: id)
        return updated
    }

    public func answer(id: String, key: String, value: ExpeditionAnswerValue) async throws {
        try await answer(id: id, answers: [key: value])
    }

    public func answer(id: String, answers: [String: ExpeditionAnswerValue]) async throws {
        guard let httpClient else {
            throw BuddiesHTTPError.badRequest("Not connected to a server.")
        }
        guard !answers.isEmpty else { return }
        mutatingIds.insert(id)
        defer { mutatingIds.remove(id) }

        let responses = try await httpClient.answerExpedition(id: id, answers: answers)
        let issues = responses.flatMap { $0.issues ?? [] }
        if !issues.isEmpty {
            throw BuddiesHTTPError.conflict(code: "answer_refused", message: issues.joined(separator: "\n"))
        }
        async let listRefresh: Void = refreshAll(workspaces: knownWorkspaces)
        async let detailRefresh: Void = loadDetail(id: id)
        _ = await (listRefresh, detailRefresh)
    }

    public func pause(id: String, why: String? = nil) async throws {
        guard let httpClient else {
            throw BuddiesHTTPError.badRequest("Not connected to a server.")
        }
        mutatingIds.insert(id)
        defer { mutatingIds.remove(id) }

        let response = try await httpClient.pauseExpedition(id: id, why: why)
        if let issues = response.issues, !issues.isEmpty {
            throw BuddiesHTTPError.conflict(code: "pause_failed", message: issues.joined(separator: "\n"))
        }
        async let listRefresh: Void = refreshAll(workspaces: knownWorkspaces)
        async let detailRefresh: Void = loadDetail(id: id)
        _ = await (listRefresh, detailRefresh)
    }

    public func resume(id: String, why: String? = nil) async throws {
        guard let httpClient else {
            throw BuddiesHTTPError.badRequest("Not connected to a server.")
        }
        mutatingIds.insert(id)
        defer { mutatingIds.remove(id) }

        let response = try await httpClient.resumeExpedition(id: id, why: why)
        if let issues = response.issues, !issues.isEmpty {
            throw BuddiesHTTPError.conflict(code: "resume_failed", message: issues.joined(separator: "\n"))
        }
        async let listRefresh: Void = refreshAll(workspaces: knownWorkspaces)
        async let detailRefresh: Void = loadDetail(id: id)
        _ = await (listRefresh, detailRefresh)
    }

    /// Opens or returns the persistent owner chat thread for an expedition, caching the
    /// returned `ExpeditionChatRef` onto loaded detail and list entries.
    public func openChat(id: String, buddyId: String? = nil) async -> ExpeditionChatRef? {
        guard let httpClient else {
            actionError = "Not connected to a server."
            return nil
        }
        mutatingIds.insert(id)
        actionError = nil
        defer { mutatingIds.remove(id) }

        do {
            let chat = try await httpClient.openExpeditionChat(id: id, buddyId: buddyId)
            guard self.httpClient === httpClient else { return nil }
            cacheChat(chat, for: id)
            return chat
        } catch {
            guard self.httpClient === httpClient else { return nil }
            actionError = error.localizedDescription
            return nil
        }
    }

    // MARK: - Internal Indexing

    private func cacheChat(_ chat: ExpeditionChatRef, for id: String) {
        if var view = detailById[id] {
            view.chat = chat
            detailById[id] = view
        }
        if let index = allExpeditions.firstIndex(where: { $0.id == id }) {
            var row = allExpeditions[index]
            row.chat = chat
            allExpeditions[index] = row
            var grouped = byWorkspace
            for (workspaceId, var rows) in grouped {
                if let rowIndex = rows.firstIndex(where: { $0.id == id }) {
                    rows[rowIndex].chat = chat
                    grouped[workspaceId] = rows
                }
            }
            byWorkspace = grouped
        }
    }

    private func applyAllRows(_ rows: [ExpeditionRow]) {
        let sorted = Self.sorted(rows)
        allExpeditions = sorted
        var grouped: [String: [ExpeditionRow]] = [:]
        for row in sorted {
            let targetWorkspaceId = Self.resolveWorkspace(for: row, in: knownWorkspaces)?.id ?? row.workspaceId
            grouped[targetWorkspaceId, default: []].append(row)
        }
        byWorkspace = grouped
    }

    private func upsertRow(_ row: ExpeditionRow) {
        var rows = allExpeditions
        if let index = rows.firstIndex(where: { $0.id == row.id }) {
            rows[index] = row
        } else {
            rows.append(row)
        }
        applyAllRows(rows)
    }

    nonisolated private static func stateRank(_ state: ExpeditionState) -> Int {
        switch state {
        case .waiting: 0
        case .proposed: 1
        case .running: 2
        case .held: 3
        case .paused: 4
        case .unknown: 5
        case .done: 6
        case .stopped: 7
        case .declined: 8
        }
    }

    private static func pathContains(_ rootPath: String, _ candidate: String?) -> Bool {
        guard let candidate, !candidate.isEmpty, !rootPath.isEmpty else { return false }
        let normalizedRoot = rootPath.hasSuffix("/") ? String(rootPath.dropLast()) : rootPath
        return candidate == normalizedRoot || candidate.hasPrefix(normalizedRoot + "/")
    }

    private static func resolveWorkspace(
        for row: ExpeditionRow,
        in workspaces: [WorkspaceRoster]
    ) -> WorkspaceRoster? {
        if row.workspaceId != "local" {
            return workspaces.first(where: { $0.id == row.workspaceId })
        }
        var best: WorkspaceRoster?
        for ws in workspaces where !ws.rootPath.isEmpty {
            if pathContains(ws.rootPath, row.repo) || pathContains(ws.rootPath, row.mainRepo) {
                if best == nil || ws.rootPath.count > best!.rootPath.count {
                    best = ws
                }
            }
        }
        return best
    }

    private static func belongsToWorkspace(
        _ row: ExpeditionRow,
        workspaceId: String,
        workspaces: [WorkspaceRoster]
    ) -> Bool {
        if row.workspaceId == workspaceId {
            return true
        }
        if row.workspaceId != "local" {
            return false
        }
        if !workspaces.isEmpty {
            return resolveWorkspace(for: row, in: workspaces)?.id == workspaceId
        }
        return false
    }
}
