import Foundation

// MARK: - Protocol constants

public enum WireProtocol {
    public static let version = 4
    public static let mismatchCloseCode = 4426
    public static let wsPath = "/ws?protocol=4"
}

// MARK: - Socket close classification

/// Why a WebSocket closed, matching `classifySocketClose` in `shared/src/index.ts`.
public enum SocketCloseAction: Equatable, Sendable {
    case dropped
    case skew(serverVersion: Int)
    case outdated(serverVersion: Int)
}

public func classifySocketClose(code: Int, reason: String) -> SocketCloseAction {
    guard code == WireProtocol.mismatchCloseCode else {
        return .dropped
    }
    let trimmed = reason.replacingOccurrences(of: "protocol ", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
    let serverVersion = Int(trimmed) ?? 0
    return serverVersion > WireProtocol.version
        ? .outdated(serverVersion: serverVersion)
        : .skew(serverVersion: serverVersion)
}

// MARK: - Buddy frames

/// Untagged wire union matching Rust `ChannelThreads` (`"all"` or `[String]`).
public enum ChannelThreads: Codable, Sendable, Equatable, Hashable {
    case all
    case ids([String])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let tag = try? container.decode(String.self) {
            guard tag == "all" else {
                throw DecodingError.dataCorruptedError(
                    in: container,
                    debugDescription: "Expected \"all\" or [String] for ChannelThreads, got \"\(tag)\""
                )
            }
            self = .all
            return
        }
        if let ids = try? container.decode([String].self) {
            self = .ids(ids)
            return
        }
        throw DecodingError.dataCorruptedError(
            in: container,
            debugDescription: "Expected \"all\" or [String] for ChannelThreads"
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .all:
            try container.encode("all")
        case let .ids(ids):
            try container.encode(ids)
        }
    }
}

/// Outbound Buddy invalidation frames (`crates/unleashd-server/src/events.rs`).
public enum BuddyFrame: Codable, Sendable, Equatable, Hashable {
    case buddyArchived(buddyId: String)
    case buddiesChanged
    case channelChanged(channelId: String, threads: ChannelThreads)

    private enum CodingKeys: String, CodingKey {
        case type, buddyId, channelId, threads
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "buddy_archived":
            self = .buddyArchived(buddyId: try container.decode(String.self, forKey: .buddyId))
        case "buddies_changed":
            self = .buddiesChanged
        case "channel_changed":
            let channelId = try container.decode(String.self, forKey: .channelId)
            let threads = try container.decodeIfPresent(ChannelThreads.self, forKey: .threads) ?? .all
            self = .channelChanged(channelId: channelId, threads: threads)
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: container,
                debugDescription: "Unknown BuddyFrame type: \(type)"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .buddyArchived(buddyId):
            try container.encode("buddy_archived", forKey: .type)
            try container.encode(buddyId, forKey: .buddyId)
        case .buddiesChanged:
            try container.encode("buddies_changed", forKey: .type)
        case let .channelChanged(channelId, threads):
            try container.encode("channel_changed", forKey: .type)
            try container.encode(channelId, forKey: .channelId)
            try container.encode(threads, forKey: .threads)
        }
    }
}

// MARK: - Client → Server commands

/// Buddy conversation context used inside `CreateKind.buddy` (`wire.ts` `BuddyContext`).
public struct CreateBuddyContext: Codable, Sendable, Equatable {
    public var knowledgeScope: JSONValue?
    public var coordinationRunId: String?
    public var buddyId: String
    public var workspaceId: String
    public var buddyProjectId: String?
    public var legacyWorkItemId: String?
    public var automationRunId: String?
    public var delegatedByBuddyId: String?
    public var parentBuddyConversationId: String?
    public var allowedBuddyOperations: [String]?

