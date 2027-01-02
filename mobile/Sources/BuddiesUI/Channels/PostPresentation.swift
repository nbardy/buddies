import BuddiesCore
import BuddiesWire
import Foundation
import SwiftUI

/// Classified purpose label for a post (`channel-data.ts` `postPurposeLabel`).
/// Unknown non-empty purposes are preserved as `.labelled` with underscores replaced by spaces.
public enum PostPurposeLabel: Equatable, Sendable {
    case none
    case hidden(String)
    case labelled(String)

    public static func classify(_ purpose: String?) -> PostPurposeLabel {
        guard let raw = purpose?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return .none
        }
        // Two failures each showed both a badge and a failure heading. The inline
        // explanation already labels the post. Guard: quotaRetry.
        if raw == "reply" || raw == "reply_failed" || raw == "host_command" || raw.hasPrefix("expedition") {
            return .hidden(raw)
        }
        return .labelled(raw.replacingOccurrences(of: "_", with: " "))
    }

    public var text: String? {
        switch self {
        case .none, .hidden: nil
        case .labelled(let text): text
        }
    }
}

/// Request lifecycle badge matching `REQUEST_LABEL` in `client/src/components/buddies/BuddyMessages.tsx`.
/// Web renders this in DM/request panels only, not on ordinary channel rows.
public enum PostRequestBadge: Equatable, Sendable {
    case awaiting
    case answered
    case cancelled
    case failed
    case unknown(String)

    public static func from(_ state: RequestState) -> PostRequestBadge? {
        switch state {
        case .none: nil
        case .awaiting: .awaiting
        case .answered: .answered
        case .cancelled: .cancelled
        case .failed: .failed
        case .unknown(let raw): .unknown(raw)
        }
    }

    public var label: String {
        switch self {
        case .awaiting: "Awaiting an answer"
        case .answered: "Answered"
        case .cancelled: "Cancelled"
        case .failed: "Failed"
        case .unknown(let raw): raw.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }
}

/// Post failure classification and harness-retry matcher ported from `shared/src/harness-retry.ts`.
public enum PostFailure {
    public enum Kind: Equatable, Sendable {
        case none
        case replyFailed(retryable: Bool)
        case requestFailed
    }

    public static func kind(for post: Post) -> Kind {
        if post.purpose == "reply_failed" {
            return .replyFailed(retryable: isHarnessRetryFailure(post.body))
        }
        if case .failed = post.request {
            return .requestFailed
        }
        return .none
    }

    public static func isFailed(_ post: Post) -> Bool {
        kind(for: post) != .none
    }

    public static func detailMessage(from body: String) -> String {
        let detail = body.replacingOccurrences(
            of: #"^Couldn[’']t reply:\s*(?:error:\s*)?"#,
            with: "",
            options: .regularExpression
        )
        // Older messages only recorded the missing post. Don't infer quota from that.
        if detail == "the turn ended without a channel post" {
            return "The turn ended without a post. No reason was recorded."
        }
        return detail
    }

    public static func isOutOfTokensFailure(_ text: String) -> Bool {
        text.range(of: #"out_of_tokens|out of tokens"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    public static func isHarnessRetryFailure(_ text: String) -> Bool {
        if isOutOfTokensFailure(text) { return true }
        let patterns = [
            #"you['’]ve hit your weekly limit"#,
            // Older Gemini turns hit quota but reported only the missing channel post.
            #"\bGemini individual quota reached\b"#,
            #"^(?:Couldn['’]t reply: )?the turn ended without a channel post(?: — last output: .+)?$"#,
            #"could not decide whether to reply"#,
            #"Model is unavailable for"#,
            #"at capacity"#,
            #"completed the turn with reason:\s*error"#,
            #"not supported when using"#,
            #"provider|workspace routing discovery|reconnect|timed? ?out|connection|network"#,
            #"spawn_failed"#,
        ]
        return patterns.contains { pattern in
            text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
        }
    }
}

/// Canonical web permalink builder matching `client/src/components/buddies/channel-link.ts`.
public enum PostPermalink {
    public static func path(workspaceId: String, post: Post) -> String {
        var items = [URLQueryItem(name: "channel", value: post.channelId)]
        if let rootId = post.rootId, !rootId.isEmpty {
            items.append(URLQueryItem(name: "thread", value: rootId))
            items.append(URLQueryItem(name: "post", value: post.id))
        } else {
            items.append(URLQueryItem(name: "thread", value: post.id))
        }
        var components = URLComponents()
        // URLComponents percent-encodes path segments itself; pre-encoding would double-escape.
        components.path = "/buddies/workspaces/\(workspaceId)/channels"
        components.queryItems = items
        return components.string ?? "/buddies/workspaces/\(workspaceId)/channels"
    }

