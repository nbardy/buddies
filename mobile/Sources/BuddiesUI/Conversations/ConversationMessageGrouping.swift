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

        var isHelperRequest: Bool {
            name == "invoke_subagent" || name == "spawn_agent"
        }

        var failed: Bool {
            switch status?.lowercased() {
            case "error", "failed": true
            default: false
            }
        }

        var title: String {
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

        // One control per reply. The 32 calls in a Gemini DM filled the screen even
        // after grouping. Preserve their places among prose and receipts on expansion.
        public var activitySummary: String? {
            var count = 0, helpers = 0, failures = 0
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
            if failures > 0 { parts.append("\(failures) failed") }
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

    /// Folds consecutive `.assistant` messages into a single reply and merges adjacent `.tool`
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
