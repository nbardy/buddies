import Foundation

// MARK: - Channels & Posts (shared/src/generated/wire.ts)

/// Channel kind tagged by `"type"`: `"public"`, `"direct"`, or `"task"`.
public enum ChannelKind: Codable, Sendable, Equatable, Hashable {
    case `public`(name: String, purpose: String)
    case direct(members: [Actor])
    case task(taskId: String)
    case unknown(String)

    private enum CodingKeys: String, CodingKey {
        case type
        case name
        case purpose
        case members
        case taskId
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "public":
            self = .public(
                name: try container.decode(String.self, forKey: .name),
                purpose: try container.decode(String.self, forKey: .purpose)
            )
        case "direct":
            self = .direct(members: try container.decode([Actor].self, forKey: .members))
        case "task":
            self = .task(taskId: try container.decode(String.self, forKey: .taskId))
        default:
            self = .unknown(type)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .public(let name, let purpose):
            try container.encode("public", forKey: .type)
            try container.encode(name, forKey: .name)
            try container.encode(purpose, forKey: .purpose)
        case .direct(let members):
            try container.encode("direct", forKey: .type)
            try container.encode(members, forKey: .members)
        case .task(let taskId):
            try container.encode("task", forKey: .type)
            try container.encode(taskId, forKey: .taskId)
        case .unknown(let raw):
            try container.encode(raw, forKey: .type)
        }
    }
}

public struct Channel: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var archivedAt: String?
    public var id: String
    public var workspaceId: String
    public var kind: ChannelKind
    public var createdBy: Actor
    public var createdAt: String

    public init(
        archivedAt: String? = nil,
        id: String,
        workspaceId: String,
        kind: ChannelKind,
        createdBy: Actor,
        createdAt: String
    ) {
        self.archivedAt = archivedAt
        self.id = id
        self.workspaceId = workspaceId
        self.kind = kind
        self.createdBy = createdBy
        self.createdAt = createdAt
    }

    public var createdDate: Date? {
        BuddiesDateCoding.parseISO8601(createdAt)
    }

    public var archivedDate: Date? {
        archivedAt.flatMap(BuddiesDateCoding.parseISO8601)
    }
}

public enum PostKind: Codable, Sendable, Equatable, Hashable {
    case inform
    case request
    case unknown(String)

    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        switch raw {
        case "inform": self = .inform
        case "request": self = .request
        default: self = .unknown(raw)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .inform: try container.encode("inform")
        case .request: try container.encode("request")
        case .unknown(let raw): try container.encode(raw)
        }
    }
}

/// Request lifecycle tagged by `"state"`. Matches `wire.ts`: `none | awaiting | answered | cancelled | failed`.
public enum RequestState: Codable, Sendable, Equatable, Hashable {
    case none
    case awaiting
    case answered(answerId: String)
    case cancelled
    case failed
    case unknown(String)

    private enum CodingKeys: String, CodingKey {
        case state
        case answerId
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let state = try container.decode(String.self, forKey: .state)
        switch state {
        case "none":
            self = .none
        case "awaiting":
            self = .awaiting
        case "answered":
            self = .answered(answerId: try container.decode(String.self, forKey: .answerId))
        case "cancelled":
            self = .cancelled
        case "failed":
            self = .failed
        default:
            self = .unknown(state)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .none:
            try container.encode("none", forKey: .state)
        case .awaiting:
            try container.encode("awaiting", forKey: .state)
        case .answered(let answerId):
            try container.encode("answered", forKey: .state)
            try container.encode(answerId, forKey: .answerId)
        case .cancelled:
            try container.encode("cancelled", forKey: .state)
        case .failed:
            try container.encode("failed", forKey: .state)
        case .unknown(let raw):
            try container.encode(raw, forKey: .state)
        }
    }
}

public struct PostReaction: Codable, Sendable, Equatable, Hashable {
    public var emoji: String
    public var actorKey: String

    public init(emoji: String, actorKey: String) {
        self.emoji = emoji
        self.actorKey = actorKey
    }
}

