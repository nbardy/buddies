import BuddiesWire
import Foundation
import Observation

/// Resolved header model/effort summary for a conversation.
public struct HeaderModelLabel: Sendable, Equatable {
    public let model: String
    public let effort: String?
    public let isAutoLatest: Bool
    public let fullModelName: String
    public let providerName: String

    public init(
        model: String,
        effort: String?,
        isAutoLatest: Bool,
        fullModelName: String,
        providerName: String
    ) {
        self.model = model
        self.effort = effort
        self.isAutoLatest = isAutoLatest
        self.fullModelName = fullModelName
        self.providerName = providerName
    }

    public var compactLabel: String {
        if let effort, !effort.isEmpty {
            return "\(model) · \(effort)"
        }
        return model
    }

    public var fullLabel: String {
        if let effort, !effort.isEmpty {
            return "\(providerName) · \(fullModelName) · \(effort)"
        }
        return "\(providerName) · \(fullModelName)"
    }
}

/// Pure presentation snapshot of a turn's live/terminal diagnostics.
/// Mirrors `client/src/utils/turn-diagnostics.ts`.
public struct TurnDiagnosticsSnapshot: Sendable, Equatable {
    public enum Tone: Sendable, Equatable {
        case neutral
        case active
        case success
        case warning
        case danger
    }

    public let tone: Tone
    public let label: String
    public let durationText: String?
    public let lastActivityText: String?
    public let reasonText: String?
    public let isSilenceNotice: Bool
    public let isInterruptedByRestart: Bool
    public let isOutOfTokens: Bool

    public init(
        tone: Tone,
        label: String,
        durationText: String?,
        lastActivityText: String?,
        reasonText: String?,
        isSilenceNotice: Bool = false,
        isInterruptedByRestart: Bool = false,
        isOutOfTokens: Bool = false
    ) {
        self.tone = tone
        self.label = label
        self.durationText = durationText
        self.lastActivityText = lastActivityText
        self.reasonText = reasonText
        self.isSilenceNotice = isSilenceNotice
        self.isInterruptedByRestart = isInterruptedByRestart
        self.isOutOfTokens = isOutOfTokens
    }

