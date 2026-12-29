import BuddiesWire
import Foundation

// MARK: - Assistant Author & Consecutive Message Grouping

/// Pure transcript presentation helpers mirroring desktop's `groupMessageRange`
/// (`client/src/utils/chat-message-groups.ts`) and `ConversationListView.avatarName`.
///
/// Fix-guard (2026-12-29, IMG_4393):
/// 1. `ConversationDetailView` previously passed `displayTitle` (`row.label`, which on delivery
///    seats was `"New posts in threads you follow, oldest first:..."`) as every assistant card's
///    `authorLabel` and `AvatarView` seed.
/// 2. Codex emits each `exec` tool call as its own `role == .assistant` message; rendering each
///    separately produced stacked cards that looked like empty mid-turn interruptions.
public enum ConversationTranscriptPresentation {
    public struct AuthorIdentity: Equatable, Sendable {
        public let id: String
        public let name: String

        public init(id: String, name: String) {
            self.id = id
            self.name = name
        }
    }

    public struct ToolCallItem: Equatable, Sendable {
        public let name: String
        public let input: JSONValue?
        public let displayText: String?
        public let status: String?

        public var isHelperRequest: Bool {
            name == "invoke_subagent" || name == "spawn_agent"
        }

        public var failed: Bool {
            switch status?.lowercased() {
            case "error", "failed": true
            default: false
            }
        }

        public var title: String {
            if isHelperRequest { return "Request subagent" }
            let action = name.components(separatedBy: "__").last ?? name
            let label = action.replacingOccurrences(of: "_", with: " ")
            return label.prefix(1).uppercased() + label.dropFirst()
        }

        public init(name: String, input: JSONValue?, displayText: String?, status: String?) {
            self.name = name
            self.input = input
            self.displayText = displayText
            self.status = status
        }
    }

    public enum AssistantSegment: Equatable, Sendable {
        case content(ContentPart)
        case toolCalls([ToolCallItem])
    }

    public struct AssistantGroup: Equatable, Sendable {
        public let firstIndex: Int
        public let segments: [AssistantSegment]
        public let proseForSpeech: String
        public let timestamp: FlexibleTimestamp
        public let completionReason: CompletionReason?

        /// Single-line activity disclosure summary per reply (matches flattened DM / Channel rhythm).
        /// Preserves tool call positions among prose and receipts when expanded.
        public var activitySummary: String? {
            var count = 0
            var helpers = 0
            var failures = 0
            for case let .toolCalls(tools) in segments {
                count += tools.count
                for tool in tools {
                    if tool.isHelperRequest { helpers += 1 }
                    if tool.failed { failures += 1 }
                }
            }
            guard count > 0 else { return nil }
            var parts = [count == 1 ? "1 tool call" : "\(count) tool calls"]
            if helpers > 0 {
                parts.append(helpers == 1 ? "1 subagent request" : "\(helpers) subagent requests")
            }
            if failures > 0 {
                parts.append("\(failures) failed")
            }
            return parts.joined(separator: " · ")
        }

        public init(
            firstIndex: Int,
            segments: [AssistantSegment],
            proseForSpeech: String,
            timestamp: FlexibleTimestamp,
            completionReason: CompletionReason?
        ) {
            self.firstIndex = firstIndex
            self.segments = segments
            self.proseForSpeech = proseForSpeech
            self.timestamp = timestamp
            self.completionReason = completionReason
        }
    }

    public enum MessageGroup: Equatable, Sendable {
        case single(index: Int, message: ConversationMessage)
        case assistant(AssistantGroup)

        public var id: String {
            switch self {
            case let .single(index, _):
                return "msg-\(index)"
            case let .assistant(group):
                return "assistant-\(group.firstIndex)"
            }
        }

        public var date: Date {
            switch self {
            case let .single(_, message): message.timestamp.date
            case let .assistant(group): group.timestamp.date
            }
        }
    }

    /// Day separator predicate matching `ChannelFeedHelpers.shouldShowDaySeparator`.
    public static func shouldShowDaySeparator(
        previous: MessageGroup?,
        current: MessageGroup,
        calendar: Calendar = .current
    ) -> Bool {
        guard let previous else { return true }
        return !calendar.isDate(previous.date, inSameDayAs: current.date)
    }

    /// Continuation grouping for consecutive user messages within 5 minutes (same 300s window as `PostGrouping`).
    public static func isContinuation(previous: MessageGroup?, current: MessageGroup) -> Bool {
        guard case let .single(_, prev) = previous,
              case let .single(_, curr) = current,
              prev.role == .user, curr.role == .user else {
            return false
        }
        return curr.timestamp.date.timeIntervalSince(prev.timestamp.date) < PostGrouping.windowSeconds
    }