    public init(
        knowledgeScope: JSONValue? = nil,
        coordinationRunId: String? = nil,
        buddyId: String,
        workspaceId: String,
        buddyProjectId: String? = nil,
        legacyWorkItemId: String? = nil,
        automationRunId: String? = nil,
        delegatedByBuddyId: String? = nil,
        parentBuddyConversationId: String? = nil,
        allowedBuddyOperations: [String]? = nil
    ) {
        self.knowledgeScope = knowledgeScope
        self.coordinationRunId = coordinationRunId
        self.buddyId = buddyId
        self.workspaceId = workspaceId
        self.buddyProjectId = buddyProjectId
        self.legacyWorkItemId = legacyWorkItemId
        self.automationRunId = automationRunId
        self.delegatedByBuddyId = delegatedByBuddyId
        self.parentBuddyConversationId = parentBuddyConversationId
        self.allowedBuddyOperations = allowedBuddyOperations
    }
}

public enum CreateKind: Codable, Sendable, Equatable {
    case chat
    case buddy(context: CreateBuddyContext)
    case fork(from: String)

    private enum CodingKeys: String, CodingKey {
        case t, context, from
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let tag = try container.decode(String.self, forKey: .t)
        switch tag {
        case "chat":
            self = .chat
        case "buddy":
            self = .buddy(context: try container.decode(CreateBuddyContext.self, forKey: .context))
        case "fork":
            self = .fork(from: try container.decode(String.self, forKey: .from))
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .t,
                in: container,
                debugDescription: "Unknown CreateKind tag: \(tag)"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .chat:
            try container.encode("chat", forKey: .t)
        case let .buddy(context):
            try container.encode("buddy", forKey: .t)
            try container.encode(context, forKey: .context)
        case let .fork(from):
            try container.encode("fork", forKey: .t)
            try container.encode(from, forKey: .from)
        }
    }
}

/// Patch sent in `set_conversation_config` (`ConfigPatch` in `conversations.rs`).
public enum ConversationConfigPatch: Codable, Sendable, Equatable {
    case replace(config: ConversationConfig)
    case setProvider(provider: String)
    case setModel(model: ModelSelection)
    case setReasoning(reasoning: ReasoningSelection)

    private enum CodingKeys: String, CodingKey {
        case kind, config, provider, model, reasoning
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "replace":
            self = .replace(config: try container.decode(ConversationConfig.self, forKey: .config))
        case "set_provider":
            self = .setProvider(provider: try container.decode(String.self, forKey: .provider))
        case "set_model":
            self = .setModel(model: try container.decode(ModelSelection.self, forKey: .model))
        case "set_reasoning":
            self = .setReasoning(reasoning: try container.decode(ReasoningSelection.self, forKey: .reasoning))
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .kind,
                in: container,
                debugDescription: "Unknown ConversationConfigPatch kind: \(kind)"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .replace(config):
            try container.encode("replace", forKey: .kind)
            try container.encode(config, forKey: .config)
        case let .setProvider(provider):
            try container.encode("set_provider", forKey: .kind)
            try container.encode(provider, forKey: .provider)
        case let .setModel(model):
            try container.encode("set_model", forKey: .kind)
            try container.encode(model, forKey: .model)
        case let .setReasoning(reasoning):
            try container.encode("set_reasoning", forKey: .kind)
            try container.encode(reasoning, forKey: .reasoning)
        }
    }
}

/// Client → Server WebSocket commands matching `ClientMessage` in `crates/unleashd-server/src/ws.rs`
/// (`#[serde(tag = "type", rename_all = "snake_case", rename_all_fields = "camelCase")]`).
public enum ClientMessage: Codable, Sendable, Equatable {
    case createConversation(
        commandId: String,
        conversationId: String,
        workingDirectory: String,
        config: ConversationConfig,
        initialMessage: String? = nil,
        kind: CreateKind
    )
    case setConversationConfig(
        commandId: String,
        conversationId: String,
        expectedRevision: Int,
        patch: ConversationConfigPatch
    )
    case stopConversation(conversationId: String)
    case deleteConversation(conversationId: String)
    case setConversationDone(conversationId: String, done: Bool)
    case queueMessage(commandId: String, conversationId: String, content: String)
    case interruptAndSend(commandId: String, conversationId: String, content: String)
    case cancelQueuedMessage(conversationId: String, messageId: String)
    case clearQueue(conversationId: String)
    case promoteQueuedMessage(conversationId: String, messageId: String)

