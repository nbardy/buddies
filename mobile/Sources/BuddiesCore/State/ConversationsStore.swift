import BuddiesWire
import Foundation
import Observation

/// Errors thrown by ``ConversationsStore`` command methods.
public enum ConversationCommandError: Error, LocalizedError, Sendable, Equatable {
    case notConnected
    case rejected(code: String, message: String)
    case missingConversationState(conversationId: String)

    public var errorDescription: String? {
        switch self {
        case .notConnected:
            return "Not connected to the Buddies server."
        case let .rejected(_, message):
            return message.isEmpty ? "Command was rejected by the server." : message
        case let .missingConversationState(conversationId):
            return "Conversation config state is not loaded for \(conversationId)."
        }
    }
}

/// `@MainActor` observable store for conversation rows, loaded details, transcripts,
/// live streaming text, and WebSocket conversation commands.
///
/// Streaming text chunks are accumulated strictly in ``streamingText`` and NEVER mutate
/// ``messagesByConversation`` mid-stream (matching `AGENTS.md`). Text is committed into the
/// settled transcript only on `.message(.parts)` segment boundaries or `.messageComplete`.
@MainActor
@Observable
public final class ConversationsStore {
    private static let defaultRowsPageLimit = 50
    private static let defaultMessagesPageLimit = 80

    private var httpClient: BuddiesHTTPClient?
    private var wsClient: BuddiesWebSocketClient?
    private var messageTotals: [String: Int] = [:]
    private final class HistoryRead {
        var patches: [RowPatch] = []
        var liveTailChanged = false
        var invalidated = false
    }
    @ObservationIgnored private var historyReads: [String: HistoryRead] = [:]
    @ObservationIgnored private var refreshTasks: [String: Task<Void, Never>] = [:]
    private var storeGeneration: UInt64 = 0

    // Observable list state
    public private(set) var rows: [ConversationRow] = []
    public private(set) var rowById: [String: ConversationRow] = [:]
    public private(set) var totalRows: Int = 0
    public private(set) var hasMore: Bool = false
    public private(set) var nextCursor: RowCursor?
    public private(set) var isLoadingMore: Bool = false
    public private(set) var isHydratingServer: Bool = false

    // Observable per-conversation state
    public private(set) var historyErrors: [String: String] = [:]
    public private(set) var details: [String: ConversationDetail] = [:]
    public private(set) var messagesByConversation: [String: [ConversationMessage]] = [:]
    /// Live streaming delta text per conversation; never mutates `messagesByConversation` mid-stream.
    public private(set) var streamingText: [String: String] = [:]
    public private(set) var uploading: Set<String> = []
    public private(set) var inFlightCommands: Set<String> = []
    public var lastError: String?

    public init() {}

    public func attach(httpClient: BuddiesHTTPClient?, wsClient: BuddiesWebSocketClient?) {
        if self.httpClient !== httpClient { invalidateHistoryReads() }
        self.httpClient = httpClient
        self.wsClient = wsClient
    }

    private func invalidateHistoryReads() {
        historyReads.removeAll()
        for task in refreshTasks.values { task.cancel() }
        refreshTasks.removeAll()
    }

    // MARK: - Inbound WebSocket Frame Handling

    public func handleServerFrame(_ frame: ServerFrame) async {
        switch frame {
        case let .hello(payload):
            handleHello(payload)
        case let .rows(encoded):
            handleRows(encoded)
        case let .removed(ids):
            handleRemoved(ids)
        case let .ready(payload):
            handleReady(payload)
        case let .patch(id, patch):
            await handlePatch(id: id, patch: patch)
        case let .message(conversationId, role, body):
            historyReads[conversationId]?.liveTailChanged = true
            handleMessage(conversationId: conversationId, role: role, body: body)
        case let .chunk(conversationId, text):
            if messagesByConversation[conversationId] != nil { historyReads[conversationId]?.liveTailChanged = true }
            handleChunk(conversationId: conversationId, text: text)
        case let .messageComplete(conversationId, reason):
            historyReads[conversationId]?.liveTailChanged = true
            handleMessageComplete(conversationId: conversationId, reason: reason)
        case let .error(message):
            lastError = message
        case .ack, .buddy, .skew, .unknown:
            return
        }
    }

    // MARK: - REST Hydration & Pagination