    public static func string(workspaceId: String, post: Post, baseURL: URL?) -> String {
        let relative = path(workspaceId: workspaceId, post: post)
        guard let baseURL, let absolute = URL(string: relative, relativeTo: baseURL)?.absoluteURL else {
            return relative
        }
        return absolute.absoluteString
    }
}

/// Grouping predicate matching `channel-data.ts` `channelRows`: author, conversationId, and 5-minute window.
public enum PostGrouping {
    public static let windowSeconds: TimeInterval = 300

    public static func isContinuation(previous: Post?, current: Post) -> Bool {
        guard let previous else { return false }
        guard previous.author == current.author else { return false }
        // Two conversations running as the same Buddy must never visually merge.
        guard previous.conversationId == current.conversationId else { return false }
        guard let prevDate = previous.createdDate, let currDate = current.createdDate else {
            return false
        }
        return isContinuation(from: prevDate, to: currDate)
    }

    static func isContinuation(from previous: Date, to current: Date) -> Bool {
        (0..<windowSeconds).contains(current.timeIntervalSince(previous))
    }
}

/// Summary projection for `workerParentRunId` / `workerStatuses` posts (`WorkersStarted.tsx`).
public enum PostWorkers {
    public struct StatusCount: Equatable, Sendable {
        public let status: RunStatus
        public let label: String
        public let count: Int
    }

    public struct Summary: Equatable, Sendable {
        public let title: String
        public let breakdown: String?
        public let counts: [StatusCount]
    }

    public static func label(for status: RunStatus) -> String {
        switch status {
        case .queued: "queued"
        case .running: "running"
        case .cancelRequested: "cancel requested"
        case .complete: "complete"
        case .failed: "failed"
        case .cancelled: "cancelled"
        case .unknown(let raw): raw.replacingOccurrences(of: "_", with: " ")
        }
    }

    public static func summary(label text: String, statuses: [RunStatus]?) -> Summary {
        let states = statuses ?? []
        let title: String
        if states.isEmpty {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            title = trimmed.isEmpty ? "Workers started" : trimmed
        } else {
            title = "I started \(states.count) worker\(states.count == 1 ? "" : "s")"
        }

        var order: [String] = []
        var byLabel: [String: (status: RunStatus, count: Int)] = [:]
        for status in states {
            let name = Self.label(for: status)
            if byLabel[name] == nil {
                order.append(name)
                byLabel[name] = (status, 0)
            }
            byLabel[name]?.count += 1
        }
        let counts = order.compactMap { name -> StatusCount? in
            guard let entry = byLabel[name] else { return nil }
            return StatusCount(status: entry.status, label: name, count: entry.count)
        }
        let breakdown = counts.isEmpty
            ? nil
            : counts.map { "\($0.count) \($0.label)" }.joined(separator: ", ")
        return Summary(title: title, breakdown: breakdown, counts: counts)
    }
}

/// Optional host bridge supplied by feed/thread screens so `PostRowView` can resolve thread
/// seats, check conversation availability, build full permalinks, and surface mutation errors inline.
@MainActor
public struct PostRowHost {
    public let workspaceId: String
    public let connection: AppConnectionStore

    public init(workspaceId: String, connection: AppConnectionStore) {
        self.workspaceId = workspaceId
        self.connection = connection
    }

