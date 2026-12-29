import Foundation

// MARK: - Workspaces & Buddies (shared/src/generated/wire.ts)

public struct Workspace: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var folders: [String]?
    public var repositoryIdentity: String?
    public var id: String
    public var name: String
    public var rootPath: String
    public var createdAt: String

    public init(
        folders: [String]? = nil,
        repositoryIdentity: String? = nil,
        id: String,
        name: String,
        rootPath: String,
        createdAt: String
    ) {
        self.folders = folders
        self.repositoryIdentity = repositoryIdentity
        self.id = id
        self.name = name
        self.rootPath = rootPath
        self.createdAt = createdAt
    }

    public var createdDate: Date? {
        BuddiesDateCoding.parseISO8601(createdAt)
    }
}

public enum BuddyStatus: Codable, Sendable, Equatable, Hashable {
    case active
    case archived
    case unknown(String)

    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        switch raw {
        case "active": self = .active
        case "archived": self = .archived
        default: self = .unknown(raw)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .active: try container.encode("active")
        case .archived: try container.encode("archived")
        case .unknown(let raw): try container.encode(raw)
        }
    }
}

public struct Buddy: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: String
    public var workspaceId: String
    public var slug: String
    public var name: String
    public var role: String
    public var status: BuddyStatus
    public var managerId: String?
    public var provider: String?
    public var model: String?
    public var reasoningEffort: String?
    public var soulPath: String?
    public var maxActiveRuns: Int
    public var createdAt: String
    public var modelExact: Bool?

    public init(
        id: String,
        workspaceId: String,
        slug: String,
        name: String,
        role: String,
        status: BuddyStatus,
        managerId: String? = nil,
        provider: String? = nil,
        model: String? = nil,
        reasoningEffort: String? = nil,
        soulPath: String? = nil,
        maxActiveRuns: Int,
        createdAt: String,
        modelExact: Bool? = nil
    ) {
        self.id = id
        self.workspaceId = workspaceId
        self.slug = slug
        self.name = name
        self.role = role
        self.status = status
        self.managerId = managerId
        self.provider = provider
        self.model = model
        self.reasoningEffort = reasoningEffort
        self.soulPath = soulPath
        self.maxActiveRuns = maxActiveRuns
        self.createdAt = createdAt
        self.modelExact = modelExact
    }

    public var createdDate: Date? {
        BuddiesDateCoding.parseISO8601(createdAt)
    }

    public var isArchived: Bool {
        if case .archived = status { return true }
        return false
    }
}

public struct TaskCount: Codable, Sendable, Equatable, Hashable {
    public var buddyId: String
    public var open: Int
    public var blocked: Int

    public init(buddyId: String, open: Int, blocked: Int) {
        self.buddyId = buddyId
        self.open = open
        self.blocked = blocked
    }
}

/// Entry from `GET /api/buddies/overview`.
public struct WorkspaceRoster: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var folders: [String]?
    public var repositoryIdentity: String?
    public var id: String
    public var name: String
    public var rootPath: String
    public var createdAt: String
    public var buddies: [Buddy]
    public var taskCounts: [TaskCount]

    public init(
        folders: [String]? = nil,
        repositoryIdentity: String? = nil,
        id: String,
        name: String,
        rootPath: String,
        createdAt: String,
        buddies: [Buddy],
        taskCounts: [TaskCount]
    ) {
        self.folders = folders
        self.repositoryIdentity = repositoryIdentity
        self.id = id
        self.name = name
        self.rootPath = rootPath
        self.createdAt = createdAt
        self.buddies = buddies
        self.taskCounts = taskCounts
    }

    public var createdDate: Date? {
        BuddiesDateCoding.parseISO8601(createdAt)
    }
}

// MARK: - Tasks