    /// Correlation id for commands that expect an `ack` frame.
    public var commandId: String? {
        switch self {
        case let .createConversation(commandId, _, _, _, _, _),
             let .setConversationConfig(commandId, _, _, _),
             let .queueMessage(commandId, _, _),
             let .interruptAndSend(commandId, _, _):
            return commandId
        case .stopConversation, .deleteConversation, .setConversationDone,
             .cancelQueuedMessage, .clearQueue, .promoteQueuedMessage:
            return nil
        }
    }

    private enum CodingKeys: String, CodingKey {
        case type
        case commandId
        case conversationId
        case workingDirectory
        case config
        case initialMessage
        case kind
        case expectedRevision
        case patch
        case done
        case content
        case messageId
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "create_conversation":
            self = .createConversation(
                commandId: try container.decode(String.self, forKey: .commandId),
                conversationId: try container.decode(String.self, forKey: .conversationId),
                workingDirectory: try container.decode(String.self, forKey: .workingDirectory),
                config: try container.decode(ConversationConfig.self, forKey: .config),
                initialMessage: try container.decodeIfPresent(String.self, forKey: .initialMessage),
                kind: try container.decode(CreateKind.self, forKey: .kind)
            )
        case "set_conversation_config":
            self = .setConversationConfig(
                commandId: try container.decode(String.self, forKey: .commandId),
                conversationId: try container.decode(String.self, forKey: .conversationId),
                expectedRevision: try container.decode(Int.self, forKey: .expectedRevision),
                patch: try container.decode(ConversationConfigPatch.self, forKey: .patch)
            )
        case "stop_conversation":
            self = .stopConversation(conversationId: try container.decode(String.self, forKey: .conversationId))
        case "delete_conversation":
            self = .deleteConversation(conversationId: try container.decode(String.self, forKey: .conversationId))
        case "set_conversation_done":
            self = .setConversationDone(
                conversationId: try container.decode(String.self, forKey: .conversationId),
                done: try container.decode(Bool.self, forKey: .done)
            )
        case "queue_message":
            self = .queueMessage(
                commandId: try container.decode(String.self, forKey: .commandId),
                conversationId: try container.decode(String.self, forKey: .conversationId),
                content: try container.decode(String.self, forKey: .content)
            )
        case "interrupt_and_send":
            self = .interruptAndSend(
                commandId: try container.decode(String.self, forKey: .commandId),
                conversationId: try container.decode(String.self, forKey: .conversationId),
                content: try container.decode(String.self, forKey: .content)
            )
        case "cancel_queued_message":
            self = .cancelQueuedMessage(
                conversationId: try container.decode(String.self, forKey: .conversationId),
                messageId: try container.decode(String.self, forKey: .messageId)
            )
        case "clear_queue":
            self = .clearQueue(conversationId: try container.decode(String.self, forKey: .conversationId))
        case "promote_queued_message":
            self = .promoteQueuedMessage(
                conversationId: try container.decode(String.self, forKey: .conversationId),
                messageId: try container.decode(String.self, forKey: .messageId)
            )
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: container,
                debugDescription: "Unknown ClientMessage type: \(type)"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .createConversation(commandId, conversationId, workingDirectory, config, initialMessage, kind):
            try container.encode("create_conversation", forKey: .type)
            try container.encode(commandId, forKey: .commandId)
            try container.encode(conversationId, forKey: .conversationId)
            try container.encode(workingDirectory, forKey: .workingDirectory)
            try container.encode(config, forKey: .config)
            try container.encodeIfPresent(initialMessage, forKey: .initialMessage)
            try container.encode(kind, forKey: .kind)
        case let .setConversationConfig(commandId, conversationId, expectedRevision, patch):
            try container.encode("set_conversation_config", forKey: .type)
            try container.encode(commandId, forKey: .commandId)
            try container.encode(conversationId, forKey: .conversationId)
            try container.encode(expectedRevision, forKey: .expectedRevision)
            try container.encode(patch, forKey: .patch)
        case let .stopConversation(conversationId):
            try container.encode("stop_conversation", forKey: .type)
            try container.encode(conversationId, forKey: .conversationId)
        case let .deleteConversation(conversationId):
            try container.encode("delete_conversation", forKey: .type)
            try container.encode(conversationId, forKey: .conversationId)
        case let .setConversationDone(conversationId, done):
            try container.encode("set_conversation_done", forKey: .type)
            try container.encode(conversationId, forKey: .conversationId)
            try container.encode(done, forKey: .done)
        case let .queueMessage(commandId, conversationId, content):
            try container.encode("queue_message", forKey: .type)
            try container.encode(commandId, forKey: .commandId)
            try container.encode(conversationId, forKey: .conversationId)
            try container.encode(content, forKey: .content)
        case let .interruptAndSend(commandId, conversationId, content):
            try container.encode("interrupt_and_send", forKey: .type)
            try container.encode(commandId, forKey: .commandId)
            try container.encode(conversationId, forKey: .conversationId)
            try container.encode(content, forKey: .content)
        case let .cancelQueuedMessage(conversationId, messageId):
            try container.encode("cancel_queued_message", forKey: .type)
            try container.encode(conversationId, forKey: .conversationId)
            try container.encode(messageId, forKey: .messageId)
        case let .clearQueue(conversationId):
            try container.encode("clear_queue", forKey: .type)
            try container.encode(conversationId, forKey: .conversationId)
        case let .promoteQueuedMessage(conversationId, messageId):
            try container.encode("promote_queued_message", forKey: .type)
            try container.encode(conversationId, forKey: .conversationId)
            try container.encode(messageId, forKey: .messageId)
        }
    }
}

