import BuddiesWire
import Foundation

// MARK: - Snapshot Order & Sticky Unread State

/// One thread card's stabilized display state during a single Threads inbox visit.
/// Matches `ThreadCard` in `client/src/components/buddies/threads-view.ts`.
public struct ThreadCardSnapshot: Sendable, Equatable, Identifiable {
    public let thread: FollowedThread
    /// Replies currently displayed under the fold, oldest first; never shrinks mid-visit.
    public let posts: [Post]
    /// Replies still folded behind `"View N previous replies"`.
    public let hiddenCount: Int
    /// Reply IDs that arrived as unread during this visit.
    public let stickyUnreadReplyIDs: Set<String>
    /// Whether this card carries the subtle unread tint during this visit.
    public let isStickyUnread: Bool

    public var id: String { thread.root.id }

    public init(
        thread: FollowedThread,
        posts: [Post],
        hiddenCount: Int,
        stickyUnreadReplyIDs: Set<String>,
        isStickyUnread: Bool
    ) {
        self.thread = thread
        self.posts = posts
        self.hiddenCount = hiddenCount
        self.stickyUnreadReplyIDs = stickyUnreadReplyIDs
        self.isStickyUnread = isStickyUnread
    }
}

/// Keeps the Threads inbox list order, shown reply tails, and unread tints stable for the
/// duration of a visit (matching `holdThreads` in `client/src/components/buddies/threads-view.ts`).
///
/// - Background refreshes keep existing threads in place, append brand-new threads at the end,
///   and increment `pendingUpdateCount` when another author posts or a new thread appears.
/// - Marking a thread read never shrinks its shown tail or clears its sticky unread tint mid-visit.
/// - Calling ``applyRefresh(with:)`` re-sorts to the latest server order and clears the update pill.
public struct ThreadsSnapshotOrder: Sendable, Equatable {
    public private(set) var orderedIDs: [String] = []
    public private(set) var stickyUnreadThreadIDs: Set<String> = []
    public private(set) var pendingUpdateCount: Int = 0
    public private(set) var hasInitialSnapshot: Bool = false
    public private(set) var heldRepliesByThreadID: [String: [Post]] = [:]
    public private(set) var stickyUnreadReplyIDsByThreadID: [String: Set<String>] = [:]

    private var baselineThreadIDs: Set<String> = []
    private var baselineReplyIDsByThreadID: [String: Set<String>] = [:]

    public init() {}

    /// Total unread replies tracked across visible cards during this visit.
    public var newRepliesCount: Int {
        orderedIDs.reduce(0) { sum, id in
            sum + (stickyUnreadReplyIDsByThreadID[id]?.count ?? 0)
        }
    }

    /// Incorporates a background refresh while keeping card positions, tails, and unread tints stable.
    @discardableResult
    public mutating func update(with latest: [FollowedThread]) -> [ThreadCardSnapshot] {
        reconcile(with: latest, resort: !hasInitialSnapshot)
    }

    /// Explicitly applies the latest server order and clears `pendingUpdateCount`
    /// (called when the user taps `"N threads updated · Show"` or pulls to refresh).
    @discardableResult
    public mutating func applyRefresh(with latest: [FollowedThread]) -> [ThreadCardSnapshot] {
        reconcile(with: latest, resort: true)
    }

    /// Records a reply just sent by the owner from an inline card composer so it renders
    /// immediately and does not falsely trigger the `"N threads updated"` pill.
    public mutating func recordLocalOwnerReply(_ post: Post, rootId: String) {
        let existing = heldRepliesByThreadID[rootId] ?? []
        heldRepliesByThreadID[rootId] = Self.mergeOldestFirst(existing: existing, incoming: [post])
        baselineReplyIDsByThreadID[rootId, default: []].insert(post.id)
    }

    /// Resets snapshot state for a fresh visit (for example, after switching project scope).
    public mutating func reset() {
        orderedIDs = []
        stickyUnreadThreadIDs = []
        pendingUpdateCount = 0
        hasInitialSnapshot = false
        heldRepliesByThreadID = [:]
        stickyUnreadReplyIDsByThreadID = [:]
        baselineThreadIDs = []
        baselineReplyIDsByThreadID = [:]
    }