public enum TaskStatus: Codable, Sendable, Equatable, Hashable {
    case open
    case inProgress
    case blocked
    case review
    case done
    case cancelled
    case unknown(String)

    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        switch raw {
        case "open": self = .open
        case "in_progress": self = .inProgress
        case "blocked": self = .blocked
        case "review": self = .review
        case "done": self = .done
        case "cancelled": self = .cancelled
        default: self = .unknown(raw)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .open: try container.encode("open")
        case .inProgress: try container.encode("in_progress")
        case .blocked: try container.encode("blocked")
        case .review: try container.encode("review")
        case .done: try container.encode("done")
        case .cancelled: try container.encode("cancelled")
        case .unknown(let raw): try container.encode(raw)
        }
    }
}

public struct TaskSummary: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: String
    public var workspaceId: String
    public var ownerId: String
    public var parentId: String?
    public var title: String
    public var status: TaskStatus
    public var paused: Bool
    public var nextAction: String?
    public var blockedReason: String?
    public var position: Int
    public var pin: Int
    public var revision: Int
    public var createdAt: String
    public var updatedAt: String

    public init(
        id: String,
        workspaceId: String,
        ownerId: String,
        parentId: String? = nil,
        title: String,
        status: TaskStatus,
        paused: Bool,
        nextAction: String? = nil,
        blockedReason: String? = nil,
        position: Int,
        pin: Int,
        revision: Int,
        createdAt: String,
        updatedAt: String
    ) {
        self.id = id
        self.workspaceId = workspaceId
        self.ownerId = ownerId
        self.parentId = parentId
        self.title = title
        self.status = status
        self.paused = paused
        self.nextAction = nextAction
        self.blockedReason = blockedReason
        self.position = position
        self.pin = pin
        self.revision = revision
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public var createdDate: Date? {
        BuddiesDateCoding.parseISO8601(createdAt)
    }

    public var updatedDate: Date? {
        BuddiesDateCoding.parseISO8601(updatedAt)
    }
}

/// Full Buddy task record (named `BuddyTask` to avoid shadowing Swift's `_Concurrency.Task`).
/// Matches `Task` in `shared/src/generated/wire.ts`.
public struct BuddyTask: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: String
    public var workspaceId: String
    public var ownerId: String
    public var parentId: String?
    public var title: String
    public var doneCriteria: String
    public var status: TaskStatus
    public var paused: Bool
    public var epoch: Int
    public var nextAction: String?
    public var blockedReason: String?
    public var evidence: [String]
    public var position: Int
    public var pin: Int
    public var revision: Int
    public var createdAt: String
    public var updatedAt: String

    public init(
        id: String,
        workspaceId: String,
        ownerId: String,
        parentId: String? = nil,
        title: String,
        doneCriteria: String,
        status: TaskStatus,
        paused: Bool,
        epoch: Int,
        nextAction: String? = nil,
        blockedReason: String? = nil,
        evidence: [String] = [],
        position: Int,
        pin: Int,
        revision: Int,
        createdAt: String,
        updatedAt: String
    ) {
        self.id = id
        self.workspaceId = workspaceId
        self.ownerId = ownerId
        self.parentId = parentId
        self.title = title
        self.doneCriteria = doneCriteria
        self.status = status
        self.paused = paused
        self.epoch = epoch
        self.nextAction = nextAction
        self.blockedReason = blockedReason
        self.evidence = evidence
        self.position = position
        self.pin = pin
        self.revision = revision
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public var createdDate: Date? {
        BuddiesDateCoding.parseISO8601(createdAt)
    }

    public var updatedDate: Date? {
        BuddiesDateCoding.parseISO8601(updatedAt)
    }
}

public struct TaskDetail: Codable, Sendable, Equatable, Hashable {
    public var task: BuddyTask
    public var channel: Channel
    public var children: [BuddyTask]
    public var comments: [Post]

    public init(task: BuddyTask, channel: Channel, children: [BuddyTask], comments: [Post]) {
        self.task = task
        self.channel = channel
        self.children = children
        self.comments = comments
    }
}

/// Response from `GET /api/buddies/tasks/:taskId`.
public struct TaskDetailResponse: Codable, Sendable, Equatable, Hashable {
    public var task: BuddyTask
    public var channel: Channel
    public var children: [BuddyTask]
    public var comments: [Post]
    public var runs: [Run]