    // Pattern: pure-core (docs/patterns.md#pure-core)
    // Two quota-limited DMs were recorded as successes with no assistant message.
    // Guard: unansweredDirectMessage. Never replay a background prompt or a stopped turn.
    public static func retryMessage(
        row: ConversationRow, attempt: TurnAttemptSnapshot?, messages: [ConversationMessage]
    ) -> String? {
        // A wake shares the DM queue. Never resend it, recovery markers, or a turn
        // that already ran a tool or produced a partial answer.
        guard case .buddy(_, _, .foreground) = row.kind, row.run == .idle,
              let attempt, attempt.conversationId == row.id, attempt.queueMessageId != nil,
              attempt.terminalCause != .userStop,
              let owner = messages.last(where: { $0.role != .system }), owner.role == .user,
              case let .text(text) = owner.body, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !text.hasPrefix("Wake-up check:"), !text.hasPrefix("[Buddy context recovery failed;"),
              let started = BuddiesDateCoding.parseISO8601(attempt.createdAt),
              let ended = attempt.terminalAt.flatMap(BuddiesDateCoding.parseISO8601) else { return nil }

        switch attempt.state {
        case .succeeded:
            // Older Gemini servers dropped the diagnostic. Only attribute an unanswered
            // transcript tail to this attempt when its recorded timestamp is inside the turn.
            guard row.provider == "gemini", attempt.terminalCause == .providerComplete,
                  messages.last?.role == .user, owner.timestamp.date >= started, owner.timestamp.date <= ended
            else { return nil }
        case .failed, .interrupted:
            // Live echo precedes attempt creation and a failed spawn's durable echo follows
            // termination. Exclude unrelated older inputs when only a failure note loaded.
            guard owner.timestamp.date >= started.addingTimeInterval(-2),
                  owner.timestamp.date <= ended.addingTimeInterval(2) else { return nil }
        case .queued, .starting, .running, .stopping, .cancelled:
            return nil
        }
        return text
    }

    /// Resolves the author identity for assistant bubbles. Never falls back to `row.label`
    /// (which is a user prompt or delivery envelope, never an author name).
    public static func assistantAuthor(
        row: ConversationRow?,
        buddyName: String?,
        providerName: String?
    ) -> AuthorIdentity {
        let trimmedBuddy = buddyName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedProvider = providerName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let providerId = row?.provider.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedProvider = (trimmedProvider?.isEmpty == false ? trimmedProvider : nil)
            ?? (!providerId.isEmpty ? providerId : nil)

        switch row?.kind {
        case let .buddy(buddyId, _, _):
            let name = (trimmedBuddy?.isEmpty == false ? trimmedBuddy : nil) ?? "Buddy"
            return AuthorIdentity(id: buddyId, name: name)
        case .builder:
            return AuthorIdentity(id: "builder", name: "Buddy Builder")
        case .worker:
            let name = resolvedProvider ?? "Worker"
            return AuthorIdentity(id: providerId.isEmpty ? "worker" : providerId, name: name)
        case .chat, .unknown, .none:
            let name = resolvedProvider ?? "Assistant"
            return AuthorIdentity(id: providerId.isEmpty ? "assistant" : providerId, name: name)
        }
    }

    /// Strips legacy and current delivery-envelope headers from a conversation's navigation title
    /// when `row.label` came from a pre-hygiene ingest record.
    public static func cleanNavigationTitle(_ raw: String, fallback: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return fallback }
        if trimmed.hasPrefix("New posts in threads you follow") || trimmed.hasPrefix("New posts in this thread") {
            return fallback
        }
        return trimmed
    }

    /// Folds consecutive `.assistant` messages into a single card and merges adjacent `.tool`
    /// parts (across message boundaries too) into one `.toolCalls` segment, omitting empty
    /// whitespace-only text parts.
    public static func groupMessages(_ messages: [ConversationMessage]) -> [MessageGroup] {
        var groups: [MessageGroup] = []
        var index = 0

        while index < messages.count {
            let msg = messages[index]
            guard msg.role == .assistant else {
                groups.append(.single(index: index, message: msg))
                index += 1
                continue
            }

            let firstIndex = index
            var segments: [AssistantSegment] = []
            var pendingTools: [ToolCallItem] = []
            var proseChunks: [String] = []
            var lastTimestamp = msg.timestamp
            var notableReason: CompletionReason?

            func flushTools() {
                if !pendingTools.isEmpty {
                    segments.append(.toolCalls(pendingTools))
                    pendingTools.removeAll(keepingCapacity: true)
                }
            }

            while index < messages.count, messages[index].role == .assistant {
                let current = messages[index]
                lastTimestamp = current.timestamp
                if let reason = current.completionReason, reason != .success {
                    notableReason = reason
                }

                switch current.body {
                case let .text(text):
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        flushTools()
                        segments.append(.content(.text(text)))
                        proseChunks.append(trimmed)
                    }
                case let .parts(parts):
                    for part in parts {
                        switch part {
                        case let .tool(name, input, displayText, status):
                            pendingTools.append(
                                ToolCallItem(
                                    name: name,
                                    input: input,
                                    displayText: displayText,
                                    status: status
                                )
                            )
                        case let .text(text):
                            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !trimmed.isEmpty {
                                flushTools()
                                segments.append(.content(.text(text)))
                                proseChunks.append(trimmed)
                            }
                        default:
                            flushTools()
                            segments.append(.content(part))
                        }
                    }
                }
                index += 1
            }

            flushTools()

            // Skip completely empty assistant placeholders unless they carry a non-success badge.
            if segments.isEmpty && notableReason == nil {
                continue
            }

            groups.append(
                .assistant(
                    AssistantGroup(
                        firstIndex: firstIndex,
                        segments: segments,
                        proseForSpeech: proseChunks.joined(separator: "\n\n"),
                        timestamp: lastTimestamp,
                        completionReason: notableReason
                    )
                )
            )
        }

        return groups
    }
}