    public var title: String {
        [label, durationText, lastActivityText, reasonText]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    public static func isNonterminal(_ state: TurnAttemptState) -> Bool {
        switch state {
        case .queued, .starting, .running, .stopping:
            return true
        case .succeeded, .failed, .cancelled, .interrupted:
            return false
        }
    }

    public static func terminalCauseLabel(_ cause: TurnTerminalCause) -> String {
        switch cause {
        case .providerComplete: return "Provider completed"
        case .providerError: return "Provider error"
        case .outOfTokens: return "Out of tokens"
        case .userStop: return "Stopped by user"
        case .processKilled: return "Provider process killed"
        case .processExit: return "Provider process exited"
        case .spawnFailed: return "Provider failed to start"
        case .idleTimeout: return "Idle watchdog: no bridge activity"
        case .bridgeTimeout: return "Turn event bridge stalled"
        case .providerIdleTimeout: return "Provider made no observable progress"
        case .maxRuntimeTimeout: return "Maximum turn runtime reached"
        case .timeout: return "Timeout"
        case .serverRestart: return "Server restarted"
        case .unknown: return "Unknown terminal cause"
        }
    }

    public static func build(
        attempt: TurnAttemptSnapshot?,
        isTurnActive: Bool,
        now: Date = Date()
    ) -> TurnDiagnosticsSnapshot? {
        guard let attempt else { return nil }
        if isTurnActive && !isNonterminal(attempt.state) {
            return nil
        }

        let startedDate = BuddiesDateCoding.parseISO8601(attempt.startedAt ?? attempt.createdAt)
        let terminalDate = attempt.terminalAt.flatMap { BuddiesDateCoding.parseISO8601($0) }
        let lastActivityDate = attempt.lastActivity != nil
            ? attempt.lastActivityAt.flatMap { BuddiesDateCoding.parseISO8601($0) }
            : nil

        let activeState = isNonterminal(attempt.state)
        let durationEnd: Date? = terminalDate ?? (activeState ? now : nil)
        let durationText: String?
        if let startedDate, let durationEnd {
            let elapsed = max(0, durationEnd.timeIntervalSince(startedDate))
            durationText = formatCompactDuration(seconds: elapsed)
        } else {
            durationText = nil
        }

        let lastActivityText = formatActivity(attempt.lastActivity, at: lastActivityDate, now: now)
        let reasonText = attempt.terminalCause.map { terminalCauseLabel($0) }
        let isOutOfTokens = attempt.terminalCause == .outOfTokens
        let isRestart = attempt.state == .interrupted && attempt.terminalCause == .serverRestart
        let errorCauses: Set<TurnTerminalCause> = [
            .providerError,
            .outOfTokens,
            .spawnFailed,
            .processExit,
            .idleTimeout,
            .bridgeTimeout,
            .providerIdleTimeout,
            .maxRuntimeTimeout,
            .timeout,
        ]
        let isError = attempt.state == .failed || attempt.terminalCause.map { errorCauses.contains($0) } == true

        switch attempt.state {
        case .queued:
            return TurnDiagnosticsSnapshot(
                tone: .neutral,
                label: "Queued",
                durationText: durationText,
                lastActivityText: lastActivityText,
                reasonText: reasonText
            )
        case .starting:
            return TurnDiagnosticsSnapshot(
                tone: .active,
                label: "Starting",
                durationText: durationText,
                lastActivityText: lastActivityText,
                reasonText: reasonText
            )
        case .running:
            if let activity = attempt.lastActivity,
               activity.source == .agentCliHeartbeat,
               activity.heartbeat?.phase == "startup" {
                return TurnDiagnosticsSnapshot(
                    tone: .warning,
                    label: "Waiting for output",
                    durationText: durationText,
                    lastActivityText: lastActivityText,
                    reasonText: reasonText
                )
            }
            if let activity = attempt.lastActivity,
               activity.source == .agentCliHeartbeat,
               activity.providerEventType == "silence",
               let silentSeconds = activity.heartbeat?.rawStdoutSilentSeconds {
                let minutes = max(1, Int(silentSeconds / 60))
                return TurnDiagnosticsSnapshot(
                    tone: .warning,
                    label: "No output for \(minutes) min",
                    durationText: durationText,
                    lastActivityText: lastActivityText,
                    reasonText: reasonText,
                    isSilenceNotice: true
                )
            }
            if let activity = attempt.lastActivity,
               activity.source == .nativeSession
                || activity.heartbeat?.nativeSessionAdvanced == true
                || activity.providerEventSource == "codex.native_session" {
                return TurnDiagnosticsSnapshot(
                    tone: .active,
                    label: "Working",
                    durationText: durationText,
                    lastActivityText: lastActivityText,
                    reasonText: reasonText
                )
            }
            return TurnDiagnosticsSnapshot(
                tone: .active,
                label: "Running",
                durationText: durationText,
                lastActivityText: lastActivityText,
                reasonText: reasonText
            )
        case .stopping:
            return TurnDiagnosticsSnapshot(
                tone: .warning,
                label: "Stopping",
                durationText: durationText,
                lastActivityText: lastActivityText,
                reasonText: reasonText
            )
        case .succeeded:
            return TurnDiagnosticsSnapshot(
                tone: .success,
                label: "Completed",
                durationText: durationText,
                lastActivityText: lastActivityText,
                reasonText: reasonText
            )
        case .failed, .cancelled, .interrupted:
            if isRestart {
                return TurnDiagnosticsSnapshot(
                    tone: .warning,
                    label: "Interrupted by restart",
                    durationText: durationText,
                    lastActivityText: lastActivityText,
                    reasonText: reasonText,
                    isInterruptedByRestart: true
                )
            }
            if isError {
                return TurnDiagnosticsSnapshot(
                    tone: .danger,
                    label: isOutOfTokens ? "Out of tokens" : "Failed",
                    durationText: durationText,
                    lastActivityText: lastActivityText,
                    reasonText: reasonText,
                    isOutOfTokens: isOutOfTokens
                )
            }
            return TurnDiagnosticsSnapshot(
                tone: .warning,
                label: "Interrupted",
                durationText: durationText,
                lastActivityText: lastActivityText,
                reasonText: reasonText
            )
        }
    }

    public static func formatCompactDuration(seconds raw: TimeInterval) -> String {
        let total = max(0, Int(raw))
        if total < 60 { return "\(total)s" }
        let minutes = total / 60
        if minutes < 60 { return "\(minutes)m \(total % 60)s" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h \(minutes % 60)m" }
        let days = hours / 24
        return "\(days)d \(hours % 24)h"
    }

    public static func formatRelativeAge(from date: Date, now: Date = Date()) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        if seconds < 5 { return "just now" }
        if seconds < 60 { return "\(seconds)s ago" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m ago" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h ago" }
        return "\(hours / 24)d ago"
    }

    private static func formatActivity(
        _ activity: TurnAttemptActivity?,
        at date: Date?,
        now: Date
    ) -> String? {
        guard let activity, let date else { return nil }
        let age = formatRelativeAge(from: date, now: now)
        if activity.source == .nativeSession
            || activity.heartbeat?.nativeSessionAdvanced == true
            || activity.providerEventSource == "codex.native_session" {
            if let silent = activity.heartbeat?.rawStdoutSilentSeconds, silent >= 0 {
                return "Native progress \(age) · UI silent \(formatCompactDuration(seconds: silent))"
            }
            return "Native progress \(age)"
        }
        switch activity.source {
        case .runtime:
            let event = activity.providerEventType.replacingOccurrences(of: "execution.", with: "")
            return "Runtime \(event) \(age)"
        case .providerEvent:
            if activity.providerEventType == "text.delta" || activity.providerEventType == "tool.use" {
                return "Provider output \(age)"
            }
            return "Provider event \(age)"
        case .agentCliHeartbeat:
            if let silent = activity.heartbeat?.rawStdoutSilentSeconds, silent >= 0 {
                return "Bridge heartbeat \(age) · silent \(formatCompactDuration(seconds: silent))"
            }
            return "Bridge heartbeat \(age)"
        case .nativeSession:
            return "Native progress \(age)"
        case .legacyUnknown:
            return "Legacy activity \(age)"
        }
    }
}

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
    private static let seenMessageIndexStorageKey = "buddies.conversations.seenMessageIndex"