    public init(
        task: BuddyTask,
        channel: Channel,
        children: [BuddyTask],
        comments: [Post],
        runs: [Run]
    ) {
        self.task = task
        self.channel = channel
        self.children = children
        self.comments = comments
        self.runs = runs
    }
}

// MARK: - Schedules & Runs

public struct Schedule: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: String
    public var buddyId: String
    public var workspaceId: String
    public var taskId: String?
    public var name: String
    public var cron: String
    public var timezone: String
    public var prompt: String
    public var enabled: Bool
    public var nextRunAt: String?
    public var archivedAt: String?
    public var createdAt: String

    public init(
        id: String,
        buddyId: String,
        workspaceId: String,
        taskId: String? = nil,
        name: String,
        cron: String,
        timezone: String,
        prompt: String,
        enabled: Bool,
        nextRunAt: String? = nil,
        archivedAt: String? = nil,
        createdAt: String
    ) {
        self.id = id
        self.buddyId = buddyId
        self.workspaceId = workspaceId
        self.taskId = taskId
        self.name = name
        self.cron = cron
        self.timezone = timezone
        self.prompt = prompt
        self.enabled = enabled
        self.nextRunAt = nextRunAt
        self.archivedAt = archivedAt
        self.createdAt = createdAt
    }

    public var createdDate: Date? {
        BuddiesDateCoding.parseISO8601(createdAt)
    }

    public var nextRunDate: Date? {
        nextRunAt.flatMap(BuddiesDateCoding.parseISO8601)
    }
}

public enum RunStatus: Codable, Sendable, Equatable, Hashable {
    case queued
    case running
    case cancelRequested
    case complete
    case failed
    case cancelled
    case unknown(String)

    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        switch raw {
        case "queued": self = .queued
        case "running": self = .running
        case "cancel_requested": self = .cancelRequested
        case "complete": self = .complete
        case "failed": self = .failed
        case "cancelled": self = .cancelled
        default: self = .unknown(raw)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .queued: try container.encode("queued")
        case .running: try container.encode("running")
        case .cancelRequested: try container.encode("cancel_requested")
        case .complete: try container.encode("complete")
        case .failed: try container.encode("failed")
        case .cancelled: try container.encode("cancelled")
        case .unknown(let raw): try container.encode(raw)
        }
    }
}

public enum RequestEndpoint: Codable, Sendable, Equatable, Hashable {
    case worker
    case parent
    case unknown(String)

    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        switch raw {
        case "worker": self = .worker
        case "parent": self = .parent
        default: self = .unknown(raw)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .worker: try container.encode("worker")
        case .parent: try container.encode("parent")
        case .unknown(let raw): try container.encode(raw)
        }
    }
}

public enum Admission: Codable, Sendable, Equatable, Hashable {
    case owner
    case capped
    case unknown(String)

    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        switch raw {
        case "owner": self = .owner
        case "capped": self = .capped
        default: self = .unknown(raw)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .owner: try container.encode("owner")
        case .capped: try container.encode("capped")
        case .unknown(let raw): try container.encode(raw)
        }
    }
}

public enum RunInput: Codable, Sendable, Equatable, Hashable {
    case chat(turnId: String)
    case post(postId: String)
    case deliver(postId: String)
    case message(postId: String, to: RequestEndpoint)
    case unknown(String)

    private enum CodingKeys: String, CodingKey {
        case kind
        case turnId
        case postId
        case to
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "chat":
            self = .chat(turnId: try container.decode(String.self, forKey: .turnId))
        case "post":
            self = .post(postId: try container.decode(String.self, forKey: .postId))
        case "deliver":
            self = .deliver(postId: try container.decode(String.self, forKey: .postId))
        case "message":
            self = .message(
                postId: try container.decode(String.self, forKey: .postId),
                to: try container.decode(RequestEndpoint.self, forKey: .to)
            )
        default:
            self = .unknown(kind)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .chat(let turnId):
            try container.encode("chat", forKey: .kind)
            try container.encode(turnId, forKey: .turnId)
        case .post(let postId):
            try container.encode("post", forKey: .kind)
            try container.encode(postId, forKey: .postId)
        case .deliver(let postId):
            try container.encode("deliver", forKey: .kind)
            try container.encode(postId, forKey: .postId)
        case .message(let postId, let to):
            try container.encode("message", forKey: .kind)
            try container.encode(postId, forKey: .postId)
            try container.encode(to, forKey: .to)
        case .unknown(let raw):
            try container.encode(raw, forKey: .kind)
        }
    }
}

