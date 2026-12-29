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
    private var epochs: [String: Int] = [:]
    private var messageTotals: [String: Int] = [:]
    private var refreshTasks: [String: Task<Void, Never>] = [:]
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
    public private(set) var details: [String: ConversationDetail] = [:]
    public private(set) var messagesByConversation: [String: [ConversationMessage]] = [:]
    /// Live streaming delta text per conversation; never mutates `messagesByConversation` mid-stream.
    public private(set) var streamingText: [String: String] = [:]
    public private(set) var uploading: Set<String> = []
    public private(set) var inFlightCommands: Set<String> = []
    public var lastError: String?

    public init() {}

    public func attach(httpClient: BuddiesHTTPClient?, wsClient: BuddiesWebSocketClient?) {
        self.httpClient = httpClient
        self.wsClient = wsClient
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
            handleMessage(conversationId: conversationId, role: role, body: body)
        case let .chunk(conversationId, text):
            handleChunk(conversationId: conversationId, text: text)
        case let .messageComplete(conversationId, reason):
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

    /// Hydrates `ConversationDetail` (including `detail.row`) and `MessagePage` in parallel.
    public func openConversation(id: String) async {
        guard let httpClient else { return }
        let generation = storeGeneration

        async let detailTask = httpClient.fetchConversationDetail(id: id)
        async let messagesTask = httpClient.fetchMessages(
            conversationId: id,
            tail: Self.defaultMessagesPageLimit
        )

        do {
            let (detail, page) = try await (detailTask, messagesTask)
            guard generation == storeGeneration else { return }

            details[id] = detail
            if let row = detail.row {
                upsertRows([row])
            }
            applyFetchedMessages(page, for: id)
        } catch is CancellationError {
            return
        } catch {
            guard generation == storeGeneration else { return }
            lastError = error.localizedDescription
        }
    }

    public func refreshMessages(conversationId: String) async {
        guard let httpClient else { return }
        let generation = storeGeneration
        do {
            let page = try await httpClient.fetchMessages(
                conversationId: conversationId,
                tail: Self.defaultMessagesPageLimit
            )
            guard generation == storeGeneration else { return }
            applyFetchedMessages(page, for: conversationId)
        } catch is CancellationError {
            return
        } catch {
            guard generation == storeGeneration else { return }
            lastError = error.localizedDescription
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
        details = [:]
        messagesByConversation = [:]
        streamingText = [:]
        epochs = [:]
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
            details.removeValue(forKey: id)
            messagesByConversation.removeValue(forKey: id)
            streamingText.removeValue(forKey: id)
            epochs.removeValue(forKey: id)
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
            if messagesByConversation[id] != nil {
                scheduleMessageRefresh(conversationId: id)
            }
        case let .activity(_, messageCount):
            if messagesByConversation[id] != nil, (messageTotals[id] ?? -1) != messageCount {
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
        epochs[conversationId] = page.epoch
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

        let serverText: String?
        if let serverTail, serverTail.role == .assistant, case let .text(t) = serverTail.body {
            serverText = t
        } else {
            serverText = nil
        }

        let alreadyFolded: String?
        if let serverText, serverText.hasPrefix(shown) {
            alreadyFolded = String(serverText.dropFirst(shown.count))
        } else {
            alreadyFolded = nil
        }

        if let alreadyFolded, streamed.hasPrefix(alreadyFolded) {
            let remaining = String(streamed.dropFirst(alreadyFolded.count))
            if remaining.isEmpty {
                streamingText.removeValue(forKey: conversationId)
            } else {
                streamingText[conversationId] = remaining
            }
        } else {
            streamingText.removeValue(forKey: conversationId)
        }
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
        refreshTasks[conversationId]?.cancel()
        let generation = storeGeneration
        refreshTasks[conversationId] = Task { @MainActor [weak self] in
            guard let self, self.storeGeneration == generation else { return }
            await self.refreshMessages(conversationId: conversationId)
            if self.storeGeneration == generation {
                self.refreshTasks.removeValue(forKey: conversationId)
            }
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
