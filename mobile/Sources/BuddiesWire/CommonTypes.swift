import Foundation

// MARK: - Date & JSON Coding Utilities

/// Thread-safe ISO-8601 (fractional & non-fractional) and epoch-millisecond date helpers.
public enum BuddiesDateCoding: Sendable {
    private final class FormatterBox: @unchecked Sendable {
        private let lock = NSLock()
        private let fractional: ISO8601DateFormatter
        private let plain: ISO8601DateFormatter

        init() {
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            self.fractional = f

            let p = ISO8601DateFormatter()
            p.formatOptions = [.withInternetDateTime]
            self.plain = p
        }

        func parse(_ string: String) -> Date? {
            lock.lock()
            defer { lock.unlock() }
            if let date = fractional.date(from: string) {
                return date
            }
            return plain.date(from: string)
        }

        func format(_ date: Date) -> String {
            lock.lock()
            defer { lock.unlock() }
            return fractional.string(from: date)
        }
    }

    private static let formatters = FormatterBox()

    /// Parses an ISO-8601 / RFC-3339 timestamp string with or without fractional seconds.
    public static func parseISO8601(_ string: String) -> Date? {
        formatters.parse(string)
    }

    /// Formats a `Date` as an ISO-8601 UTC string with fractional seconds.
    public static func formatISO8601(_ date: Date) -> String {
        formatters.format(date)
    }

    /// Converts epoch milliseconds (`Double`) to a `Date`.
    public static func parseEpochMillis(_ ms: Double) -> Date {
        Date(timeIntervalSince1970: ms / 1000.0)
    }

    /// Converts a `Date` to epoch milliseconds (`Double`).
    public static func epochMillis(from date: Date) -> Double {
        date.timeIntervalSince1970 * 1000.0
    }

    /// Shared `JSONDecoder` configured for Buddies wire payloads.
    ///
    /// Raw `Date` properties accept either ISO-8601 strings or epoch-millisecond numbers.
    public static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            if let string = try? container.decode(String.self) {
                if let date = parseISO8601(string) {
                    return date
                }
                throw DecodingError.dataCorruptedError(
                    in: container,
                    debugDescription: "Invalid ISO-8601 timestamp: \(string)"
                )
            }
            if let millis = try? container.decode(Double.self) {
                return parseEpochMillis(millis)
            }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Expected ISO-8601 string or epoch milliseconds"
            )
        }
        return decoder
    }

    /// Shared `JSONEncoder` configured for Buddies wire payloads.
    ///
    /// Raw `Date` properties encode as ISO-8601 strings with fractional seconds.
    public static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(formatISO8601(date))
        }
        return encoder
    }
}

/// Decodes either an ISO-8601 string or an epoch-millisecond number into a `Date`.
public struct FlexibleTimestamp: Codable, Sendable, Equatable, Hashable, Comparable {
    public var date: Date

    public init(_ date: Date) {
        self.date = date
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let string = try? container.decode(String.self) {
            guard let parsed = BuddiesDateCoding.parseISO8601(string) else {
                throw DecodingError.dataCorruptedError(
                    in: container,
                    debugDescription: "Invalid ISO-8601 timestamp: \(string)"
                )
            }
            self.date = parsed
            return
        }
        if let millis = try? container.decode(Double.self) {
            self.date = BuddiesDateCoding.parseEpochMillis(millis)
            return
        }
        throw DecodingError.dataCorruptedError(
            in: container,
            debugDescription: "Expected ISO-8601 string or epoch milliseconds"
        )
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(BuddiesDateCoding.formatISO8601(date))
    }

    public static func < (lhs: FlexibleTimestamp, rhs: FlexibleTimestamp) -> Bool {
        lhs.date < rhs.date
    }
}

// MARK: - Generic JSON AST