    @ObservationIgnored private let defaults: UserDefaults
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
    /// Persisted 0-based index of the last message seen on this device per conversation.
    public private(set) var seenMessageIndexByConversation: [String: Int] = [:]
    public var lastError: String?

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.seenMessageIndexStorageKey),
           let decoded = try? JSONDecoder().decode([String: Int].self, from: data) {
            self.seenMessageIndexByConversation = decoded
        }
    }

    public static func draftKey(for conversationId: String) -> String {
        "conversation:\(conversationId)"
    }

    // MARK: - Unseen (`NEW`) Tracking

    /// Matches web `hasUnseenAfter`: no stored index means never opened here, which is not unseen.
    public static func hasUnseenAfter(lastSeen: Int?, totalMessages: Int) -> Bool {
        guard totalMessages > 0, let lastSeen else { return false }
        return lastSeen < totalMessages - 1
    }

    public func hasUnseen(conversationId: String) -> Bool {
        let total = messageTotals[conversationId]
            ?? rowById[conversationId]?.messageCount
            ?? details[conversationId]?.row?.messageCount
            ?? messagesByConversation[conversationId]?.count
            ?? 0
        return Self.hasUnseenAfter(
            lastSeen: seenMessageIndexByConversation[conversationId],
            totalMessages: total
        )
    }

    public func markMessagesSeen(conversationId: String, count: Int? = nil) {
        let total = count
            ?? messageTotals[conversationId]
            ?? rowById[conversationId]?.messageCount
            ?? details[conversationId]?.row?.messageCount
            ?? messagesByConversation[conversationId]?.count
            ?? 0
        guard total > 0 else { return }
        let lastIndex = total - 1
        if let existing = seenMessageIndexByConversation[conversationId], lastIndex <= existing {
            return
        }
        seenMessageIndexByConversation[conversationId] = lastIndex
        persistSeenIndexes()
    }

    // MARK: - Active Turn & Header Presentation Helpers

    public func currentSendingMessage(for conversationId: String) -> QueuedMessage? {
        details[conversationId]?.queue.first(where: { $0.status == .sending })
    }

    public func hasActiveTurn(conversationId: String) -> Bool {
        let row = rowById[conversationId] ?? details[conversationId]?.row
        let queue = details[conversationId]?.queue ?? []
        return Self.hasActiveTurn(row: row, queue: queue)
    }

    /// True during any non-idle run state or pre-stream `sending` queue window.
    public static func hasActiveTurn(row: ConversationRow?, queue: [QueuedMessage]) -> Bool {
        if let run = row?.run, run == .running || run == .streaming || run == .queued {
            return true
        }
        return queue.contains(where: { $0.status == .sending })
    }

    public static func familyName(of displayName: String) -> String {
        displayName
            .split(separator: " ")
            .filter { !$0.contains(where: \.isNumber) }
            .joined(separator: " ")
    }

    public func headerModelLabel(
        for conversationId: String,
        providers: [CatalogProvider],
        trimVendorPrefix: Bool = true
    ) -> HeaderModelLabel {
        Self.headerModelLabel(
            row: rowById[conversationId] ?? details[conversationId]?.row,
            detail: details[conversationId],
            providers: providers,
            trimVendorPrefix: trimVendorPrefix
        )
    }

    public static func headerModelLabel(
        row: ConversationRow?,
        detail: ConversationDetail?,
        providers: [CatalogProvider],
        trimVendorPrefix: Bool = true
    ) -> HeaderModelLabel {
        let config = detail?.config.config
        let resolved = detail?.config.resolution.resolvedValue
        let providerId = config?.provider ?? row?.provider ?? ""
        let provider = providers.first(where: { $0.id == providerId })
        let providerName = provider.map { $0.shortName.isEmpty ? $0.displayName : $0.shortName }
            ?? (providerId.isEmpty ? "Model" : providerId)

        let isBuddy: Bool
        if case .buddy = row?.kind {
            isBuddy = true
        } else {
            isBuddy = false
        }

        let resolvedModelId = detail?.latestTurn.observedModel
            ?? resolved?.modelId
            ?? {
                if case let .explicit(id, _) = config?.model { return id }
                return provider?.defaultModelId
            }()

        var isAutoLatest = false
        let rawModelName: String
        if isBuddy, case let .explicit(modelId, exact) = config?.model {
            let named = provider?.models.first(where: { $0.id == modelId })
            let name = named?.displayName ?? modelId
            if exact == true {
                rawModelName = "\(name) (pinned)"
            } else if let supersededId = named?.supersededBy,
                      let latest = provider?.models.first(where: { $0.id == supersededId }) {
                let family = familyName(of: latest.displayName)
                isAutoLatest = true
                rawModelName = "\(latest.displayName) (auto-latest\(family.isEmpty ? "" : " \(family)"))"
            } else {
                rawModelName = name
            }
        } else if let modelId = resolvedModelId, !modelId.isEmpty {
            let matched = provider?.models.first(where: { $0.id == modelId })
            rawModelName = matched?.displayName ?? modelId
        } else {
            rawModelName = provider?.displayName ?? (providerId.isEmpty ? "Model" : providerId)
        }

        let trimmedModelName: String
        if trimVendorPrefix,
           let displayName = provider?.displayName,
           !displayName.isEmpty,
           rawModelName.hasPrefix("\(displayName) ") {
            trimmedModelName = String(rawModelName.dropFirst(displayName.count + 1))
        } else {
            trimmedModelName = rawModelName
        }

        let rawEffort: String?
        switch config?.reasoning {
        case let .explicit(effort):
            rawEffort = effort.isEmpty ? nil : effort
        case .disabled:
            rawEffort = "no reasoning"
        case .default, .none:
            rawEffort = resolved?.reasoningEffort.flatMap { $0.isEmpty ? nil : $0 }
        }
        let formattedEffort = rawEffort.map { value -> String in
            guard let first = value.first else { return value }
            return String(first).uppercased() + value.dropFirst()
        }

        return HeaderModelLabel(
            model: trimmedModelName,
            effort: formattedEffort,
            isAutoLatest: isAutoLatest,
            fullModelName: rawModelName,
            providerName: providerName
        )
    }

    // MARK: - Direct DM Chain & Transcript Helpers

    public func fetchDirectChain(buddyId: String) async throws -> DirectChain {
        guard let httpClient else { throw ConversationCommandError.notConnected }
        return try await httpClient.fetchDirectChain(buddyId: buddyId)
    }

    public func newBuddyDirectChat(
        buddyId: String,
        config: ConversationConfig? = nil,
        message: String? = nil
    ) async throws -> NewDirectChatResponse {
        guard let httpClient else { throw ConversationCommandError.notConnected }
        return try await httpClient.newBuddyDirectChat(
            buddyId: buddyId,
            config: config,
            message: message
        )
    }

    /// Persists the Buddy's default model/provider/reasoning so future `@mention` seats match the DM.
    @discardableResult
    public func updateBuddyDefault(buddyId: String, config: ConversationConfig) async throws -> Buddy {
        guard let httpClient else { throw ConversationCommandError.notConnected }
        let encoded = await httpClient.encodePathSegment(buddyId)
        let modelId: String?
        let modelExact: Bool?
        switch config.model {
        case .default:
            modelId = nil
            modelExact = false
        case let .explicit(id, exact):
            modelId = id
            modelExact = (exact == true)
        }
        let effort: String?
        switch config.reasoning {
        case .default, .disabled:
            effort = nil
        case let .explicit(value):
            effort = value
        }
        let body = BuddyDefaultPatchBody(
            provider: config.provider,
            model: modelId,
            reasoningEffort: effort,
            modelExact: modelExact,
            key: UUID().uuidString
        )
        return try await httpClient.send(
            method: "PATCH",
            path: "/api/buddies/\(encoded)",
            body: body
        )
    }

    public func fetchFullMessages(conversationId: String) async throws -> [ConversationMessage] {
        guard let httpClient else {
            return messagesByConversation[conversationId] ?? []
        }
        let pageSize = 200
        var collected: [ConversationMessage] = []
        var afterSeq = -1
        var lastEpoch: Int?
        var epochResets = 0
        var pagesFetched = 0

        while pagesFetched < 100 {
            pagesFetched += 1
            let page = try await httpClient.fetchMessages(
                conversationId: conversationId,
                afterSeq: afterSeq,
                limit: pageSize
            )
            if let existingEpoch = lastEpoch, page.epoch != existingEpoch {
                guard epochResets < 2 else { break }
                epochResets += 1
                collected.removeAll()
                afterSeq = -1
                lastEpoch = page.epoch
                continue
            }
            lastEpoch = page.epoch
            if page.messages.isEmpty { break }
            collected.append(contentsOf: page.messages)
            afterSeq = page.afterSeq + page.messages.count
            if collected.count >= page.total || page.messages.count < pageSize { break }
        }
        return collected
    }

    public func copyFullTranscript(id: String) async -> String {
        let messages = (try? await fetchFullMessages(conversationId: id)) ?? (messagesByConversation[id] ?? [])
        return Self.formatTranscript(
            row: rowById[id] ?? details[id]?.row,
            detail: details[id],
            messages: messages
        )
    }

    /// Soft-forks a conversation into a new thread pre-seeded with the full transcript draft.
    public func forkConversation(from sourceId: String) async throws -> String {
        let row = rowById[sourceId] ?? details[sourceId]?.row
        let detail = details[sourceId]
        guard let row, let detail else {
            throw ConversationCommandError.missingConversationState(conversationId: sourceId)
        }
        let messages = (try? await fetchFullMessages(conversationId: sourceId))
            ?? (messagesByConversation[sourceId] ?? [])
        let created = try await createConversation(
            workingDirectory: row.cwd,
            config: detail.config.config,
            initialMessage: nil,
            kind: .fork(from: sourceId)
        )
        guard let forkedId = created?.id else {
            throw ConversationCommandError.rejected(code: "fork_failed", message: "Server did not return a forked conversation ID.")
        }
        let draft = Self.buildForkDraft(row: row, detail: detail, messages: messages)
        ComposerDraftStore.shared.save(ComposerDraft(text: draft), for: Self.draftKey(for: forkedId))
        return forkedId
    }

    public static func shortenHomePath(_ path: String) -> String {
        let home = NSHomeDirectory()
        if !home.isEmpty, path == home { return "~" }
        if !home.isEmpty, path.hasPrefix(home + "/") {
            return "~" + path.dropFirst(home.count)
        }
        if let range = path.range(of: #"^/Users/[^/]+(?=/|$)"#, options: .regularExpression) {
            return "~" + path[range.upperBound...]
        }
        return path
    }

    public static func messageTranscriptContent(_ message: ConversationMessage) -> String {
        switch message.body {
        case let .text(text):
            return text
        case let .parts(parts):
            return parts.map { part -> String in
                switch part {
                case let .text(text):
                    return text
                case let .tool(name, input, displayText, _):
                    let summary = (displayText?.isEmpty == false ? displayText! : name)
                    guard let input, !input.isNull else { return summary }
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                    if let data = try? encoder.encode(input),
                       let raw = String(data: data, encoding: .utf8) {
                        return "\(summary)\n\n\(raw)"
                    }
                    return summary
                case let .question(question):
                    let encoder = JSONEncoder()
                    let raw = (try? encoder.encode(question)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
                    return "[Question] \(raw)"
                case let .buddyBuilderResult(event):
                    let encoder = JSONEncoder()
                    let raw = (try? encoder.encode(event)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
                    return "[Buddy Builder result] \(raw)"
                case let .buddyWorkerThread(thread):
                    return "[Buddy worker thread] \(thread.label)"
                case let .expedition(id):
                    return "[Expedition] \(id)"
                case let .swarmLaunch(command):
                    return "[tool call] \(command)"
                case let .unknown(kind):
                    return "Reload the app to see this (\(kind))."
                }
            }.joined(separator: "\n")
        }
    }

    public static func formatTranscript(
        row: ConversationRow?,
        detail: ConversationDetail?,
        messages: [ConversationMessage]
    ) -> String {
        let modelDisplay = detail?.config.resolution.resolvedValue?.modelId
            ?? detail?.latestTurn.observedModel
            ?? "default"
        let headerLines = [
            "Conversation: \(row?.id ?? detail?.id ?? "unknown")",
            "Provider:     \(row?.provider ?? detail?.config.config.provider ?? "unknown")",
            "Model:        \(modelDisplay)",
            "Folder:       \(shortenHomePath(row?.cwd ?? ""))",
            "---",
        ]
        let header = headerLines.joined(separator: "\n")
        let body = messages.map { message -> String in
            let speaker: String
            switch message.role {
            case .user: speaker = "User"
            case .assistant: speaker = "Assistant"
            case .system: speaker = "System"
            }
            return "\(speaker): \(messageTranscriptContent(message))"
        }.joined(separator: "\n\n")
        return body.isEmpty ? header : "\(header)\n\n\(body)"
    }

    public static func buildForkDraft(
        row: ConversationRow?,
        detail: ConversationDetail?,
        messages: [ConversationMessage]
    ) -> String {
        [
            formatTranscript(row: row, detail: detail, messages: messages),
            "",
            "Continue the original objective from this fork.",
        ].joined(separator: "\n")
    }

    public static func lastUserMessageText(in messages: [ConversationMessage]) -> String? {
        for message in messages.reversed() where message.role == .user {
            let text = message.body.plainText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { return text }
        }
        return nil
    }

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
        var removedSeen = false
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
            if seenMessageIndexByConversation.removeValue(forKey: id) != nil {
                removedSeen = true
            }
        }
        if removedAny {
            rebuildSortedRows()
        }
        if removedSeen {
            persistSeenIndexes()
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

    private func persistSeenIndexes() {
        if let data = try? JSONEncoder().encode(seenMessageIndexByConversation) {
            defaults.set(data, forKey: Self.seenMessageIndexStorageKey)
        }
    }
}

/// Encodes nullable fields explicitly as JSON `null` so `PATCH /api/buddies/{id}` clears them.
private struct BuddyDefaultPatchBody: Encodable {
    let provider: String?
    let model: String?
    let reasoningEffort: String?
    let modelExact: Bool?
    let key: String

    enum CodingKeys: String, CodingKey {
        case provider
        case model
        case reasoningEffort
        case modelExact
        case key
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        if let provider {
            try container.encode(provider, forKey: .provider)
        } else {
            try container.encodeNil(forKey: .provider)
        }
        if let model {
            try container.encode(model, forKey: .model)
        } else {
            try container.encodeNil(forKey: .model)
        }
        if let reasoningEffort {
            try container.encode(reasoningEffort, forKey: .reasoningEffort)
        } else {
            try container.encodeNil(forKey: .reasoningEffort)
        }
        if let modelExact {
            try container.encode(modelExact, forKey: .modelExact)
        }
        try container.encode(key, forKey: .key)
    }
}