// MARK: - Command errors & Acknowledgements

/// Covers both `ConfigErrorSchema` and `GeneralCommandErrorSchema` (`shared/src/index.ts`).
public struct CommandError: Codable, Sendable, Equatable {
    public var code: String
    public var message: String
    public var provider: String?
    public var modelId: String?
    public var validValues: [String]?
    public var details: JSONValue?

    public init(
        code: String,
        message: String,
        provider: String? = nil,
        modelId: String? = nil,
        validValues: [String]? = nil,
        details: JSONValue? = nil
    ) {
        self.code = code
        self.message = message
        self.provider = provider
        self.modelId = modelId
        self.validValues = validValues
        self.details = details
    }
}

public enum AckResult: Codable, Sendable, Equatable {
    case created(rows: EncodedRows)
    case accepted
    case rejected(conversationId: String?, error: CommandError)
    case unknown(t: String)

    private enum CodingKeys: String, CodingKey {
        case t, rows, conversationId, error
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let tag = try container.decode(String.self, forKey: .t)
        switch tag {
        case "created":
            self = .created(rows: try container.decode(EncodedRows.self, forKey: .rows))
        case "accepted":
            self = .accepted
        case "rejected":
            let conversationId = try container.decodeIfPresent(String.self, forKey: .conversationId)
            let error = try container.decode(CommandError.self, forKey: .error)
            self = .rejected(conversationId: conversationId, error: error)
        default:
            self = .unknown(t: tag)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .created(rows):
            try container.encode("created", forKey: .t)
            try container.encode(rows, forKey: .rows)
        case .accepted:
            try container.encode("accepted", forKey: .t)
        case let .rejected(conversationId, error):
            try container.encode("rejected", forKey: .t)
            try container.encode(conversationId, forKey: .conversationId)
            try container.encode(error, forKey: .error)
        case let .unknown(tag):
            try container.encode(tag, forKey: .t)
        }
    }
}

// MARK: - Server → Client frames

public struct ProtocolInfo: Codable, Sendable, Equatable, Hashable {
    public var version: Int

    public init(version: Int) {
        self.version = version
    }
}

public struct HelloPayload: Codable, Sendable, Equatable {
    public var protocolVersion: Int
    public var defaultCwd: String
    public var loading: Bool
    public var archivedBuddyIds: [String]
    public var totalRows: Int?
    public var hasMore: Bool
    public var nextCursor: RowCursor?
    public var encoded: EncodedRows

    public init(
        protocolVersion: Int = WireProtocol.version,
        defaultCwd: String,
        loading: Bool,
        archivedBuddyIds: [String] = [],
        totalRows: Int? = nil,
        hasMore: Bool = false,
        nextCursor: RowCursor? = nil,
        encoded: EncodedRows
    ) {
        self.protocolVersion = protocolVersion
        self.defaultCwd = defaultCwd
        self.loading = loading
        self.archivedBuddyIds = archivedBuddyIds
        self.totalRows = totalRows
        self.hasMore = hasMore
        self.nextCursor = nextCursor
        self.encoded = encoded
    }