    public func loadMoreRows() async {
        guard let httpClient else { return }
        guard !isLoadingMore, hasMore, let cursor = nextCursor else { return }

        let generation = storeGeneration
        isLoadingMore = true
        defer {
            if generation == storeGeneration {
                isLoadingMore = false
            }
        }

        do {
            let page = try await httpClient.fetchConversations(
                limit: Self.defaultRowsPageLimit,
                before: cursor
            )
            let decoded = try page.decodeRows()
            guard generation == storeGeneration else { return }

            upsertRows(decoded)
            totalRows = page.totalRows
            hasMore = page.hasMore
            nextCursor = page.nextCursor
        } catch is CancellationError {
            return
        } catch {
            guard generation == storeGeneration else { return }
            lastError = error.localizedDescription
        }
    }

    public func openConversation(id: String) async {
        await loadHistory(id: id, includeDetail: true)
    }

    public func refreshMessages(conversationId: String) async {
        // A messages-only refresh cannot replace an open and discard its detail.
        if let read = historyReads[conversationId] {
            read.invalidated = true
            return
        }
        // A successful messages-only read cannot repair a failed detail load.
        await loadHistory(id: conversationId, includeDetail: historyErrors[conversationId] != nil)
    }

    // Pattern: one-write-path (docs/patterns.md#one-write-path)
    // A failed open looked like an empty chat. A late GET could also erase a terminal
    // attempt received while history loaded. Guard: conversationHistoryRecovery.
    private func loadHistory(id: String, includeDetail: Bool) async {
        guard let httpClient else {
            historyErrors[id] = ConversationCommandError.notConnected.localizedDescription
            return
        }
        let read = HistoryRead()
        historyReads[id] = read
        defer {
            if historyReads[id] === read { historyReads[id] = nil }
        }
        do {
            async let messages = httpClient.fetchMessages(conversationId: id, tail: Self.defaultMessagesPageLimit)
            let detail: ConversationDetail? = includeDetail ? try await httpClient.fetchConversationDetail(id: id) : nil
            let page = try await messages
            guard historyReads[id] === read, !Task.isCancelled else { return }

            if var current = detail {
                for patch in read.patches {
                    current = patch.apply(to: current)
                    if let row = current.row { current.row = patch.apply(to: row) }
                }
                details[id] = current
                if let row = current.row { upsertRows([row]) }
            }
            // A burst of tools must not hold the initial screen in a loading loop.
            // Keep a live tail over a stale page and coalesce a single follow-up read.
            let initial = messagesByConversation[id] == nil
            if initial || (!read.invalidated && !read.liveTailChanged) {
                applyFetchedMessages(page, for: id)
            }
            historyErrors[id] = nil
            if read.invalidated || (initial && read.liveTailChanged) {
                historyReads[id] = nil
                scheduleMessageRefresh(conversationId: id)
            }
        } catch is CancellationError {
            return
        } catch {
            guard historyReads[id] === read, !Task.isCancelled else { return }
            historyErrors[id] = error.localizedDescription
        }
    }

    // MARK: - Outbound WebSocket Commands

    // Pattern: one-write-path (docs/patterns.md#one-write-path)
    // Both Send and Interrupt dropped image-only drafts. Guard: multipartUploads.
    public func sendMessage(
        conversationId: String,
        content: String,
        attachments: [MediaAttachmentUpload] = [],
        interrupt: Bool = false
    ) async throws {
        guard let wsClient else { throw ConversationCommandError.notConnected }
        let body: String
        if attachments.isEmpty {
            body = content
        } else {
            guard let httpClient else { throw ConversationCommandError.notConnected }
            uploading.insert(conversationId)
            defer { uploading.remove(conversationId) }
            body = try await httpClient.attach(attachments, to: content, in: .conversation(conversationId))
            guard self.wsClient === wsClient else { throw ConversationCommandError.notConnected }
        }
        let commandId = UUID().uuidString
        inFlightCommands.insert(conversationId)
        defer { inFlightCommands.remove(conversationId) }
        let message: ClientMessage = interrupt
            ? .interruptAndSend(commandId: commandId, conversationId: conversationId, content: body)
            : .queueMessage(commandId: commandId, conversationId: conversationId, content: body)
        try handleAckResult(await wsClient.sendCommand(message, commandId: commandId))
    }

    public func stopConversation(id: String) async throws {
        guard let wsClient else {
            let error = ConversationCommandError.notConnected
            lastError = error.localizedDescription
            throw error
        }
        try await wsClient.send(.stopConversation(conversationId: id))
    }

    public func setDone(conversationId: String, done: Bool) async throws {
        guard let wsClient else {
            let error = ConversationCommandError.notConnected
            lastError = error.localizedDescription
            throw error
        }
        try await wsClient.send(.setConversationDone(conversationId: conversationId, done: done))
    }