public struct Post: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var workerParentRunId: String?
    public var workerStatuses: [RunStatus]?
    public var returnThreadId: String?
    public var returnChannelId: String?
    public var editRevision: Int?
    public var editedAt: String?
    public var clippedFrom: Int?
    public var reactions: [PostReaction]?
    public var id: String
    public var channelId: String
    public var author: Actor
    public var rootId: String?
    public var replyToId: String?
    public var taskId: String?
    public var purpose: String?
    public var body: String
    public var evidence: [String]
    public var request: RequestState
    public var conversationId: String?
    public var createdAt: String
    public var ord: String
    public var broadcast: Bool

    public init(
        workerParentRunId: String? = nil,
        workerStatuses: [RunStatus]? = nil,
        returnThreadId: String? = nil,
        returnChannelId: String? = nil,
        editRevision: Int? = nil,
        editedAt: String? = nil,
        clippedFrom: Int? = nil,
        reactions: [PostReaction]? = nil,
        id: String,
        channelId: String,
        author: Actor,
        rootId: String? = nil,
        replyToId: String? = nil,
        taskId: String? = nil,
        purpose: String? = nil,
        body: String,
        evidence: [String] = [],
        request: RequestState = .none,
        conversationId: String? = nil,
        createdAt: String,
        ord: String,
        broadcast: Bool = false
    ) {
        self.workerParentRunId = workerParentRunId
        self.workerStatuses = workerStatuses
        self.returnThreadId = returnThreadId
        self.returnChannelId = returnChannelId
        self.editRevision = editRevision
        self.editedAt = editedAt
        self.clippedFrom = clippedFrom
        self.reactions = reactions
        self.id = id
        self.channelId = channelId
        self.author = author
        self.rootId = rootId
        self.replyToId = replyToId
        self.taskId = taskId
        self.purpose = purpose
        self.body = body
        self.evidence = evidence
        self.request = request
        self.conversationId = conversationId
        self.createdAt = createdAt
        self.ord = ord
        self.broadcast = broadcast
    }

    public var createdDate: Date? {
        BuddiesDateCoding.parseISO8601(createdAt)
    }

    public var editedDate: Date? {
        editedAt.flatMap(BuddiesDateCoding.parseISO8601)
    }
}

public struct PostPage: Codable, Sendable, Equatable, Hashable {
    public var posts: [Post]
    public var next: Cursor?

    public init(posts: [Post], next: Cursor? = nil) {
        self.posts = posts
        self.next = next
    }
}

public struct PostWrite: Codable, Sendable, Equatable, Hashable {
    public var receipt: Post?
    public var launchParentId: String?
    public var post: Post
    public var created: Bool

    public init(receipt: Post? = nil, launchParentId: String? = nil, post: Post, created: Bool) {
        self.receipt = receipt
        self.launchParentId = launchParentId
        self.post = post
        self.created = created
    }
}

/// Envelope returned by `POST /api/buddies/channels/:channelId/posts` (`{ "post": ... }`).
public struct CreatePostResponse: Codable, Sendable, Equatable, Hashable {
    public var post: Post

    public init(post: Post) {
        self.post = post
    }
}

public struct ThreadStat: Codable, Sendable, Equatable, Hashable {
    public var rootId: String
    public var replies: Int
    public var lastReplyAt: String
    public var lastReplyOrd: String
    public var lastReplyAuthor: Actor

    public init(
        rootId: String,
        replies: Int,
        lastReplyAt: String,
        lastReplyOrd: String,
        lastReplyAuthor: Actor
    ) {
        self.rootId = rootId
        self.replies = replies
        self.lastReplyAt = lastReplyAt
        self.lastReplyOrd = lastReplyOrd
        self.lastReplyAuthor = lastReplyAuthor
    }

    public var lastReplyDate: Date? {
        BuddiesDateCoding.parseISO8601(lastReplyAt)
    }
}

/// Response from `GET /api/buddies/channels/:channelId/posts`.
public struct ChannelPage: Codable, Sendable, Equatable, Hashable {
    public var posts: [Post]
    public var next: Cursor?
    public var threads: [ThreadStat]