public struct Run: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: String
    public var inputKey: String
    public var attempt: Int
    public var input: RunInput
    public var buddyId: String
    public var workspaceId: String
    public var conversationId: String?
    public var taskId: String?
    public var taskEpoch: Int?
    public var afterRunId: String?
    public var status: RunStatus
    public var deadline: String?
    public var leaseExpiresAt: String?
    public var outcome: String?
    public var errorCode: String?
    public var error: String?
    public var readyAt: String
    public var createdAt: String
    public var startedAt: String?
    public var endedAt: String?
    public var config: RunConfig?
    public var ran: RanConfig?
    public var body: String?
    public var executingAt: String?
    public var throughOrd: String?
    public var admission: Admission

    public init(
        id: String,
        inputKey: String,
        attempt: Int,
        input: RunInput,
        buddyId: String,
        workspaceId: String,
        conversationId: String? = nil,
        taskId: String? = nil,
        taskEpoch: Int? = nil,
        afterRunId: String? = nil,
        status: RunStatus,
        deadline: String? = nil,
        leaseExpiresAt: String? = nil,
        outcome: String? = nil,
        errorCode: String? = nil,
        error: String? = nil,
        readyAt: String,
        createdAt: String,
        startedAt: String? = nil,
        endedAt: String? = nil,
        config: RunConfig? = nil,
        ran: RanConfig? = nil,
        body: String? = nil,
        executingAt: String? = nil,
        throughOrd: String? = nil,
        admission: Admission
    ) {
        self.id = id
        self.inputKey = inputKey
        self.attempt = attempt
        self.input = input
        self.buddyId = buddyId
        self.workspaceId = workspaceId
        self.conversationId = conversationId
        self.taskId = taskId
        self.taskEpoch = taskEpoch
        self.afterRunId = afterRunId
        self.status = status
        self.deadline = deadline
        self.leaseExpiresAt = leaseExpiresAt
        self.outcome = outcome
        self.errorCode = errorCode
        self.error = error
        self.readyAt = readyAt
        self.createdAt = createdAt
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.config = config
        self.ran = ran
        self.body = body
        self.executingAt = executingAt
        self.throughOrd = throughOrd
        self.admission = admission
    }

    public var createdDate: Date? {
        BuddiesDateCoding.parseISO8601(createdAt)
    }

    public var startedDate: Date? {
        startedAt.flatMap(BuddiesDateCoding.parseISO8601)
    }

    public var endedDate: Date? {
        endedAt.flatMap(BuddiesDateCoding.parseISO8601)
    }
}

/// Derived claim-predicate reason explaining why a queued run cannot be claimed yet.
public enum RunWaiting: Codable, Sendable, Equatable, Hashable {
    case notBefore(at: String)
    case buddyArchived
    case conversationBusy
    case poolFull(active: Int, max: Int)
    case taskPaused
    case unknown(String)

    private enum CodingKeys: String, CodingKey {
        case kind
        case at
        case active
        case max
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "not_before":
            self = .notBefore(at: try container.decode(String.self, forKey: .at))
        case "buddy_archived":
            self = .buddyArchived
        case "conversation_busy":
            self = .conversationBusy
        case "pool_full":
            self = .poolFull(
                active: try container.decode(Int.self, forKey: .active),
                max: try container.decode(Int.self, forKey: .max)
            )
        case "task_paused":
            self = .taskPaused
        default:
            self = .unknown(kind)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .notBefore(let at):
            try container.encode("not_before", forKey: .kind)
            try container.encode(at, forKey: .at)
        case .buddyArchived:
            try container.encode("buddy_archived", forKey: .kind)
        case .conversationBusy:
            try container.encode("conversation_busy", forKey: .kind)
        case .poolFull(let active, let max):
            try container.encode("pool_full", forKey: .kind)
            try container.encode(active, forKey: .active)
            try container.encode(max, forKey: .max)
        case .taskPaused:
            try container.encode("task_paused", forKey: .kind)
        case .unknown(let raw):
            try container.encode(raw, forKey: .kind)
        }
    }
}