    private mutating func reconcile(with latest: [FollowedThread], resort: Bool) -> [ThreadCardSnapshot] {
        // Don't lock in an empty snapshot before the first real load arrives, or every
        // thread in the initial response would falsely count toward "N threads updated".
        if latest.isEmpty && !hasInitialSnapshot {
            return []
        }

        var byID: [String: FollowedThread] = [:]
        byID.reserveCapacity(latest.count)
        var serverOrder: [String] = []
        serverOrder.reserveCapacity(latest.count)

        for thread in latest {
            let id = thread.root.id
            if byID[id] == nil {
                serverOrder.append(id)
            }
            byID[id] = thread
        }

        let nextOrder: [String]
        if resort {
            nextOrder = serverOrder
        } else {
            let kept = orderedIDs.filter { byID[$0] != nil }
            let keptSet = Set(kept)
            let appended = serverOrder.filter { !keptSet.contains($0) }
            nextOrder = kept + appended
        }

        var nextHeld: [String: [Post]] = [:]
        var nextStickyReplies: [String: Set<String>] = [:]
        var nextStickyThreads: Set<String> = []
        var nextBaselineReplies: [String: Set<String>] = [:]
        var updatedCount = 0
        var snapshots: [ThreadCardSnapshot] = []
        snapshots.reserveCapacity(nextOrder.count)

        for id in nextOrder {
            guard let thread = byID[id] else { continue }
            let incomingPosts = Self.tailPosts(of: thread.tail)
            let previousPosts = resort ? [] : (heldRepliesByThreadID[id] ?? [])
            let mergedPosts = Self.mergeOldestFirst(existing: previousPosts, incoming: incomingPosts)
            nextHeld[id] = mergedPosts

            var stickyReplies = resort ? Set<String>() : (stickyUnreadReplyIDsByThreadID[id] ?? [])
            if case .unread(_, let unreadPosts) = thread.tail {
                for post in unreadPosts {
                    stickyReplies.insert(post.id)
                }
            }
            nextStickyReplies[id] = stickyReplies

            let wasStickyUnread = !resort && stickyUnreadThreadIDs.contains(id)
            let isStickyUnread = thread.isUnread || wasStickyUnread || !stickyReplies.isEmpty
            if isStickyUnread {
                nextStickyThreads.insert(id)
            }

            if resort {
                nextBaselineReplies[id] = Set(mergedPosts.map(\.id))
            } else {
                let baselineSeen = baselineReplyIDsByThreadID[id]
                let grew = !baselineThreadIDs.contains(id)
                    || baselineSeen == nil
                    || mergedPosts.contains { post in
                        !post.author.isOwner && !(baselineSeen?.contains(post.id) ?? false)
                    }
                if grew {
                    updatedCount += 1
                }
            }

            snapshots.append(
                ThreadCardSnapshot(
                    thread: thread,
                    posts: mergedPosts,
                    hiddenCount: max(0, thread.replies - mergedPosts.count),
                    stickyUnreadReplyIDs: stickyReplies,
                    isStickyUnread: isStickyUnread
                )
            )
        }

        orderedIDs = nextOrder
        heldRepliesByThreadID = nextHeld
        stickyUnreadReplyIDsByThreadID = nextStickyReplies
        stickyUnreadThreadIDs = nextStickyThreads
        hasInitialSnapshot = true

        if resort {
            baselineThreadIDs = Set(nextOrder)
            baselineReplyIDsByThreadID = nextBaselineReplies
            pendingUpdateCount = 0
        } else {
            pendingUpdateCount = updatedCount
        }

        return snapshots
    }

    private static func tailPosts(of tail: ThreadTail) -> [Post] {
        switch tail {
        case .unread(_, let posts), .caughtUp(_, let posts):
            return posts
        case .unknown:
            return []
        }
    }

    private static func mergeOldestFirst(existing: [Post], incoming: [Post]) -> [Post] {
        var byID: [String: Post] = [:]
        byID.reserveCapacity(existing.count + incoming.count)
        for post in existing {
            byID[post.id] = post
        }
        // Incoming wins on ID collision so edits and reactions stay fresh.
        for post in incoming {
            byID[post.id] = post
        }
        return byID.values.sorted { lhs, rhs in
            if lhs.ord != rhs.ord {
                return lhs.ord < rhs.ord
            }
            return lhs.id < rhs.id
        }
    }
}

// MARK: - Participants Formatting

/// Formats thread participants as `"Lead, Designer and you"`, matching
/// `participantNames` + `joinNames` in `client/src/components/buddies/threads-view.ts`.
public func formatParticipantsList(
    participants: [Actor],
    buddyNames: [String: String],
    ownerLabel: String = "you"
) -> String {
    var seenBuddyIDs = Set<String>()
    var names: [String] = []
    names.reserveCapacity(participants.count)

    var includesOwner = false
    for actor in participants {
        switch actor {
        case .buddy(let id):
            guard seenBuddyIDs.insert(id).inserted else { continue }
            names.append(buddyNames[id] ?? id)
        case .owner:
            includesOwner = true
        case .system, .unknown:
            continue
        }
    }

    if includesOwner {
        names.append(ownerLabel)
    }

    switch names.count {
    case 0:
        return ""
    case 1:
        return names[0]
    case 2:
        return "\(names[0]) and \(names[1])"
    default:
        return "\(names.dropLast().joined(separator: ", ")) and \(names[names.count - 1])"
    }
}

// MARK: - Live Status, Waiting Verbs & Silence Notice

public struct ThreadSilencePresentation: Sendable, Equatable {
    public let text: String
    public let minutes: Int
    public let waitingOn: String?
    public let conversationId: String?