    public init(posts: [Post], next: Cursor? = nil, threads: [ThreadStat]) {
        self.posts = posts
        self.next = next
        self.threads = threads
    }
}

/// Response from `GET /api/buddies/posts/:postId/thread`.
public struct ThreadPage: Codable, Sendable, Equatable, Hashable {
    public var root: Post
    public var posts: [Post]
    public var next: Cursor?

    public init(root: Post, posts: [Post], next: Cursor? = nil) {
        self.root = root
        self.posts = posts
        self.next = next
    }
}

public struct Responding: Codable, Sendable, Equatable, Hashable {
    public var waiting: RunWaiting?
    public var buddyId: String
    public var threadRootId: String
    public var startedAt: String
    public var running: Bool
    public var conversationId: String?
    public var picked: Bool

    public init(
        waiting: RunWaiting? = nil,
        buddyId: String,
        threadRootId: String,
        startedAt: String,
        running: Bool,
        conversationId: String? = nil,
        picked: Bool
    ) {
        self.waiting = waiting
        self.buddyId = buddyId
        self.threadRootId = threadRootId
        self.startedAt = startedAt
        self.running = running
        self.conversationId = conversationId
        self.picked = picked
    }

    public var startedDate: Date? {
        BuddiesDateCoding.parseISO8601(startedAt)
    }
}

public struct ChannelUnread: Codable, Sendable, Equatable, Hashable {
    public var channel: Channel
    public var unread: Int
    public var lastReadOrd: String?

    public init(channel: Channel, unread: Int, lastReadOrd: String? = nil) {
        self.channel = channel
        self.unread = unread
        self.lastReadOrd = lastReadOrd
    }
}

public struct ThreadUnread: Codable, Sendable, Equatable, Hashable {
    public var posts: [Post]
    public var unshown: Int

    public init(posts: [Post], unshown: Int) {
        self.posts = posts
        self.unshown = unshown
    }
}

public struct OwnerUnread: Codable, Sendable, Equatable, Hashable {
    public var workspaceId: String
    public var requests: Int
    public var unreadChannels: Int
    public var unreadThreads: Int

    public init(workspaceId: String, requests: Int, unreadChannels: Int, unreadThreads: Int) {
        self.workspaceId = workspaceId
        self.requests = requests
        self.unreadChannels = unreadChannels
        self.unreadThreads = unreadThreads
    }
}

public struct Inbox: Codable, Sendable, Equatable, Hashable {
    public var requests: [Post]
    public var waitingOn: [Post]
    public var channels: [ChannelUnread]
    public var unreadThreads: Int

    public init(
        requests: [Post],
        waitingOn: [Post],
        channels: [ChannelUnread],
        unreadThreads: Int
    ) {
        self.requests = requests
        self.waitingOn = waitingOn
        self.channels = channels
        self.unreadThreads = unreadThreads
    }
}

public enum ThreadTail: Codable, Sendable, Equatable, Hashable {
    case unread(hidden: Int, posts: [Post])
    case caughtUp(hidden: Int, posts: [Post])
    case unknown(String)

    private enum CodingKeys: String, CodingKey {
        case kind
        case hidden
        case posts
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "unread":
            self = .unread(
                hidden: try container.decode(Int.self, forKey: .hidden),
                posts: try container.decode([Post].self, forKey: .posts)
            )
        case "caught_up":
            self = .caughtUp(
                hidden: try container.decode(Int.self, forKey: .hidden),
                posts: try container.decode([Post].self, forKey: .posts)
            )
        default:
            self = .unknown(kind)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .unread(let hidden, let posts):
            try container.encode("unread", forKey: .kind)
            try container.encode(hidden, forKey: .hidden)
            try container.encode(posts, forKey: .posts)
        case .caughtUp(let hidden, let posts):
            try container.encode("caught_up", forKey: .kind)
            try container.encode(hidden, forKey: .hidden)
            try container.encode(posts, forKey: .posts)
        case .unknown(let raw):
            try container.encode(raw, forKey: .kind)
        }
    }
}