/// Bounded run projection returned by list endpoints.
public struct RunRow: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: String
    public var status: RunStatus
    public var input: RunInput
    public var taskId: String?
    public var requester: Actor?
    public var startedAt: String?
    public var endedAt: String?
    public var waiting: RunWaiting?
    public var conversationId: String?
    public var errorCode: String?
    public var error: String?
    public var purpose: String?
    public var taskTitle: String?

    public init(
        id: String,
        status: RunStatus,
        input: RunInput,
        taskId: String? = nil,
        requester: Actor? = nil,
        startedAt: String? = nil,
        endedAt: String? = nil,
        waiting: RunWaiting? = nil,
        conversationId: String? = nil,
        errorCode: String? = nil,
        error: String? = nil,
        purpose: String? = nil,
        taskTitle: String? = nil
    ) {
        self.id = id
        self.status = status
        self.input = input
        self.taskId = taskId
        self.requester = requester
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.waiting = waiting
        self.conversationId = conversationId
        self.errorCode = errorCode
        self.error = error
        self.purpose = purpose
        self.taskTitle = taskTitle
    }
}

/// Response from `GET /api/buddies/:buddyId`.
public struct BuddyDetail: Codable, Sendable, Equatable, Hashable {
    public var buddy: Buddy
    public var tasks: [TaskSummary]
    public var schedules: [Schedule]
    public var runs: [Run]

    public init(buddy: Buddy, tasks: [TaskSummary], schedules: [Schedule], runs: [Run]) {
        self.buddy = buddy
        self.tasks = tasks
        self.schedules = schedules
        self.runs = runs
    }
}

// MARK: - Memory Docs

public enum DocKind: Codable, Sendable, Equatable, Hashable {
    case soul
    case working
    case longTerm
    case shared
    case unknown(String)

    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        switch raw {
        case "soul": self = .soul
        case "working": self = .working
        case "long_term": self = .longTerm
        case "shared": self = .shared
        default: self = .unknown(raw)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .soul: try container.encode("soul")
        case .working: try container.encode("working")
        case .longTerm: try container.encode("long_term")
        case .shared: try container.encode("shared")
        case .unknown(let raw): try container.encode(raw)
        }
    }
}

public enum DocScope: Codable, Sendable, Equatable, Hashable {
    case buddy
    case workspace(workspaceId: String)
    case unknown(String)

    private enum CodingKeys: String, CodingKey {
        case kind
        case workspaceId
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "buddy":
            self = .buddy
        case "workspace":
            self = .workspace(workspaceId: try container.decode(String.self, forKey: .workspaceId))
        default:
            self = .unknown(kind)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .buddy:
            try container.encode("buddy", forKey: .kind)
        case .workspace(let workspaceId):
            try container.encode("workspace", forKey: .kind)
            try container.encode(workspaceId, forKey: .workspaceId)
        case .unknown(let raw):
            try container.encode(raw, forKey: .kind)
        }
    }
}

public struct Doc: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: String
    public var buddyId: String
    public var workspaceId: String
    public var scope: DocScope
    public var kind: DocKind
    public var name: String
    public var revision: Int
    public var content: String
    public var updatedAt: String

    public init(
        id: String,
        buddyId: String,
        workspaceId: String,
        scope: DocScope,
        kind: DocKind,
        name: String,
        revision: Int,
        content: String,
        updatedAt: String
    ) {
        self.id = id
        self.buddyId = buddyId
        self.workspaceId = workspaceId
        self.scope = scope
        self.kind = kind
        self.name = name
        self.revision = revision
        self.content = content
        self.updatedAt = updatedAt
    }

    public var updatedDate: Date? {
        BuddiesDateCoding.parseISO8601(updatedAt)
    }
}