    private enum CodingKeys: String, CodingKey {
        case protocolInfo = "protocol"
        case defaultCwd, loading, archivedBuddyIds, totalRows, hasMore, nextCursor
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let proto = try container.decode(ProtocolInfo.self, forKey: .protocolInfo)
        self.protocolVersion = proto.version
        self.defaultCwd = try container.decode(String.self, forKey: .defaultCwd)
        self.loading = try container.decode(Bool.self, forKey: .loading)
        self.archivedBuddyIds = try container.decode([String].self, forKey: .archivedBuddyIds)
        self.totalRows = try container.decodeIfPresent(Int.self, forKey: .totalRows)
        self.hasMore = try container.decodeIfPresent(Bool.self, forKey: .hasMore) ?? false
        self.nextCursor = try container.decodeIfPresent(RowCursor.self, forKey: .nextCursor)
        self.encoded = try EncodedRows(from: decoder)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(ProtocolInfo(version: protocolVersion), forKey: .protocolInfo)
        try container.encode(defaultCwd, forKey: .defaultCwd)
        try container.encode(loading, forKey: .loading)
        try container.encode(archivedBuddyIds, forKey: .archivedBuddyIds)
        try container.encodeIfPresent(totalRows, forKey: .totalRows)
        try container.encode(hasMore, forKey: .hasMore)
        try container.encodeIfPresent(nextCursor, forKey: .nextCursor)
        try encoded.encode(to: encoder)
    }
}

public struct ReadyPayload: Codable, Sendable, Equatable {
    public var conversationIds: [String]
    public var totalRows: Int?
    public var hasMore: Bool
    public var nextCursor: RowCursor?

    public init(
        conversationIds: [String],
        totalRows: Int? = nil,
        hasMore: Bool = false,
        nextCursor: RowCursor? = nil
    ) {
        self.conversationIds = conversationIds
        self.totalRows = totalRows
        self.hasMore = hasMore
        self.nextCursor = nextCursor
    }

    private enum CodingKeys: String, CodingKey {
        case conversationIds, totalRows, hasMore, nextCursor
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.conversationIds = try container.decode([String].self, forKey: .conversationIds)
        self.totalRows = try container.decodeIfPresent(Int.self, forKey: .totalRows)
        self.hasMore = try container.decodeIfPresent(Bool.self, forKey: .hasMore) ?? false
        self.nextCursor = try container.decodeIfPresent(RowCursor.self, forKey: .nextCursor)
    }
}

/// Top-level inbound server → client WebSocket frame (protocol v4).
/// Recognizes v2 `init` skew and degrades unknown frame types to `.unknown(type:)`
/// so a single new server frame never drops the socket.
public enum ServerFrame: Codable, Sendable, Equatable {
    case hello(HelloPayload)
    case rows(EncodedRows)
    case removed(ids: [String])
    case ready(ReadyPayload)
    case patch(id: String, patch: RowPatch)
    case ack(commandId: String, result: AckResult)
    case message(conversationId: String, role: MessageRole, body: MessageBody)
    case chunk(conversationId: String, text: String)
    case messageComplete(conversationId: String, reason: CompletionReason?)
    case error(message: String)
    case buddy(BuddyFrame)
    case skew(serverVersion: Int)
    case unknown(type: String)