/// Strongly-typed, `Sendable` JSON value for arbitrary metadata, tool inputs, and details.
public enum JSONValue: Codable, Sendable, Equatable, Hashable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: JSONValue].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value"
            )
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let value):
            try container.encode(value)
        case .int(let value):
            try container.encode(value)
        case .double(let value):
            try container.encode(value)
        case .string(let value):
            try container.encode(value)
        case .array(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        }
    }

    public var isNull: Bool {
        if case .null = self { return true }
        return false
    }

    public var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    public var intValue: Int? {
        if case .int(let value) = self { return value }
        return nil
    }

    public var doubleValue: Double? {
        switch self {
        case .double(let value): return value
        case .int(let value): return Double(value)
        default: return nil
        }
    }

    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    public var objectValue: [String: JSONValue]? {
        if case .object(let value) = self { return value }
        return nil
    }

    public subscript(key: String) -> JSONValue? {
        guard case .object(let dict) = self else { return nil }
        return dict[key]
    }

    public subscript(index: Int) -> JSONValue? {
        guard case .array(let items) = self, items.indices.contains(index) else { return nil }
        return items[index]
    }
}

// MARK: - Core Shared Wire Types (shared/src/generated/wire.ts)

/// Who acts. Wire format: `{ "kind": "owner" }`, `{ "kind": "buddy", "id": "..." }`, or `{ "kind": "system" }`.
public enum Actor: Codable, Sendable, Equatable, Hashable {
    case owner
    case buddy(id: String)
    case system
    case unknown(String)

    private enum CodingKeys: String, CodingKey {
        case kind
        case id
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "owner":
            self = .owner
        case "buddy":
            let id = try container.decode(String.self, forKey: .id)
            self = .buddy(id: id)
        case "system":
            self = .system
        default:
            self = .unknown(kind)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .owner:
            try container.encode("owner", forKey: .kind)
        case .buddy(let id):
            try container.encode("buddy", forKey: .kind)
            try container.encode(id, forKey: .id)
        case .system:
            try container.encode("system", forKey: .kind)
        case .unknown(let raw):
            try container.encode(raw, forKey: .kind)
        }
    }

    public var isOwner: Bool {
        if case .owner = self { return true }
        return false
    }

    public var buddyId: String? {
        if case .buddy(let id) = self { return id }
        return nil
    }

    /// Key used in reactions and actor-keyed maps (`"owner"`, buddy id, `"system"`, or unknown raw kind).
    public var actorKey: String {
        switch self {
        case .owner: return "owner"
        case .buddy(let id): return id
        case .system: return "system"
        case .unknown(let raw): return raw
        }
    }
}

/// Keyset pagination cursor: posts strictly older than `ord`.
public struct Cursor: Codable, Sendable, Equatable, Hashable {
    public var ord: String

    public init(ord: String) {
        self.ord = ord
    }
}

/// Run-level execution override (absent on a run means use the Buddy's saved profile).
public struct RunConfig: Codable, Sendable, Equatable, Hashable {
    public var provider: String
    public var model: String?
    public var reasoningEffort: String?

    public init(provider: String, model: String? = nil, reasoningEffort: String? = nil) {
        self.provider = provider
        self.model = model
        self.reasoningEffort = reasoningEffort
    }
}

/// What a run's turn actually ran on after model-family roll-forward.
public struct RanConfig: Codable, Sendable, Equatable, Hashable {
    public var model: String
    public var reasoningEffort: String?

    public init(model: String, reasoningEffort: String? = nil) {
        self.model = model
        self.reasoningEffort = reasoningEffort
    }
}

/// A Buddy a post wakes. Matches `wire.ts`: `{ buddyId, config? }`.
public struct Mention: Codable, Sendable, Equatable, Hashable {
    public var buddyId: String
    public var config: RunConfig?

    public init(buddyId: String, config: RunConfig? = nil) {
        self.buddyId = buddyId
        self.config = config
    }
}

/// Model selection mode. Wire format: `{ "mode": "default" }` or `{ "mode": "explicit", "modelId": "...", "exact"?: true }`.
public enum ModelSelection: Codable, Sendable, Equatable, Hashable {
    case `default`
    case explicit(modelId: String, exact: Bool? = nil)

    private enum CodingKeys: String, CodingKey {
        case mode
        case modelId
        case exact
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let mode = try container.decode(String.self, forKey: .mode)
        switch mode {
        case "default":
            self = .default
        case "explicit":
            let modelId = try container.decode(String.self, forKey: .modelId)
            let exact = try container.decodeIfPresent(Bool.self, forKey: .exact)
            self = .explicit(modelId: modelId, exact: exact)
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .mode,
                in: container,
                debugDescription: "Unknown ModelSelection mode: \(mode)"
            )
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .default:
            try container.encode("default", forKey: .mode)
        case .explicit(let modelId, let exact):
            try container.encode("explicit", forKey: .mode)
            try container.encode(modelId, forKey: .modelId)
            try container.encodeIfPresent(exact, forKey: .exact)
        }
    }
}