public struct FollowedThread: Codable, Sendable, Equatable, Hashable {
    public var channel: Channel
    public var root: Post
    public var replies: Int
    public var participants: [Actor]
    public var tail: ThreadTail
    /// Older servers omit the exact count and send at most 20 unread replies in the tail.
    public var unread: Int?

    public var latestReply: Post? {
        switch tail {
        case .unread(_, let posts), .caughtUp(_, let posts): posts.last
        case .unknown: nil
        }
    }

    /// Lexicographically ordered UUIDv7 of the newest post in the thread (reply or root).
    public var latestActivityOrd: String {
        latestReply?.ord ?? root.ord
    }

    /// Awaiting on an outgoing request means the Buddy owes the answer, not the owner.
    public var needsOwnerReply: Bool {
        guard case .direct(let members) = channel.kind, members.contains(.owner) else { return false }
        if root.request == .awaiting && !root.author.isOwner { return true }
        switch tail {
        case .unread(_, let posts), .caughtUp(_, let posts):
            return posts.contains { $0.request == .awaiting && !$0.author.isOwner }
        case .unknown: return false
        }
    }

    public var isUnread: Bool {
        if case .unread = tail { return true }
        return false
    }

    public init(
        channel: Channel,
        root: Post,
        replies: Int,
        participants: [Actor],
        tail: ThreadTail,
        unread: Int? = nil
    ) {
        self.channel = channel
        self.root = root
        self.replies = replies
        self.participants = participants
        self.tail = tail
        self.unread = unread
    }
}

public struct FollowedThreads: Codable, Sendable, Equatable, Hashable {
    public var threads: [FollowedThread]
    public var more: Bool

    public init(threads: [FollowedThread], more: Bool) {
        self.threads = threads
        self.more = more
    }
}

public struct DirectChain: Codable, Sendable, Equatable, Hashable {
    public var buddyId: String
    public var generations: [String]

    public init(buddyId: String, generations: [String]) {
        self.buddyId = buddyId
        self.generations = generations
    }
}

public enum ResponseState: Codable, Sendable, Equatable, Hashable {
    case replying
    case queued
    case unknown(String)

    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        switch raw {
        case "replying": self = .replying
        case "queued": self = .queued
        default: self = .unknown(raw)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .replying: try container.encode("replying")
        case .queued: try container.encode("queued")
        case .unknown(let raw): try container.encode(raw)
        }
    }
}

public enum LiveReach: Codable, Sendable, Equatable, Hashable {
    case buddyToolOnly(harness: String)
    case modelPick
    case turnNotLive
    case unknown(String)

    private enum CodingKeys: String, CodingKey {
        case kind
        case harness
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "buddy_tool_only":
            self = .buddyToolOnly(harness: try container.decode(String.self, forKey: .harness))
        case "model_pick":
            self = .modelPick
        case "turn_not_live":
            self = .turnNotLive
        default:
            self = .unknown(kind)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .buddyToolOnly(let harness):
            try container.encode("buddy_tool_only", forKey: .kind)
            try container.encode(harness, forKey: .harness)
        case .modelPick:
            try container.encode("model_pick", forKey: .kind)
        case .turnNotLive:
            try container.encode("turn_not_live", forKey: .kind)
        case .unknown(let raw):
            try container.encode(raw, forKey: .kind)
        }
    }
}

/// Response element from `GET /api/buddies/channels/:channelId/responding`.
public struct ChannelResponse: Codable, Sendable, Equatable, Hashable {
    public struct Silence: Codable, Sendable, Equatable, Hashable {
        public var minutes: Int
        public var waitingOn: String?
        public var conversationId: String?

        public init(minutes: Int, waitingOn: String? = nil, conversationId: String? = nil) {
            self.minutes = minutes
            self.waitingOn = waitingOn
            self.conversationId = conversationId
        }
    }

    public var silence: Silence?
    public var channelId: String
    public var threadRootId: String
    public var buddyId: String
    public var startedAt: String
    public var state: ResponseState
    public var waiting: RunWaiting?
    public var reach: LiveReach?