    public var catalog: ProviderCatalog? {
        connection.providerCatalog
    }

    /// Every Buddy's current name, archived and other workspaces' included, so an @mention
    /// renders as the Buddy is called now rather than the link text written at post time.
    public var buddyNames: [String: String] {
        ChannelFeedHelpers.allBuddyNames(connection: connection)
    }

    public var baseURL: URL? {
        connection.activeProfile?.baseURL
    }

    public func isConversationAvailable(_ conversationId: String) -> Bool {
        connection.conversationsStore.rowById[conversationId] != nil
    }

    public func conversationTooltip(for conversationId: String) -> String {
        guard isConversationAvailable(conversationId) else {
            return "Conversation settings unavailable"
        }
        guard let detail = connection.conversationsStore.details[conversationId] else {
            return "Open conversation \(String(conversationId.prefix(8)))"
        }
        let resolved: ResolvedExecutionConfig?
        switch detail.config.resolution {
        case .resolved(_, let value):
            resolved = value
        case .unavailable(_, _, let lastResolved):
            resolved = lastResolved
        }
        let config = detail.config.config
        let modelName: String? = switch config.model {
        case .explicit(let modelId, _): modelId
        case .default: resolved?.modelId
        }
        let effortLabel: String = switch config.reasoning {
        case .disabled: "Disabled"
        case .explicit(let effort): effort
        case .default: resolved?.reasoningEffort.map { "\($0) (default)" } ?? "Provider default"
        }
        var lines = [
            "Conversation settings",
            "Harness · \(config.provider)",
            "Model · \(modelName ?? "Provider default")\(config.model == .default && modelName != nil ? " (default)" : "")",
            "Effort · \(effortLabel)",
        ]
        if let observed = detail.latestTurn.observedModel, observed != modelName {
            lines.append("Latest reported model · \(observed)")
        }
        return lines.joined(separator: "\n")
    }

    public func seats(for rootId: String) -> ThreadSeatsState {
        connection.channelsStore.seats(for: rootId)
    }

    public func loadSeats(rootId: String) {
        Task { await connection.channelsStore.loadSeats(rootId: rootId) }
    }

    public func resolvedSeedConfig(for post: Post, authorBuddy: Buddy?) -> ConversationConfig? {
        let rootId = post.rootId ?? post.id
        let state = seats(for: rootId)
        if let authorBuddy {
            if let resolved = MentionReplyChoice.resolve(
                buddy: authorBuddy,
                picks: [:],
                seats: state,
                catalog: catalog
            ).config {
                return resolved
            }
        }
        if case .loaded(let loadedSeats) = state,
           let buddyId = post.author.buddyId,
           let seat = loadedSeats.first(where: { $0.buddyId == buddyId }) {
            return seat.config
        }
        return nil
    }

    public func isThreadResponding(channelId: String, rootId: String) -> Bool {
        connection.channelsStore.channelResponses(for: channelId).contains { $0.threadRootId == rootId }
    }

    public func isRetryPending(for post: Post) -> Bool {
        guard case .buddy(let buddyId) = post.author else { return false }
        let rootId = post.rootId ?? post.id
        return connection.channelsStore.channelResponses(for: post.channelId).contains {
            $0.threadRootId == rootId && $0.buddyId == buddyId
        }
    }

    public func permalink(for post: Post) -> String {
        PostPermalink.string(workspaceId: workspaceId, post: post, baseURL: baseURL)
    }

    public func retryReply(post: Post, config: ConversationConfig) async throws {
        try await connection.channelsStore.retryReplyOrThrow(
            postId: post.id,
            channelId: post.channelId,
            config: config
        )
    }

    public func toggleReaction(post: Post, emoji: String, currentlyActive: Bool) async throws {
        try await connection.channelsStore.toggleReactionOrThrow(
            postId: post.id,
            channelId: post.channelId,
            emoji: emoji,
            currentlyActive: currentlyActive
        )
    }
}