public struct DocRevision: Codable, Sendable, Equatable, Hashable {
    public var docId: String
    public var revision: Int
    public var content: String
    public var reason: String
    public var author: String
    public var provenance: String
    public var sha256: String
    public var createdAt: String

    public init(
        docId: String,
        revision: Int,
        content: String,
        reason: String,
        author: String,
        provenance: String,
        sha256: String,
        createdAt: String
    ) {
        self.docId = docId
        self.revision = revision
        self.content = content
        self.reason = reason
        self.author = author
        self.provenance = provenance
        self.sha256 = sha256
        self.createdAt = createdAt
    }

    public var createdDate: Date? {
        BuddiesDateCoding.parseISO8601(createdAt)
    }
}

// MARK: - Provider Catalog (shared/src/provider-catalog.ts & catalog.rs)

public struct ModelReasoning: Codable, Sendable, Equatable, Hashable {
    public var levels: [String]
    public var defaultEffort: String?

    public init(levels: [String], defaultEffort: String? = nil) {
        self.levels = levels
        self.defaultEffort = defaultEffort
    }
}

public struct CatalogModel: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: String
    public var displayName: String
    public var reasoning: ModelReasoning?
    public var supersededBy: String?

    public init(
        id: String,
        displayName: String,
        reasoning: ModelReasoning? = nil,
        supersededBy: String? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.reasoning = reasoning
        self.supersededBy = supersededBy
    }
}

public struct CatalogProvider: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: String
    public var displayName: String
    public var shortName: String
    public var models: [CatalogModel]
    public var defaultModelId: String
    public var supportsDynamicModels: Bool
    public var supportsRequiredMcp: Bool

    private enum CodingKeys: String, CodingKey {
        case id
        case displayName
        case shortName
        case models
        case defaultModelId
        case supportsDynamicModels
        case supportsRequiredMcp
    }

    public init(
        id: String,
        displayName: String,
        shortName: String,
        models: [CatalogModel],
        defaultModelId: String,
        supportsDynamicModels: Bool = false,
        supportsRequiredMcp: Bool = false
    ) {
        self.id = id
        self.displayName = displayName
        self.shortName = shortName
        self.models = models
        self.defaultModelId = defaultModelId
        self.supportsDynamicModels = supportsDynamicModels
        self.supportsRequiredMcp = supportsRequiredMcp
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.displayName = try container.decode(String.self, forKey: .displayName)
        self.shortName = try container.decode(String.self, forKey: .shortName)
        self.models = try container.decode([CatalogModel].self, forKey: .models)
        self.defaultModelId = try container.decode(String.self, forKey: .defaultModelId)
        self.supportsDynamicModels = try container.decodeIfPresent(Bool.self, forKey: .supportsDynamicModels) ?? false
        self.supportsRequiredMcp = try container.decodeIfPresent(Bool.self, forKey: .supportsRequiredMcp) ?? false
    }
}

extension ConversationConfig {
    /// The model that answers the next turn: a pin runs as named, anything else rolls to its
    /// family's newest (docs/patterns.md#model-family), and a catalog default is already its
    /// family's newest. Nil when the catalog does not list the provider.
    public func replyingModelId(in providers: [CatalogProvider]) -> String? {
        guard let provider = providers.first(where: { $0.id == self.provider }) else { return nil }
        switch model {
        case .default:
            return provider.defaultModelId
        case let .explicit(id, exact):
            if exact == true { return id }
            return provider.models.first { $0.id == id }?.supersededBy ?? id
        }
    }
}

/// Response from `GET /api/provider-catalog`.
public struct ProviderCatalog: Codable, Sendable, Equatable, Hashable {
    public var revision: String
    public var providers: [CatalogProvider]

    public init(revision: String, providers: [CatalogProvider]) {
        self.revision = revision
        self.providers = providers
    }
}