    public init(
        channelId: String,
        threadRootId: String,
        buddyId: String,
        startedAt: String,
        state: ResponseState,
        waiting: RunWaiting? = nil,
        reach: LiveReach? = nil,
        silence: Silence? = nil
    ) {
        self.channelId = channelId
        self.threadRootId = threadRootId
        self.buddyId = buddyId
        self.startedAt = startedAt
        self.state = state
        self.waiting = waiting
        self.reach = reach
        self.silence = silence
    }

    public var startedDate: Date? {
        BuddiesDateCoding.parseISO8601(startedAt)
    }
}

public struct ThreadSeat: Codable, Sendable, Equatable, Hashable {
    public var buddyId: String
    public var config: ConversationConfig

    public init(buddyId: String, config: ConversationConfig) {
        self.buddyId = buddyId
        self.config = config
    }
}

public enum ThreadSeatsResult: Codable, Sendable, Equatable, Hashable {
    case seats([ThreadSeat])
    case failed(message: String)
    case unknown(String)

    private enum CodingKeys: String, CodingKey {
        case kind
        case seats
        case message
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "seats":
            self = .seats(try container.decode([ThreadSeat].self, forKey: .seats))
        case "failed":
            self = .failed(message: try container.decode(String.self, forKey: .message))
        default:
            self = .unknown(kind)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .seats(let seats):
            try container.encode("seats", forKey: .kind)
            try container.encode(seats, forKey: .seats)
        case .failed(let message):
            try container.encode("failed", forKey: .kind)
            try container.encode(message, forKey: .message)
        case .unknown(let raw):
            try container.encode(raw, forKey: .kind)
        }
    }
}

public enum ReplyRetryResult: Codable, Sendable, Equatable, Hashable {
    case started(buddyId: String)
    case rejected(buddyId: String, reason: String)
    case unknown(String)

    private enum CodingKeys: String, CodingKey {
        case status
        case buddyId
        case reason
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let status = try container.decode(String.self, forKey: .status)
        switch status {
        case "started":
            self = .started(buddyId: try container.decode(String.self, forKey: .buddyId))
        case "rejected":
            self = .rejected(
                buddyId: try container.decode(String.self, forKey: .buddyId),
                reason: try container.decode(String.self, forKey: .reason)
            )
        default:
            self = .unknown(status)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .started(let buddyId):
            try container.encode("started", forKey: .status)
            try container.encode(buddyId, forKey: .buddyId)
        case .rejected(let buddyId, let reason):
            try container.encode("rejected", forKey: .status)
            try container.encode(buddyId, forKey: .buddyId)
            try container.encode(reason, forKey: .reason)
        case .unknown(let raw):
            try container.encode(raw, forKey: .status)
        }
    }
}

public struct MediaFile: Codable, Sendable, Equatable, Hashable {
    public var originalName: String
    public var absolutePath: String
    public var mimeType: String
    public var size: Int

    public init(originalName: String, absolutePath: String, mimeType: String, size: Int) {
        self.originalName = originalName
        self.absolutePath = absolutePath
        self.mimeType = mimeType
        self.size = size
    }
}

public struct BuddyMediaResult: Codable, Sendable, Equatable, Hashable {
    public var files: [MediaFile]

    public init(files: [MediaFile]) {
        self.files = files
    }
}

// MARK: - Request Bodies (crates/unleashd-server/src/buddies_routes.rs)

public struct OwnerPostMentionConfig: Codable, Sendable, Equatable, Hashable {
    public var buddyId: String
    public var config: ConversationConfig

    public init(buddyId: String, config: ConversationConfig) {
        self.buddyId = buddyId
        self.config = config
    }
}

/// Request body for `POST /api/buddies/channels/:channelId/posts` (`PostBody` with `deny_unknown_fields`).
/// Note: server rejects `broadcast == true`; leave `broadcast` `nil` unless matching legacy payloads.
public struct CreatePostRequest: Codable, Sendable, Equatable, Hashable {
    public var body: String
    public var kind: PostKind?
    public var replyToId: String?
    public var broadcast: Bool?
    public var taskId: String?
    public var purpose: String?
    public var evidence: [String]?
    public var mentionConfigs: [OwnerPostMentionConfig]?
    public var asBuddyId: String?
    public var answers: String?
    public var key: String