    private enum CodingKeys: String, CodingKey {
        case type
        case protocolInfo = "protocol"
        case ids
        case id
        case patch
        case commandId
        case result
        case conversationId
        case role
        case body
        case content
        case text
        case reason
        case message
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let type = try container.decodeIfPresent(String.self, forKey: .type) else {
            self = .unknown(type: "")
            return
        }
        switch type {
        case "init":
            let proto = try? container.decodeIfPresent(ProtocolInfo.self, forKey: .protocolInfo)
            self = .skew(serverVersion: proto?.version ?? 2)
        case "hello":
            if let proto = try? container.decodeIfPresent(ProtocolInfo.self, forKey: .protocolInfo),
               proto.version != WireProtocol.version {
                self = .skew(serverVersion: proto.version)
                return
            }
            self = .hello(try HelloPayload(from: decoder))
        case "rows":
            self = .rows(try EncodedRows(from: decoder))
        case "removed":
            self = .removed(ids: try container.decode([String].self, forKey: .ids))
        case "ready":
            self = .ready(try ReadyPayload(from: decoder))
        case "patch":
            let id = try container.decode(String.self, forKey: .id)
            let patch = try container.decode(RowPatch.self, forKey: .patch)
            self = .patch(id: id, patch: patch)
        case "ack":
            let commandId = try container.decode(String.self, forKey: .commandId)
            let result = try container.decode(AckResult.self, forKey: .result)
            self = .ack(commandId: commandId, result: result)
        case "message":
            let conversationId = try container.decode(String.self, forKey: .conversationId)
            let role = try container.decode(MessageRole.self, forKey: .role)
            let body: MessageBody
            if let decoded = try container.decodeIfPresent(MessageBody.self, forKey: .body) {
                body = decoded
            } else if let content = try container.decodeIfPresent(String.self, forKey: .content) {
                // v3 reload skew: older server still sends `content`.
                body = .text(content)
            } else {
                throw DecodingError.keyNotFound(
                    CodingKeys.body,
                    DecodingError.Context(
                        codingPath: decoder.codingPath,
                        debugDescription: "message frame requires either 'body' or legacy 'content'"
                    )
                )
            }
            self = .message(conversationId: conversationId, role: role, body: body)
        case "chunk":
            let conversationId = try container.decode(String.self, forKey: .conversationId)
            let text = try container.decode(String.self, forKey: .text)
            self = .chunk(conversationId: conversationId, text: text)
        case "message_complete":
            let conversationId = try container.decode(String.self, forKey: .conversationId)
            let reason = try container.decodeIfPresent(CompletionReason.self, forKey: .reason)
            self = .messageComplete(conversationId: conversationId, reason: reason)
        case "error":
            self = .error(message: try container.decode(String.self, forKey: .message))
        case "buddy_archived", "buddies_changed", "channel_changed":
            self = .buddy(try BuddyFrame(from: decoder))
        default:
            self = .unknown(type: type)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .hello(payload):
            try container.encode("hello", forKey: .type)
            try payload.encode(to: encoder)
        case let .rows(encoded):
            try container.encode("rows", forKey: .type)
            try encoded.encode(to: encoder)
        case let .removed(ids):
            try container.encode("removed", forKey: .type)
            try container.encode(ids, forKey: .ids)
        case let .ready(payload):
            try container.encode("ready", forKey: .type)
            try payload.encode(to: encoder)
        case let .patch(id, patch):
            try container.encode("patch", forKey: .type)
            try container.encode(id, forKey: .id)
            try container.encode(patch, forKey: .patch)
        case let .ack(commandId, result):
            try container.encode("ack", forKey: .type)
            try container.encode(commandId, forKey: .commandId)
            try container.encode(result, forKey: .result)
        case let .message(conversationId, role, body):
            try container.encode("message", forKey: .type)
            try container.encode(conversationId, forKey: .conversationId)
            try container.encode(role, forKey: .role)
            try container.encode(body, forKey: .body)
        case let .chunk(conversationId, text):
            try container.encode("chunk", forKey: .type)
            try container.encode(conversationId, forKey: .conversationId)
            try container.encode(text, forKey: .text)
        case let .messageComplete(conversationId, reason):
            try container.encode("message_complete", forKey: .type)
            try container.encode(conversationId, forKey: .conversationId)
            try container.encodeIfPresent(reason, forKey: .reason)
        case let .error(message):
            try container.encode("error", forKey: .type)
            try container.encode(message, forKey: .message)
        case let .buddy(frame):
            try frame.encode(to: encoder)
        case let .skew(serverVersion):
            try container.encode("init", forKey: .type)
            try container.encode(ProtocolInfo(version: serverVersion), forKey: .protocolInfo)
        case let .unknown(type):
            try container.encode(type, forKey: .type)
        }
    }
}