    public func deleteConversation(id: String) async throws {
        guard let wsClient else {
            let error = ConversationCommandError.notConnected
            lastError = error.localizedDescription
            throw error
        }
        try await wsClient.send(.deleteConversation(conversationId: id))
        handleRemoved([id])
    }

    public func cancelQueuedMessage(conversationId: String, messageId: String) async throws {
        guard let wsClient else {
            let error = ConversationCommandError.notConnected
            lastError = error.localizedDescription
            throw error
        }
        try await wsClient.send(.cancelQueuedMessage(conversationId: conversationId, messageId: messageId))
    }

    public func promoteQueuedMessage(conversationId: String, messageId: String) async throws {
        guard let wsClient else {
            let error = ConversationCommandError.notConnected
            lastError = error.localizedDescription
            throw error
        }
        try await wsClient.send(.promoteQueuedMessage(conversationId: conversationId, messageId: messageId))
    }

    public func clearQueue(conversationId: String) async throws {
        guard let wsClient else {
            let error = ConversationCommandError.notConnected
            lastError = error.localizedDescription
            throw error
        }
        try await wsClient.send(.clearQueue(conversationId: conversationId))
    }

    /// Returns the conversation to show. Only a confirmed owner DM can advance the Buddy's chain.
    public func applyConfig(
        _ config: ConversationConfig,
        to conversationId: String,
        providers: [CatalogProvider]
    ) async throws -> String {
        guard let detail = details[conversationId] else {
            throw ConversationCommandError.missingConversationState(conversationId: conversationId)
        }
        let current = detail.config.config
        guard config != current else { return conversationId }
        // Pattern: fix-guards (docs/patterns.md#fix-guards)
        // Updating a started DM in place hit provider_locked. A thread seat is also a Buddy row,
        // so check the actual chain before creating a chat. Guard: directModelChange.
        // A new chat is for a different replier, not a different selection: pinning the model that
        // already answers opened a new DM and dropped the chat's context (2026-12-29). Without a
        // catalog or a resolution to compare, the selected model id decides. Guard: directModelChange.
        let replierChanges: Bool = if let next = config.replyingModelId(in: providers),
                                      let now = detail.config.resolution.resolvedValue?.modelId {
            next != now
        } else {
            Self.pickedModelId(config.model) != Self.pickedModelId(current.model)
        }
        if config.provider != current.provider || replierChanges,
           case let .buddy(buddyId, _, .foreground) = (rowById[conversationId] ?? detail.row)?.kind {
            guard let httpClient else { throw ConversationCommandError.notConnected }
            let chain = try await httpClient.fetchDirectChain(buddyId: buddyId)
            guard self.httpClient === httpClient else { throw ConversationCommandError.notConnected }
            if chain.generations.contains(conversationId) {
                let next = try await httpClient.newBuddyDirectChat(buddyId: buddyId, config: config)
                guard self.httpClient === httpClient else { throw ConversationCommandError.notConnected }
                return next.conversationId
            }
        }

        guard let wsClient else { throw ConversationCommandError.notConnected }
        let commandId = UUID().uuidString
        inFlightCommands.insert(conversationId)
        defer { inFlightCommands.remove(conversationId) }

        let result = try await wsClient.sendCommand(
            .setConversationConfig(
                commandId: commandId,
                conversationId: conversationId,
                expectedRevision: detail.config.revision,
                patch: .replace(config: config)
            ),
            commandId: commandId
        )
        try handleAckResult(result)
        return conversationId
    }

    private static func pickedModelId(_ selection: ModelSelection) -> String? {
        switch selection {
        case .default: nil
        case let .explicit(modelId, _): modelId
        }
    }

    @discardableResult
    public func createConversation(
        workingDirectory: String,
        config: ConversationConfig,
        initialMessage: String?,
        kind: CreateKind
    ) async throws -> ConversationRow? {
        guard let wsClient else {
            let error = ConversationCommandError.notConnected
            lastError = error.localizedDescription
            throw error
        }

        let commandId = UUID().uuidString
        let conversationId = UUID().uuidString
        inFlightCommands.insert(conversationId)
        defer { inFlightCommands.remove(conversationId) }

        let result = try await wsClient.sendCommand(
            .createConversation(
                commandId: commandId,
                conversationId: conversationId,
                workingDirectory: workingDirectory,
                config: config,
                initialMessage: initialMessage,
                kind: kind
            ),
            commandId: commandId
        )

        switch result {
        case let .created(encoded):
            let decoded = try encoded.decodeRows()
            upsertRows(decoded)
            return decoded.first(where: { $0.id == conversationId }) ?? decoded.first
        case .accepted, .unknown:
            return rowById[conversationId]
        case let .rejected(_, error):
            lastError = error.message
            throw ConversationCommandError.rejected(code: error.code, message: error.message)
        }
    }