    public init(text: String, minutes: Int, waitingOn: String?, conversationId: String?) {
        self.text = text
        self.minutes = minutes
        self.waitingOn = waitingOn
        self.conversationId = conversationId
    }
}

public struct ThreadLiveStatusPresentation: Sendable, Equatable {
    public let text: String
    public let hasRunning: Bool
    public let silence: ThreadSilencePresentation?

    public init(text: String, hasRunning: Bool, silence: ThreadSilencePresentation? = nil) {
        self.text = text
        self.hasRunning = hasRunning
        self.silence = silence
    }
}

/// Formats active/queued Buddy deliveries for a thread with exact reach, waiting, and silence copy
/// matching `client/src/components/buddies/channel-data.ts` (`respondingText`).
public func formatThreadLiveStatus(
    responses: [ChannelResponse],
    buddyNames: [String: String]
) -> ThreadLiveStatusPresentation? {
    guard !responses.isEmpty else { return nil }

    var verbOrder: [String] = []
    var groupsByVerb: [String: (buddyOrder: [String], counts: [String: Int])] = [:]
    var hasRunning = false
    var longestSilence: ChannelResponse.Silence?

    for response in responses {
        if response.state == .replying {
            hasRunning = true
        }
        if let silence = response.silence {
            if longestSilence == nil || silence.minutes >= (longestSilence?.minutes ?? 0) {
                longestSilence = silence
            }
        }

        let verb = responseVerb(for: response)
        if groupsByVerb[verb] == nil {
            verbOrder.append(verb)
            groupsByVerb[verb] = (buddyOrder: [], counts: [:])
        }
        var group = groupsByVerb[verb]!
        if group.counts[response.buddyId] == nil {
            group.buddyOrder.append(response.buddyId)
        }
        group.counts[response.buddyId, default: 0] += 1
        groupsByVerb[verb] = group
    }

    let lines = verbOrder.compactMap { verb -> String? in
        guard let group = groupsByVerb[verb], !group.buddyOrder.isEmpty else { return nil }
        let named = group.buddyOrder.map { buddyId -> String in
            let name = buddyNames[buddyId] ?? buddyId
            let count = group.counts[buddyId] ?? 1
            return count == 1 ? name : "\(name) (\(count) posts)"
        }
        let agreement = group.buddyOrder.count == 1 ? "is" : "are"
        return "\(joinDisplayNames(named)) \(agreement) \(verb)"
    }

    let silencePresentation = longestSilence.map { silence -> ThreadSilencePresentation in
        let trimmedWaitingOn = silence.waitingOn?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedWaitingOn = (trimmedWaitingOn?.isEmpty == false) ? trimmedWaitingOn : nil
        let trimmedConversationId = silence.conversationId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedConversationId = (trimmedConversationId?.isEmpty == false) ? trimmedConversationId : nil
        let text: String
        if let normalizedWaitingOn {
            text = "no output for \(silence.minutes) min — waiting on `\(normalizedWaitingOn)`"
        } else {
            text = "no output for \(silence.minutes) min"
        }
        return ThreadSilencePresentation(
            text: text,
            minutes: silence.minutes,
            waitingOn: normalizedWaitingOn,
            conversationId: normalizedConversationId
        )
    }

    return ThreadLiveStatusPresentation(
        text: lines.joined(separator: " · "),
        hasRunning: hasRunning,
        silence: silencePresentation
    )
}

private func joinDisplayNames(_ names: [String]) -> String {
    switch names.count {
    case 0: return ""
    case 1: return names[0]
    case 2: return "\(names[0]) and \(names[1])"
    default: return "\(names.dropLast().joined(separator: ", ")) and \(names[names.count - 1])"
    }
}

private func reachVerb(_ reach: LiveReach) -> String {
    switch reach {
    case .buddyToolOnly(let harness):
        return "on \(harness): reads new messages at its next Buddy tool call or after this turn…"
    case .modelPick:
        return "answering on your picked model after this turn…"
    case .turnNotLive:
        return "answering after its current turn ends…"
    case .unknown:
        return "answering after its current turn ends…"
    }
}

private func waitingVerb(_ waiting: RunWaiting, reach: LiveReach?) -> String {
    switch waiting {
    case .conversationBusy:
        return reach.map(reachVerb) ?? "answering after its current turn ends…"
    case .poolFull(let active, let max):
        return "queued at the run limit (\(active)/\(max))…"
    case .notBefore:
        return "waiting for its scheduled time…"
    case .taskPaused:
        return "waiting for the Task to resume…"
    case .buddyArchived:
        return "waiting while archived…"
    case .unknown:
        return "queued…"
    }
}

private func responseVerb(for response: ChannelResponse) -> String {
    switch response.state {
    case .replying:
        return "replying…"
    case .queued, .unknown:
        return response.waiting.map { waitingVerb($0, reach: response.reach) } ?? "queued…"
    }
}