    public init(
        body: String,
        kind: PostKind? = nil,
        replyToId: String? = nil,
        broadcast: Bool? = nil,
        taskId: String? = nil,
        purpose: String? = nil,
        evidence: [String]? = nil,
        mentionConfigs: [OwnerPostMentionConfig]? = nil,
        asBuddyId: String? = nil,
        answers: String? = nil,
        key: String
    ) {
        self.body = body
        self.kind = kind
        self.replyToId = replyToId
        self.broadcast = broadcast
        self.taskId = taskId
        self.purpose = purpose
        self.evidence = evidence
        self.mentionConfigs = mentionConfigs
        self.asBuddyId = asBuddyId
        self.answers = answers
        self.key = key
    }
}

/// Request body for `PATCH /api/buddies/posts/:postId` (`PostEditBody`).
public struct EditPostRequest: Codable, Sendable, Equatable, Hashable {
    public var body: String
    public var baseRevision: Int
    public var key: String

    public init(body: String, baseRevision: Int, key: String) {
        self.body = body
        self.baseRevision = baseRevision
        self.key = key
    }
}

/// Request body for `POST /api/buddies/workspaces/:workspaceId/channels` (`ChannelBody`).
public struct CreateChannelRequest: Codable, Sendable, Equatable, Hashable {
    public var name: String
    public var purpose: String
    public var key: String

    public init(name: String, purpose: String, key: String) {
        self.name = name
        self.purpose = purpose
        self.key = key
    }
}

/// Request body for `PUT /api/buddies/posts/:postId/reaction` (`ReactionBody`).
public struct ReactRequest: Codable, Sendable, Equatable, Hashable {
    public var emoji: String
    public var active: Bool
    public var key: String

    public init(emoji: String, active: Bool, key: String) {
        self.emoji = emoji
        self.active = active
        self.key = key
    }
}

public struct ThreadReadMark: Codable, Sendable, Equatable, Hashable {
    public var rootId: String
    public var postId: String

    public init(rootId: String, postId: String) {
        self.rootId = rootId
        self.postId = postId
    }
}

/// Request body for `POST /api/buddies/read` (matches untagged Rust `ReadBody`).
public enum ReadMarkRequest: Codable, Sendable, Equatable, Hashable {
    case channel(channelId: String, postId: String)
    case thread(rootId: String, postId: String)
    case threads([ThreadReadMark])

    private enum ChannelKeys: String, CodingKey {
        case channelId
        case postId
    }

    private enum ThreadKeys: String, CodingKey {
        case rootId
        case postId
    }

    private enum ThreadsKeys: String, CodingKey {
        case reads
    }

    public init(from decoder: any Decoder) throws {
        if let container = try? decoder.container(keyedBy: ChannelKeys.self),
           let channelId = try? container.decode(String.self, forKey: .channelId),
           let postId = try? container.decode(String.self, forKey: .postId) {
            self = .channel(channelId: channelId, postId: postId)
            return
        }
        if let container = try? decoder.container(keyedBy: ThreadKeys.self),
           let rootId = try? container.decode(String.self, forKey: .rootId),
           let postId = try? container.decode(String.self, forKey: .postId) {
            self = .thread(rootId: rootId, postId: postId)
            return
        }
        let container = try decoder.container(keyedBy: ThreadsKeys.self)
        let reads = try container.decode([ThreadReadMark].self, forKey: .reads)
        self = .threads(reads)
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .channel(let channelId, let postId):
            var container = encoder.container(keyedBy: ChannelKeys.self)
            try container.encode(channelId, forKey: .channelId)
            try container.encode(postId, forKey: .postId)
        case .thread(let rootId, let postId):
            var container = encoder.container(keyedBy: ThreadKeys.self)
            try container.encode(rootId, forKey: .rootId)
            try container.encode(postId, forKey: .postId)
        case .threads(let reads):
            var container = encoder.container(keyedBy: ThreadsKeys.self)
            try container.encode(reads, forKey: .reads)
        }
    }
}