    public func clearAll() {
        storeGeneration &+= 1
        rows = []
        rowById = [:]
        totalRows = 0
        hasMore = false
        nextCursor = nil
        isLoadingMore = false
        isHydratingServer = false
        invalidateHistoryReads()
        historyErrors = [:]
        details = [:]
        messagesByConversation = [:]
        streamingText = [:]
        messageTotals = [:]
        uploading = []
        inFlightCommands = []
        lastError = nil
    }

    // MARK: - Private Frame Reducers

    private func handleHello(_ payload: HelloPayload) {
        do {
            let decoded = try payload.encoded.decodeRows()
            var nextMap: [String: ConversationRow] = [:]
            nextMap.reserveCapacity(decoded.count)
            for row in decoded {
                nextMap[row.id] = row
            }
            rowById = nextMap
            rebuildSortedRows()
            totalRows = payload.totalRows ?? decoded.count
            hasMore = payload.hasMore
            nextCursor = payload.nextCursor
            isHydratingServer = payload.loading
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func handleRows(_ encoded: EncodedRows) {
        do {
            let decoded = try encoded.decodeRows()
            upsertRows(decoded)
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func handleRemoved(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        var removedAny = false
        for id in ids {
            if rowById.removeValue(forKey: id) != nil {
                removedAny = true
            }
            historyReads[id] = nil
            refreshTasks.removeValue(forKey: id)?.cancel()
            historyErrors[id] = nil
            details.removeValue(forKey: id)
            messagesByConversation.removeValue(forKey: id)
            streamingText.removeValue(forKey: id)
            messageTotals.removeValue(forKey: id)
        }
        if removedAny {
            rebuildSortedRows()
        }
    }

    private func handleReady(_ payload: ReadyPayload) {
        let authoritative = Set(payload.conversationIds)
        let staleIds = rowById.keys.filter { !authoritative.contains($0) }
        if !staleIds.isEmpty {
            handleRemoved(staleIds)
        }

        let incomingCursor = payload.nextCursor
        if let current = nextCursor, let incoming = incomingCursor, Self.isOlderCursor(current, than: incoming) {
            nextCursor = current
        } else {
            nextCursor = incomingCursor
        }

        if let total = payload.totalRows {
            totalRows = total
        }
        hasMore = payload.hasMore
        isHydratingServer = false
    }

    private func handlePatch(id: String, patch: RowPatch) async {
        historyReads[id]?.patches.append(patch)
        if let existingRow = rowById[id] {
            let updatedRow = patch.apply(to: existingRow)
            if updatedRow != existingRow {
                rowById[id] = updatedRow
                rebuildSortedRows()
            }
        }

        if let existingDetail = details[id] {
            let updatedDetail = patch.apply(to: existingDetail)
            if updatedDetail != existingDetail {
                details[id] = updatedDetail
            }
        }

        switch patch {
        case let .run(run):
            // Clear buffered stream text once streaming ends.
            if run != .streaming {
                streamingText.removeValue(forKey: id)
            }
        case .rewritten:
            scheduleMessageRefresh(conversationId: id)
        case let .activity(_, messageCount):
            if messageTotals[id] != messageCount {
                scheduleMessageRefresh(conversationId: id)
            }
        case .done, .label, .config, .queue, .session, .subAgent, .turn, .attempt, .unknown:
            return
        }
    }

    private func handleMessage(conversationId: String, role: MessageRole, body: MessageBody) {
        // A live interrupt and a tool call both end the current stretch of assistant prose.
        switch (role, body) {
        case (.user, _), (.assistant, .parts):
            commitStream(conversationId: conversationId, reason: nil)
        default:
            break
        }

        guard var loaded = messagesByConversation[conversationId] else {
            return
        }

        // Skip duplicate empty assistant placeholder while live assistant text message already exists.
        if role == .assistant,
           case let .text(text) = body,
           text.isEmpty,
           let last = loaded.last,
           last.role == .assistant,
           case .text = last.body {
            return
        }

        loaded.append(
            ConversationMessage(
                role: role,
                body: body,
                timestamp: FlexibleTimestamp(Date())
            )
        )
        messagesByConversation[conversationId] = loaded
        if let total = messageTotals[conversationId] {
            messageTotals[conversationId] = total + 1
        }
    }

    private func handleChunk(conversationId: String, text: String) {
        guard !text.isEmpty else { return }
        streamingText[conversationId, default: ""] += text
    }

    private func handleMessageComplete(conversationId: String, reason: CompletionReason?) {
        commitStream(conversationId: conversationId, reason: reason ?? .success)
    }

    // MARK: - Helpers

    private func applyFetchedMessages(_ page: MessagePage, for conversationId: String) {
        reconcileStream(conversationId: conversationId, serverTail: page.messages.last)
        messageTotals[conversationId] = page.total
        messagesByConversation[conversationId] = page.messages
    }

    /// Keeps only streaming delta text the server's snapshot does not already contain.
    private func reconcileStream(conversationId: String, serverTail: ConversationMessage?) {
        guard let streamed = streamingText[conversationId], !streamed.isEmpty else { return }
        let before = messagesByConversation[conversationId]?.last
        let shown: String
        if let before, before.role == .assistant, case let .text(t) = before.body {
            shown = t
        } else {
            shown = ""
        }

        // A delayed first page ending with the owner is older than the first streamed
        // token. Only remove a prefix the page actually includes. Guard: conversationHistoryRecovery.
        guard let serverTail, serverTail.role == .assistant, case let .text(serverText) = serverTail.body,
              serverText.hasPrefix(shown) else { return }
        let folded = serverText.dropFirst(shown.count)
        guard !folded.isEmpty, streamed.hasPrefix(folded) else { return }
        let remaining = streamed.dropFirst(folded.count)
        streamingText[conversationId] = remaining.isEmpty ? nil : String(remaining)
    }

    private func commitStream(conversationId: String, reason: CompletionReason?) {
        let streamed = streamingText.removeValue(forKey: conversationId) ?? ""
        guard var loaded = messagesByConversation[conversationId] else { return }
        // The server streams chunks without a placeholder. At the first tool boundary we
        // appended prose to the owner, and at completion we lost it. Guard: conversationsStreamingIsolationAndCommit.
        if loaded.last?.role != .assistant {
            guard !streamed.isEmpty else { return }
            loaded.append(ConversationMessage(role: .assistant, body: .text(""), timestamp: FlexibleTimestamp(Date())))
            messageTotals[conversationId]? += 1
        }
        guard var last = loaded.last else { return }

        if case let .text(existing) = last.body, !streamed.isEmpty {
            last.body = .text(existing + streamed)
        } else if case var .parts(parts) = last.body, !streamed.isEmpty {
            parts.append(.text(streamed))
            last.body = .parts(parts)
        }

        if let reason {
            last.completedAt = last.completedAt ?? FlexibleTimestamp(Date())
            last.completionReason = last.completionReason ?? reason
        }

        loaded[loaded.count - 1] = last
        messagesByConversation[conversationId] = loaded
    }

    private func scheduleMessageRefresh(conversationId: String) {
        if let read = historyReads[conversationId] {
            read.invalidated = true
            return
        }
        guard messagesByConversation[conversationId] != nil, refreshTasks[conversationId] == nil else { return }
        refreshTasks[conversationId] = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            self.refreshTasks[conversationId] = nil
            await self.refreshMessages(conversationId: conversationId)
        }
    }

    private func upsertRows(_ incoming: [ConversationRow]) {
        guard !incoming.isEmpty else { return }
        for row in incoming {
            rowById[row.id] = row
        }
        rebuildSortedRows()
    }

    private func rebuildSortedRows() {
        rows = rowById.values.sorted { lhs, rhs in
            if lhs.activityAt != rhs.activityAt {
                return lhs.activityAt > rhs.activityAt
            }
            return lhs.id > rhs.id
        }
    }

    private func handleAckResult(_ result: AckResult) throws {
        switch result {
        case .accepted, .unknown:
            return
        case let .created(encoded):
            let decoded = try encoded.decodeRows()
            upsertRows(decoded)
        case let .rejected(_, error):
            lastError = error.message
            throw ConversationCommandError.rejected(code: error.code, message: error.message)
        }
    }

    private static func isOlderCursor(_ a: RowCursor, than b: RowCursor) -> Bool {
        a.activityAt < b.activityAt || (a.activityAt == b.activityAt && a.id < b.id)
    }
}