/// Reasoning selection mode. Wire format: `{ "mode": "default" }`, `{ "mode": "disabled" }`, or `{ "mode": "explicit", "effort": "..." }`.
public enum ReasoningSelection: Codable, Sendable, Equatable, Hashable {
    case `default`
    case disabled
    case explicit(effort: String)

    private enum CodingKeys: String, CodingKey {
        case mode
        case effort
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let mode = try container.decode(String.self, forKey: .mode)
        switch mode {
        case "default":
            self = .default
        case "disabled":
            self = .disabled
        case "explicit":
            let effort = try container.decode(String.self, forKey: .effort)
            self = .explicit(effort: effort)
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .mode,
                in: container,
                debugDescription: "Unknown ReasoningSelection mode: \(mode)"
            )
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .default:
            try container.encode("default", forKey: .mode)
        case .disabled:
            try container.encode("disabled", forKey: .mode)
        case .explicit(let effort):
            try container.encode("explicit", forKey: .mode)
            try container.encode(effort, forKey: .effort)
        }
    }
}

/// Canonical conversation configuration. Matches `wire.ts`: `{ provider, model, reasoning }`.
/// Provider ids and effort values pass through verbatim as `String`.
public struct ConversationConfig: Codable, Sendable, Equatable, Hashable {
    public var provider: String
    public var model: ModelSelection
    public var reasoning: ReasoningSelection

    public init(
        provider: String,
        model: ModelSelection = .default,
        reasoning: ReasoningSelection = .default
    ) {
        self.provider = provider
        self.model = model
        self.reasoning = reasoning
    }

    public static func defaultConfig(provider: String = "claude") -> ConversationConfig {
        ConversationConfig(provider: provider, model: .default, reasoning: .default)
    }
}

/// Concrete provider/model/effort resolved against the catalog.
public struct ResolvedExecutionConfig: Codable, Sendable, Equatable, Hashable {
    public var provider: String
    public var modelId: String
    public var reasoningEffort: String?

    public init(provider: String, modelId: String, reasoningEffort: String? = nil) {
        self.provider = provider
        self.modelId = modelId
        self.reasoningEffort = reasoningEffort
    }
}

/// Error detail when a `ConversationConfig` cannot be resolved against the active catalog.
public struct ConfigError: Codable, Sendable, Equatable, Hashable {
    public var code: String
    public var message: String
    public var provider: String?
    public var modelId: String?
    public var validValues: [String]?

    public init(
        code: String,
        message: String,
        provider: String? = nil,
        modelId: String? = nil,
        validValues: [String]? = nil
    ) {
        self.code = code
        self.message = message
        self.provider = provider
        self.modelId = modelId
        self.validValues = validValues
    }
}

/// Tagged resolution state (`shared/src/conversation-config.ts`).
public enum ConfigResolution: Codable, Sendable, Equatable, Hashable {
    case resolved(catalogRevision: String, value: ResolvedExecutionConfig)
    case unavailable(
        catalogRevision: String,
        error: ConfigError,
        lastResolved: ResolvedExecutionConfig? = nil
    )

    private enum CodingKeys: String, CodingKey {
        case status
        case catalogRevision
        case value
        case error
        case lastResolved
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let status = try container.decode(String.self, forKey: .status)
        let catalogRevision = try container.decode(String.self, forKey: .catalogRevision)
        switch status {
        case "resolved":
            let value = try container.decode(ResolvedExecutionConfig.self, forKey: .value)
            self = .resolved(catalogRevision: catalogRevision, value: value)
        case "unavailable":
            let error = try container.decode(ConfigError.self, forKey: .error)
            let lastResolved = try container.decodeIfPresent(
                ResolvedExecutionConfig.self,
                forKey: .lastResolved
            )
            self = .unavailable(
                catalogRevision: catalogRevision,
                error: error,
                lastResolved: lastResolved
            )
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .status,
                in: container,
                debugDescription: "Unknown ConfigResolution status: \(status)"
            )
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .resolved(let catalogRevision, let value):
            try container.encode("resolved", forKey: .status)
            try container.encode(catalogRevision, forKey: .catalogRevision)
            try container.encode(value, forKey: .value)
        case .unavailable(let catalogRevision, let error, let lastResolved):
            try container.encode("unavailable", forKey: .status)
            try container.encode(catalogRevision, forKey: .catalogRevision)
            try container.encode(error, forKey: .error)
            try container.encodeIfPresent(lastResolved, forKey: .lastResolved)
        }
    }

    public var resolvedValue: ResolvedExecutionConfig? {
        switch self {
        case .resolved(_, let value): return value
        case .unavailable(_, _, let lastResolved): return lastResolved
        }
    }
}

/// Config + optimistic revision + resolution state (`shared/src/conversation-config.ts`).
public struct ConversationConfigState: Codable, Sendable, Equatable, Hashable {
    public var config: ConversationConfig
    public var revision: Int
    public var resolution: ConfigResolution

    public init(config: ConversationConfig, revision: Int, resolution: ConfigResolution) {
        self.config = config
        self.revision = revision
        self.resolution = resolution
    }
}

/// Provider-counted token usage for the latest request on a session.
public struct ProviderTurnUsage: Codable, Sendable, Equatable, Hashable {
    public var contextTokens: Int
    public var outputTokens: Int
    public var cachedInputTokens: Int?
    public var cacheWriteTokens: Int?
    public var contextWindow: Int?
    public var observedAt: String

    public init(
        contextTokens: Int,
        outputTokens: Int,
        cachedInputTokens: Int? = nil,
        cacheWriteTokens: Int? = nil,
        contextWindow: Int? = nil,
        observedAt: String
    ) {
        self.contextTokens = contextTokens
        self.outputTokens = outputTokens
        self.cachedInputTokens = cachedInputTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.contextWindow = contextWindow
        self.observedAt = observedAt
    }

    public var observedDate: Date? {
        BuddiesDateCoding.parseISO8601(observedAt)
    }
}

/// Buddy conversation visibility (`wire.ts`).
public enum BuddyVisibility: Codable, Sendable, Equatable, Hashable {
    case foreground
    case background
    case unknown(String)

    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        switch raw {
        case "foreground": self = .foreground
        case "background": self = .background
        default: self = .unknown(raw)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .foreground: try container.encode("foreground")
        case .background: try container.encode("background")
        case .unknown(let raw): try container.encode(raw)
        }
    }
}

/// Worker role (`wire.ts`).
public enum WorkerRole: Codable, Sendable, Equatable, Hashable {
    case work
    case review
    case fix
    case unknown(String)

    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        switch raw {
        case "work": self = .work
        case "review": self = .review
        case "fix": self = .fix
        default: self = .unknown(raw)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .work: try container.encode("work")
        case .review: try container.encode("review")
        case .fix: try container.encode("fix")
        case .unknown(let raw): try container.encode(raw)
        }
    }
}

/// Buddy knowledge scope (`wire.ts`).
public enum KnowledgeScope: Codable, Sendable, Equatable, Hashable {
    case ownerThread(conversationId: String)
    case project(projectId: String)
    case workspace(workspaceId: String)
    case unknown(String)

    private enum CodingKeys: String, CodingKey {
        case kind
        case conversationId
        case projectId
        case workspaceId
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "owner_thread":
            self = .ownerThread(
                conversationId: try container.decode(String.self, forKey: .conversationId)
            )
        case "project":
            self = .project(projectId: try container.decode(String.self, forKey: .projectId))
        case "workspace":
            self = .workspace(workspaceId: try container.decode(String.self, forKey: .workspaceId))
        default:
            self = .unknown(kind)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .ownerThread(let conversationId):
            try container.encode("owner_thread", forKey: .kind)
            try container.encode(conversationId, forKey: .conversationId)
        case .project(let projectId):
            try container.encode("project", forKey: .kind)
            try container.encode(projectId, forKey: .projectId)
        case .workspace(let workspaceId):
            try container.encode("workspace", forKey: .kind)
            try container.encode(workspaceId, forKey: .workspaceId)
        case .unknown(let raw):
            try container.encode(raw, forKey: .kind)
        }
    }
}

/// Buddy context attached to Buddy conversations (`wire.ts`).
public struct BuddyContext: Codable, Sendable, Equatable, Hashable {
    public var knowledgeScope: KnowledgeScope?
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
        knowledgeScope: KnowledgeScope? = nil,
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
