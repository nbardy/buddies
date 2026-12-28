import Foundation

// MARK: - Constants

/// Maximum number of sub-agents retained on a `ConversationDetail` (matches `SUBAGENT_LIMIT`).
public let SUBAGENT_LIMIT = 10

// MARK: - Run state & Row kind

/// One turn-state field instead of `isRunning` + `isStreaming`.
/// `queued` = no live process yet, work waiting.
public enum RunState: String, Codable, Sendable, Equatable, Hashable {
    case idle
    case queued
    case running
    case streaming
}

/// List projection of `ConversationKind`. Forward-compatible via `.unknown(t:)`.
public enum RowKind: Codable, Sendable, Equatable, Hashable {
    case chat
    case buddy(buddyId: String, workspaceId: String, visibility: BuddyVisibility)
    case builder
    case worker(swarmId: String?, workerId: String?, role: WorkerRole?)
    case unknown(t: String)

    private enum CodingKeys: String, CodingKey {
        case t
        case buddyId
        case workspaceId
        case visibility
        case swarmId
        case workerId
        case role
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let tag = try container.decode(String.self, forKey: .t)
        switch tag {
        case "chat":
            self = .chat
        case "buddy":
            let buddyId = try container.decode(String.self, forKey: .buddyId)
            let workspaceId = try container.decode(String.self, forKey: .workspaceId)
            let visibility = try container.decode(BuddyVisibility.self, forKey: .visibility)
            self = .buddy(buddyId: buddyId, workspaceId: workspaceId, visibility: visibility)
        case "builder":
            self = .builder
        case "worker":
            let swarmId = try container.decodeIfPresent(String.self, forKey: .swarmId)
            let workerId = try container.decodeIfPresent(String.self, forKey: .workerId)
            let role = try container.decodeIfPresent(WorkerRole.self, forKey: .role)
            self = .worker(swarmId: swarmId, workerId: workerId, role: role)
        default:
            self = .unknown(t: tag)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .chat:
            try container.encode("chat", forKey: .t)
        case let .buddy(buddyId, workspaceId, visibility):
            try container.encode("buddy", forKey: .t)
            try container.encode(buddyId, forKey: .buddyId)
            try container.encode(workspaceId, forKey: .workspaceId)
            try container.encode(visibility, forKey: .visibility)
        case .builder:
            try container.encode("builder", forKey: .t)
        case let .worker(swarmId, workerId, role):
            try container.encode("worker", forKey: .t)
            try container.encode(swarmId, forKey: .swarmId)
            try container.encode(workerId, forKey: .workerId)
            try container.encode(role, forKey: .role)
        case let .unknown(tag):
            try container.encode(tag, forKey: .t)
        }
    }
}

// MARK: - ConversationRow & RowCursor

public struct ConversationRow: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: String
    public var kind: RowKind
    public var parent: String?
    public var resumedFrom: String?
    public var provider: String
    public var cwd: String
    public var label: String
    /// Epoch milliseconds.
    public var createdAt: Double
    /// Epoch milliseconds of the last message (`createdAt` when empty).
    public var activityAt: Double
    public var messageCount: Int
    public var run: RunState
    public var done: Bool

    public init(
        id: String,
        kind: RowKind,
        parent: String? = nil,
        resumedFrom: String? = nil,
        provider: String,
        cwd: String,
        label: String,
        createdAt: Double,
        activityAt: Double,
        messageCount: Int,
        run: RunState = .idle,
        done: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.parent = parent
        self.resumedFrom = resumedFrom
        self.provider = provider
        self.cwd = cwd
        self.label = label
        self.createdAt = createdAt
        self.activityAt = activityAt
        self.messageCount = messageCount
        self.run = run
        self.done = done
    }

    public var createdDate: Date {
        Date(timeIntervalSince1970: createdAt / 1000.0)
    }

    public var activityDate: Date {
        Date(timeIntervalSince1970: activityAt / 1000.0)
    }

    private enum CodingKeys: String, CodingKey {
        case id, kind, parent, resumedFrom, provider, cwd, label
        case createdAt, activityAt, messageCount, run, done
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.kind = try container.decode(RowKind.self, forKey: .kind)
        self.parent = try container.decodeIfPresent(String.self, forKey: .parent)
        self.resumedFrom = try container.decodeIfPresent(String.self, forKey: .resumedFrom)
        self.provider = try container.decode(String.self, forKey: .provider)
        self.cwd = try container.decode(String.self, forKey: .cwd)
        self.label = try container.decode(String.self, forKey: .label)
        self.createdAt = try container.decode(Double.self, forKey: .createdAt)
        self.activityAt = try container.decode(Double.self, forKey: .activityAt)
        self.messageCount = try container.decode(Int.self, forKey: .messageCount)
        self.run = try container.decodeIfPresent(RunState.self, forKey: .run) ?? .idle
        self.done = try container.decodeIfPresent(Bool.self, forKey: .done) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(kind, forKey: .kind)
        try container.encode(parent, forKey: .parent)
        try container.encode(resumedFrom, forKey: .resumedFrom)
        try container.encode(provider, forKey: .provider)
        try container.encode(cwd, forKey: .cwd)
        try container.encode(label, forKey: .label)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(activityAt, forKey: .activityAt)
        try container.encode(messageCount, forKey: .messageCount)
        try container.encode(run, forKey: .run)
        try container.encode(done, forKey: .done)
    }
}

public struct RowCursor: Codable, Sendable, Equatable, Hashable {
    public var activityAt: Double
    public var id: String

    public init(activityAt: Double, id: String) {
        self.activityAt = activityAt
        self.id = id
    }
}

// MARK: - Dictionary-encoded rows (`EncodedRows` & `ConversationListPage`)

public enum WireRowKind: Codable, Sendable, Equatable, Hashable {
    case chat
    case buddy(b: Int, bg: Bool)
    case builder
    case worker(swarmId: String?, workerId: String?, role: WorkerRole?)
    case unknown(t: String)

    private enum CodingKeys: String, CodingKey {
        case t, b, bg, swarmId, workerId, role
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let tag = try container.decode(String.self, forKey: .t)
        switch tag {
        case "chat":
            self = .chat
        case "buddy":
            let b = try container.decode(Int.self, forKey: .b)
            let bg = try container.decode(Bool.self, forKey: .bg)
            self = .buddy(b: b, bg: bg)
        case "builder":
            self = .builder
        case "worker":
            let swarmId = try container.decodeIfPresent(String.self, forKey: .swarmId)
            let workerId = try container.decodeIfPresent(String.self, forKey: .workerId)
            let role = try container.decodeIfPresent(WorkerRole.self, forKey: .role)
            self = .worker(swarmId: swarmId, workerId: workerId, role: role)
        default:
            self = .unknown(t: tag)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .chat:
            try container.encode("chat", forKey: .t)
        case let .buddy(b, bg):
            try container.encode("buddy", forKey: .t)
            try container.encode(b, forKey: .b)
            try container.encode(bg, forKey: .bg)
        case .builder:
            try container.encode("builder", forKey: .t)
        case let .worker(swarmId, workerId, role):
            try container.encode("worker", forKey: .t)
            try container.encode(swarmId, forKey: .swarmId)
            try container.encode(workerId, forKey: .workerId)
            try container.encode(role, forKey: .role)
        case let .unknown(tag):
            try container.encode(tag, forKey: .t)
        }
    }
}

public struct WireRow: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: String
    public var kind: WireRowKind
    public var parent: String?
    public var resumedFrom: String?
    public var provider: String
    public var cwd: Int
    public var label: String
    public var createdAt: Double
    public var activityAt: Double
    public var messageCount: Int
    public var run: RunState
    public var done: Bool

    public init(
        id: String,
        kind: WireRowKind,
        parent: String? = nil,
        resumedFrom: String? = nil,
        provider: String,
        cwd: Int,
        label: String,
        createdAt: Double,
        activityAt: Double,
        messageCount: Int,
        run: RunState = .idle,
        done: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.parent = parent
        self.resumedFrom = resumedFrom
        self.provider = provider
        self.cwd = cwd
        self.label = label
        self.createdAt = createdAt
        self.activityAt = activityAt
        self.messageCount = messageCount
        self.run = run
        self.done = done
    }

    private enum CodingKeys: String, CodingKey {
        case id, kind, parent, resumedFrom, provider, cwd, label
        case createdAt, activityAt, messageCount, run, done
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.kind = try container.decode(WireRowKind.self, forKey: .kind)
        self.parent = try container.decodeIfPresent(String.self, forKey: .parent)
        self.resumedFrom = try container.decodeIfPresent(String.self, forKey: .resumedFrom)
        self.provider = try container.decode(String.self, forKey: .provider)
        self.cwd = try container.decode(Int.self, forKey: .cwd)
        self.label = try container.decode(String.self, forKey: .label)
        self.createdAt = try container.decode(Double.self, forKey: .createdAt)
        self.activityAt = try container.decode(Double.self, forKey: .activityAt)
        self.messageCount = try container.decode(Int.self, forKey: .messageCount)
        self.run = try container.decodeIfPresent(RunState.self, forKey: .run) ?? .idle
        self.done = try container.decodeIfPresent(Bool.self, forKey: .done) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(kind, forKey: .kind)
        try container.encodeIfPresent(parent, forKey: .parent)
        try container.encodeIfPresent(resumedFrom, forKey: .resumedFrom)
        try container.encode(provider, forKey: .provider)
        try container.encode(cwd, forKey: .cwd)
        try container.encode(label, forKey: .label)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(activityAt, forKey: .activityAt)
        try container.encode(messageCount, forKey: .messageCount)
        if run != .idle {
            try container.encode(run, forKey: .run)
        }
        if done {
            try container.encode(done, forKey: .done)
        }
    }
}

public enum EncodedRowsError: Error, Sendable, Equatable, CustomStringConvertible {
    case missingCwd(index: Int)
    case missingBuddy(index: Int)
    case invalidBuddyEntry(index: Int, count: Int)

    public var description: String {
        switch self {
        case let .missingCwd(index):
            return "Row references missing cwd #\(index)"
        case let .missingBuddy(index):
            return "Row references missing buddy #\(index)"
        case let .invalidBuddyEntry(index, count):
            return "Buddy table entry #\(index) expected [buddyId, workspaceId], got \(count) elements"
        }
    }
}

public struct EncodedRows: Codable, Sendable, Equatable {
    public var cwds: [String]
    public var buddies: [[String]]
    public var rows: [WireRow]

    public init(cwds: [String] = [], buddies: [[String]] = [], rows: [WireRow] = []) {
        self.cwds = cwds
        self.buddies = buddies
        self.rows = rows
    }

    /// Rebuild canonical `ConversationRow` values matching `decodeRows` in `shared/src/conversation.ts`.
    public func decodeRows() throws -> [ConversationRow] {
        try rows.map { row in
            guard row.cwd >= 0, row.cwd < cwds.count else {
                throw EncodedRowsError.missingCwd(index: row.cwd)
            }
            let kind: RowKind
            switch row.kind {
            case .chat:
                kind = .chat
            case let .buddy(b, bg):
                guard b >= 0, b < buddies.count else {
                    throw EncodedRowsError.missingBuddy(index: b)
                }
                let pair = buddies[b]
                guard pair.count >= 2 else {
                    throw EncodedRowsError.invalidBuddyEntry(index: b, count: pair.count)
                }
                kind = .buddy(
                    buddyId: pair[0],
                    workspaceId: pair[1],
                    visibility: bg ? .background : .foreground
                )
            case .builder:
                kind = .builder
            case let .worker(swarmId, workerId, role):
                kind = .worker(swarmId: swarmId, workerId: workerId, role: role)
            case let .unknown(tag):
                kind = .unknown(t: tag)
            }
            return ConversationRow(
                id: row.id,
                kind: kind,
                parent: row.parent,
                resumedFrom: row.resumedFrom,
                provider: row.provider,
                cwd: cwds[row.cwd],
                label: row.label,
                createdAt: row.createdAt,
                activityAt: row.activityAt,
                messageCount: row.messageCount,
                run: row.run,
                done: row.done
            )
        }
    }
}

public struct ConversationListPage: Codable, Sendable, Equatable {
    public var cwds: [String]
    public var buddies: [[String]]
    public var rows: [WireRow]
    public var totalRows: Int
    public var hasMore: Bool
    public var nextCursor: RowCursor?

    public init(
        cwds: [String],
        buddies: [[String]],
        rows: [WireRow],
        totalRows: Int,
        hasMore: Bool,
        nextCursor: RowCursor? = nil
    ) {
        self.cwds = cwds
        self.buddies = buddies
        self.rows = rows
        self.totalRows = totalRows
        self.hasMore = hasMore
        self.nextCursor = nextCursor
    }

    public var encodedRows: EncodedRows {
        EncodedRows(cwds: cwds, buddies: buddies, rows: rows)
    }

    public func decodeRows() throws -> [ConversationRow] {
        try encodedRows.decodeRows()
    }
}

// MARK: - Message content parts

public struct AskUserQuestionOption: Codable, Sendable, Equatable, Hashable {
    public var label: String
    public var description: String?

    public init(label: String, description: String? = nil) {
        self.label = label
        self.description = description
    }
}

public struct AskUserQuestionItem: Codable, Sendable, Equatable, Hashable {
    public var question: String
    public var header: String?
    public var options: [AskUserQuestionOption]
    public var multiSelect: Bool?

    public init(
        question: String,
        header: String? = nil,
        options: [AskUserQuestionOption],
        multiSelect: Bool? = nil
    ) {
        self.question = question
        self.header = header
        self.options = options
        self.multiSelect = multiSelect
    }
}

public struct AskUserQuestion: Codable, Sendable, Equatable, Hashable {
    public var questions: [AskUserQuestionItem]

    public init(questions: [AskUserQuestionItem]) {
        self.questions = questions
    }
}

public struct BuddyWorkerThread: Codable, Sendable, Equatable, Hashable {
    public var parentRunId: String
    public var requestId: String
    public var label: String

    public init(parentRunId: String, requestId: String, label: String) {
        self.parentRunId = parentRunId
        self.requestId = requestId
        self.label = label
    }
}

public struct BuddyBuilderSummary: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: String
    public var projectId: String
    public var slug: String
    public var name: String
    public var role: String
    public var status: String
    public var provider: String?
    public var model: String?
    public var reasoningEffort: String?

    public init(
        id: String,
        projectId: String,
        slug: String,
        name: String,
        role: String,
        status: String,
        provider: String? = nil,
        model: String? = nil,
        reasoningEffort: String? = nil
    ) {
        self.id = id
        self.projectId = projectId
        self.slug = slug
        self.name = name
        self.role = role
        self.status = status
        self.provider = provider
        self.model = model
        self.reasoningEffort = reasoningEffort
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case projectId = "project_id"
        case slug, name, role, status, provider, model
        case reasoningEffort = "reasoning_effort"
    }
}

public struct BuddyBuilderWorkspaceSummary: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: String
    public var slug: String
    public var name: String
    public var rootPath: String
    public var assignmentRole: String?

    public init(id: String, slug: String, name: String, rootPath: String, assignmentRole: String? = nil) {
        self.id = id
        self.slug = slug
        self.name = name
        self.rootPath = rootPath
        self.assignmentRole = assignmentRole
    }

    private enum CodingKeys: String, CodingKey {
        case id, slug, name
        case rootPath = "root_path"
        case assignmentRole = "assignment_role"
    }
}

public struct BuddyBuilderProject: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: String
    public var buddyId: String
    public var workspaceId: String
    public var parentProjectId: String?
    public var title: String
    public var objective: String?
    public var definitionOfDone: String
    public var status: String
    public var blockedReason: String?
    public var nextAction: String?

    public init(
        id: String,
        buddyId: String,
        workspaceId: String,
        parentProjectId: String? = nil,
        title: String,
        objective: String? = nil,
        definitionOfDone: String,
        status: String,
        blockedReason: String? = nil,
        nextAction: String? = nil
    ) {
        self.id = id
        self.buddyId = buddyId
        self.workspaceId = workspaceId
        self.parentProjectId = parentProjectId
        self.title = title
        self.objective = objective
        self.definitionOfDone = definitionOfDone
        self.status = status
        self.blockedReason = blockedReason
        self.nextAction = nextAction
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case buddyId = "buddy_id"
        case workspaceId = "workspace_id"
        case parentProjectId = "parent_project_id"
        case title, objective
        case definitionOfDone = "definition_of_done"
        case status
        case blockedReason = "blocked_reason"
        case nextAction = "next_action"
    }
}

public struct BuddyBuilderResult: Codable, Sendable, Equatable {
    public var conversationId: String
    public var creationKey: String
    public var buddy: BuddyBuilderSummary
    public var homeWorkspace: BuddyBuilderWorkspaceSummary
    public var workspaces: [BuddyBuilderWorkspaceSummary]
    public var followUpQuestions: [String]
    public var teamState: JSONValue?
    public var projects: [BuddyBuilderProject]?
    public var relationships: JSONValue?

    public init(
        conversationId: String,
        creationKey: String = "default",
        buddy: BuddyBuilderSummary,
        homeWorkspace: BuddyBuilderWorkspaceSummary,
        workspaces: [BuddyBuilderWorkspaceSummary] = [],
        followUpQuestions: [String] = [],
        teamState: JSONValue? = nil,
        projects: [BuddyBuilderProject]? = nil,
        relationships: JSONValue? = nil
    ) {
        self.conversationId = conversationId
        self.creationKey = creationKey
        self.buddy = buddy
        self.homeWorkspace = homeWorkspace
        self.workspaces = workspaces
        self.followUpQuestions = followUpQuestions
        self.teamState = teamState
        self.projects = projects
        self.relationships = relationships
    }

    private enum CodingKeys: String, CodingKey {
        case conversationId, creationKey, buddy, homeWorkspace, workspaces
        case followUpQuestions, teamState, projects, relationships
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.conversationId = try container.decode(String.self, forKey: .conversationId)
        self.creationKey = try container.decodeIfPresent(String.self, forKey: .creationKey) ?? "default"
        self.buddy = try container.decode(BuddyBuilderSummary.self, forKey: .buddy)
        self.homeWorkspace = try container.decode(BuddyBuilderWorkspaceSummary.self, forKey: .homeWorkspace)
        self.workspaces = try container.decodeIfPresent([BuddyBuilderWorkspaceSummary].self, forKey: .workspaces) ?? []
        self.followUpQuestions = try container.decodeIfPresent([String].self, forKey: .followUpQuestions) ?? []
        self.teamState = try container.decodeIfPresent(JSONValue.self, forKey: .teamState)
        self.projects = try container.decodeIfPresent([BuddyBuilderProject].self, forKey: .projects)
        self.relationships = try container.decodeIfPresent(JSONValue.self, forKey: .relationships)
    }
}

public enum BuddyBuilderEvent: Codable, Sendable, Equatable {
    case created(result: BuddyBuilderResult)
    case updated(result: BuddyBuilderResult, revision: Int)
    case workCreated(result: BuddyBuilderResult, project: BuddyBuilderProject)
    case unknown(action: String)

    private enum CodingKeys: String, CodingKey {
        case action, result, revision, project
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let action = try container.decode(String.self, forKey: .action)
        switch action {
        case "created":
            self = .created(result: try container.decode(BuddyBuilderResult.self, forKey: .result))
        case "updated":
            let result = try container.decode(BuddyBuilderResult.self, forKey: .result)
            let revision = try container.decode(Int.self, forKey: .revision)
            self = .updated(result: result, revision: revision)
        case "work_created":
            let result = try container.decode(BuddyBuilderResult.self, forKey: .result)
            let project = try container.decode(BuddyBuilderProject.self, forKey: .project)
            self = .workCreated(result: result, project: project)
        default:
            self = .unknown(action: action)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .created(result):
            try container.encode("created", forKey: .action)
            try container.encode(result, forKey: .result)
        case let .updated(result, revision):
            try container.encode("updated", forKey: .action)
            try container.encode(result, forKey: .result)
            try container.encode(revision, forKey: .revision)
        case let .workCreated(result, project):
            try container.encode("work_created", forKey: .action)
            try container.encode(result, forKey: .result)
            try container.encode(project, forKey: .project)
        case let .unknown(action):
            try container.encode(action, forKey: .action)
        }
    }
}

/// Ordered transcript content part. Unknown `t` discriminants decode to `.unknown(kind:)`
/// so a newer server part never rejects the whole message page.
public enum ContentPart: Codable, Sendable, Equatable {
    case text(String)
    case tool(name: String, input: JSONValue?, displayText: String?, status: String?)
    case question(AskUserQuestion)
    case buddyBuilderResult(BuddyBuilderEvent)
    case buddyWorkerThread(BuddyWorkerThread)
    case expedition(id: String)
    case swarmLaunch(command: String)
    case unknown(kind: String)

    private enum CodingKeys: String, CodingKey {
        case t, text, name, input, displayText, status, question, event, thread, id, command, kind
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let tag = try container.decode(String.self, forKey: .t)
        switch tag {
        case "text":
            self = .text(try container.decode(String.self, forKey: .text))
        case "tool":
            let name = try container.decode(String.self, forKey: .name)
            let input = try container.decodeIfPresent(JSONValue.self, forKey: .input)
            let displayText = try container.decodeIfPresent(String.self, forKey: .displayText)
            let status = try container.decodeIfPresent(String.self, forKey: .status)
            self = .tool(name: name, input: input, displayText: displayText, status: status)
        case "question":
            self = .question(try container.decode(AskUserQuestion.self, forKey: .question))
        case "buddy_builder_result":
            self = .buddyBuilderResult(try container.decode(BuddyBuilderEvent.self, forKey: .event))
        case "buddy_worker_thread":
            self = .buddyWorkerThread(try container.decode(BuddyWorkerThread.self, forKey: .thread))
        case "expedition":
            self = .expedition(id: try container.decode(String.self, forKey: .id))
        case "swarm_launch":
            self = .swarmLaunch(command: try container.decode(String.self, forKey: .command))
        case "unknown":
            let kind = try container.decodeIfPresent(String.self, forKey: .kind) ?? "unknown"
            self = .unknown(kind: kind)
        default:
            self = .unknown(kind: tag)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .text(text):
            try container.encode("text", forKey: .t)
            try container.encode(text, forKey: .text)
        case let .tool(name, input, displayText, status):
            try container.encode("tool", forKey: .t)
            try container.encode(name, forKey: .name)
            try container.encodeIfPresent(input, forKey: .input)
            try container.encodeIfPresent(displayText, forKey: .displayText)
            try container.encodeIfPresent(status, forKey: .status)
        case let .question(question):
            try container.encode("question", forKey: .t)
            try container.encode(question, forKey: .question)
        case let .buddyBuilderResult(event):
            try container.encode("buddy_builder_result", forKey: .t)
            try container.encode(event, forKey: .event)
        case let .buddyWorkerThread(thread):
            try container.encode("buddy_worker_thread", forKey: .t)
            try container.encode(thread, forKey: .thread)
        case let .expedition(id):
            try container.encode("expedition", forKey: .t)
            try container.encode(id, forKey: .id)
        case let .swarmLaunch(command):
            try container.encode("swarm_launch", forKey: .t)
            try container.encode(command, forKey: .command)
        case let .unknown(kind):
            try container.encode("unknown", forKey: .t)
            try container.encode(kind, forKey: .kind)
        }
    }
}

public enum MessageBody: Codable, Sendable, Equatable {
    case text(String)
    case parts([ContentPart])

    /// Visible prose in order; structured tool and receipt parts have no prose projection.
    public var plainText: String {
        switch self {
        case let .text(text):
            return text
        case let .parts(parts):
            return parts.compactMap { part -> String? in
                if case let .text(text) = part { return text }
                return nil
            }.joined()
        }
    }

    private enum CodingKeys: String, CodingKey {
        case t, text, parts
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let tag = try container.decode(String.self, forKey: .t)
        switch tag {
        case "text":
            self = .text(try container.decode(String.self, forKey: .text))
        case "parts":
            self = .parts(try container.decode([ContentPart].self, forKey: .parts))
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .t,
                in: container,
                debugDescription: "Unknown MessageBody tag: \(tag)"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .text(text):
            try container.encode("text", forKey: .t)
            try container.encode(text, forKey: .text)
        case let .parts(parts):
            try container.encode("parts", forKey: .t)
            try container.encode(parts, forKey: .parts)
        }
    }
}

// MARK: - ConversationMessage & MessagePage

public enum MessageRole: String, Codable, Sendable, Equatable, Hashable {
    case user
    case assistant
    case system
}

public enum CompletionReason: String, Codable, Sendable, Equatable, Hashable {
    case success
    case error
    case outOfTokens = "out_of_tokens"
    case killed
}

public struct ConversationMessage: Codable, Sendable, Equatable {
    public var role: MessageRole
    public var body: MessageBody
    public var timestamp: FlexibleTimestamp
    public var completedAt: FlexibleTimestamp?
    public var completionReason: CompletionReason?

    public init(
        role: MessageRole,
        body: MessageBody,
        timestamp: FlexibleTimestamp,
        completedAt: FlexibleTimestamp? = nil,
        completionReason: CompletionReason? = nil
    ) {
        self.role = role
        self.body = body
        self.timestamp = timestamp
        self.completedAt = completedAt
        self.completionReason = completionReason
    }

    private enum CodingKeys: String, CodingKey {
        case role, body, content, timestamp, completedAt, completionReason
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.role = try container.decode(MessageRole.self, forKey: .role)
        if let body = try container.decodeIfPresent(MessageBody.self, forKey: .body) {
            self.body = body
        } else if let content = try container.decodeIfPresent(String.self, forKey: .content) {
            // Historical v3 shape fallback during reload skew.
            self.body = .text(content)
        } else {
            throw DecodingError.keyNotFound(
                CodingKeys.body,
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "ConversationMessage requires either 'body' or legacy 'content'"
                )
            )
        }
        self.timestamp = try container.decode(FlexibleTimestamp.self, forKey: .timestamp)
        self.completedAt = try container.decodeIfPresent(FlexibleTimestamp.self, forKey: .completedAt)
        self.completionReason = try container.decodeIfPresent(CompletionReason.self, forKey: .completionReason)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(role, forKey: .role)
        try container.encode(body, forKey: .body)
        try container.encode(timestamp, forKey: .timestamp)
        try container.encodeIfPresent(completedAt, forKey: .completedAt)
        try container.encodeIfPresent(completionReason, forKey: .completionReason)
    }
}

public struct MessagePage: Codable, Sendable, Equatable {
    public var epoch: Int
    public var total: Int
    public var afterSeq: Int
    public var messages: [ConversationMessage]

    public init(epoch: Int, total: Int, afterSeq: Int, messages: [ConversationMessage]) {
        self.epoch = epoch
        self.total = total
        self.afterSeq = afterSeq
        self.messages = messages
    }
}

// MARK: - SubAgents, Queue, TurnObservation, TurnAttemptSnapshot

public enum SubAgentStatus: String, Codable, Sendable, Equatable, Hashable {
    case pending
    case running
    case completed
    case error
}

public enum SubAgentStatusSource: String, Codable, Sendable, Equatable, Hashable {
    case native
    case inferredParentCompletion = "inferred_parent_completion"
    case recoveredFromDisk = "recovered_from_disk"
}

public struct SubAgent: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var description: String
    public var status: SubAgentStatus
    public var toolUses: Int
    public var tokens: Int
    public var currentAction: String?
    public var startedAt: FlexibleTimestamp
    public var completedAt: FlexibleTimestamp?
    public var providerThreadId: String?
    public var rawStatus: String?
    public var statusSource: SubAgentStatusSource?

    public init(
        id: String,
        description: String,
        status: SubAgentStatus,
        toolUses: Int,
        tokens: Int,
        currentAction: String? = nil,
        startedAt: FlexibleTimestamp,
        completedAt: FlexibleTimestamp? = nil,
        providerThreadId: String? = nil,
        rawStatus: String? = nil,
        statusSource: SubAgentStatusSource? = nil
    ) {
        self.id = id
        self.description = description
        self.status = status
        self.toolUses = toolUses
        self.tokens = tokens
        self.currentAction = currentAction
        self.startedAt = startedAt
        self.completedAt = completedAt
        self.providerThreadId = providerThreadId
        self.rawStatus = rawStatus
        self.statusSource = statusSource
    }
}

public enum QueuedMessageStatus: String, Codable, Sendable, Equatable, Hashable {
    case pending
    case sending
}

public struct QueuedMessage: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var content: String
    public var queuedAt: FlexibleTimestamp
    public var status: QueuedMessageStatus

    public init(id: String, content: String, queuedAt: FlexibleTimestamp, status: QueuedMessageStatus) {
        self.id = id
        self.content = content
        self.queuedAt = queuedAt
        self.status = status
    }
}

public struct TurnObservation: Codable, Sendable, Equatable {
    public var observedModel: String?
    public var usage: ProviderTurnUsage?

    public init(observedModel: String? = nil, usage: ProviderTurnUsage? = nil) {
        self.observedModel = observedModel
        self.usage = usage
    }
}

public enum TurnAttemptState: String, Codable, Sendable, Equatable, Hashable {
    case queued
    case starting
    case running
    case stopping
    case succeeded
    case failed
    case cancelled
    case interrupted
}

public enum TurnTerminalCause: String, Codable, Sendable, Equatable, Hashable {
    case providerComplete = "provider_complete"
    case providerError = "provider_error"
    case outOfTokens = "out_of_tokens"
    case userStop = "user_stop"
    case processKilled = "process_killed"
    case processExit = "process_exit"
    case spawnFailed = "spawn_failed"
    case idleTimeout = "idle_timeout"
    case bridgeTimeout = "bridge_timeout"
    case providerIdleTimeout = "provider_idle_timeout"
    case maxRuntimeTimeout = "max_runtime_timeout"
    case timeout
    case serverRestart = "server_restart"
    case unknown
}

public enum TurnActivitySource: String, Codable, Sendable, Equatable, Hashable {
    case runtime
    case providerEvent = "provider_event"
    case agentCliHeartbeat = "agent_cli_heartbeat"
    case nativeSession = "native_session"
    case legacyUnknown = "legacy_unknown"
}

public struct TurnHeartbeat: Codable, Sendable, Equatable {
    public var unifiedEventSilentSeconds: Double?
    public var rawStdoutSilentSeconds: Double?
    public var phase: String?
    public var stdoutStreamEvent: String?
    public var stdoutReadableFlowing: Bool?
    public var stdoutReadableLengthBytes: Double?
    public var nativeSessionAvailable: Bool?
    public var nativeSessionAdvanced: Bool?
    public var nativeSessionSilentSeconds: Double?
    public var nativeSessionSizeBytes: Double?

    public init(
        unifiedEventSilentSeconds: Double? = nil,
        rawStdoutSilentSeconds: Double? = nil,
        phase: String? = nil,
        stdoutStreamEvent: String? = nil,
        stdoutReadableFlowing: Bool? = nil,
        stdoutReadableLengthBytes: Double? = nil,
        nativeSessionAvailable: Bool? = nil,
        nativeSessionAdvanced: Bool? = nil,
        nativeSessionSilentSeconds: Double? = nil,
        nativeSessionSizeBytes: Double? = nil
    ) {
        self.unifiedEventSilentSeconds = unifiedEventSilentSeconds
        self.rawStdoutSilentSeconds = rawStdoutSilentSeconds
        self.phase = phase
        self.stdoutStreamEvent = stdoutStreamEvent
        self.stdoutReadableFlowing = stdoutReadableFlowing
        self.stdoutReadableLengthBytes = stdoutReadableLengthBytes
        self.nativeSessionAvailable = nativeSessionAvailable
        self.nativeSessionAdvanced = nativeSessionAdvanced
        self.nativeSessionSilentSeconds = nativeSessionSilentSeconds
        self.nativeSessionSizeBytes = nativeSessionSizeBytes
    }
}

public struct TurnAttemptActivity: Codable, Sendable, Equatable {
    public var source: TurnActivitySource
    public var providerEventType: String
    public var providerEventSource: String?
    public var heartbeat: TurnHeartbeat?

    public init(
        source: TurnActivitySource,
        providerEventType: String,
        providerEventSource: String? = nil,
        heartbeat: TurnHeartbeat? = nil
    ) {
        self.source = source
        self.providerEventType = providerEventType
        self.providerEventSource = providerEventSource
        self.heartbeat = heartbeat
    }
}

public struct TurnAttemptSnapshot: Codable, Sendable, Equatable {
    public var attemptId: String
    public var conversationId: String
    public var queueMessageId: String?
    public var providerSessionId: String?
    public var originServerBootId: String
    public var state: TurnAttemptState
    public var stateTimestamps: [String: String]
    public var terminalCause: TurnTerminalCause?
    public var createdAt: String
    public var updatedAt: String
    public var lastActivityAt: String?
    public var lastActivity: TurnAttemptActivity?
    public var lastBridgeActivityAt: String?
    public var lastProviderProgressAt: String?
    public var startedAt: String?
    public var terminalAt: String?

    public init(
        attemptId: String,
        conversationId: String,
        queueMessageId: String? = nil,
        providerSessionId: String? = nil,
        originServerBootId: String,
        state: TurnAttemptState,
        stateTimestamps: [String: String] = [:],
        terminalCause: TurnTerminalCause? = nil,
        createdAt: String,
        updatedAt: String,
        lastActivityAt: String? = nil,
        lastActivity: TurnAttemptActivity? = nil,
        lastBridgeActivityAt: String? = nil,
        lastProviderProgressAt: String? = nil,
        startedAt: String? = nil,
        terminalAt: String? = nil
    ) {
        self.attemptId = attemptId
        self.conversationId = conversationId
        self.queueMessageId = queueMessageId
        self.providerSessionId = providerSessionId
        self.originServerBootId = originServerBootId
        self.state = state
        self.stateTimestamps = stateTimestamps
        self.terminalCause = terminalCause
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.lastActivityAt = lastActivityAt
        self.lastActivity = lastActivity
        self.lastBridgeActivityAt = lastBridgeActivityAt
        self.lastProviderProgressAt = lastProviderProgressAt
        self.startedAt = startedAt
        self.terminalAt = terminalAt
    }
}

// MARK: - ConversationDetail

public struct ConversationDetail: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var sessionId: String
    public var row: ConversationRow?
    public var config: ConversationConfigState
    public var queue: [QueuedMessage]
    public var subAgents: [SubAgent]
    public var latestTurn: TurnObservation
    public var latestAttempt: TurnAttemptSnapshot?

    public init(
        id: String,
        sessionId: String,
        row: ConversationRow? = nil,
        config: ConversationConfigState,
        queue: [QueuedMessage] = [],
        subAgents: [SubAgent] = [],
        latestTurn: TurnObservation = TurnObservation(),
        latestAttempt: TurnAttemptSnapshot? = nil
    ) {
        self.id = id
        self.sessionId = sessionId
        self.row = row
        self.config = config
        self.queue = queue
        self.subAgents = subAgents
        self.latestTurn = latestTurn
        self.latestAttempt = latestAttempt
    }

    private enum CodingKeys: String, CodingKey {
        case id, sessionId, row, config, queue, subAgents, latestTurn, latestAttempt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.sessionId = try container.decode(String.self, forKey: .sessionId)
        self.row = try container.decodeIfPresent(ConversationRow.self, forKey: .row)
        self.config = try container.decode(ConversationConfigState.self, forKey: .config)
        self.queue = try container.decode([QueuedMessage].self, forKey: .queue)
        self.subAgents = try container.decode([SubAgent].self, forKey: .subAgents)
        self.latestTurn = try container.decode(TurnObservation.self, forKey: .latestTurn)
        self.latestAttempt = try container.decodeIfPresent(TurnAttemptSnapshot.self, forKey: .latestAttempt)
    }
}

// MARK: - RowPatch

/// Incremental row/detail patch matching `RowPatchSchema` in `shared/src/conversation.ts`.
public enum RowPatch: Codable, Sendable, Equatable {
    case run(RunState)
    case done(Bool)
    case label(String)
    case activity(activityAt: Double, messageCount: Int)
    case config(state: ConversationConfigState, commandId: String?)
    case queue([QueuedMessage])
    case session(sessionId: String)
    case subAgent(SubAgent)
    case turn(latestTurn: TurnObservation)
    case attempt(latestAttempt: TurnAttemptSnapshot?)
    case rewritten
    case unknown(t: String)

    /// Apply this patch to a list row, leaving unrelated fields unchanged.
    public func apply(to row: ConversationRow) -> ConversationRow {
        switch self {
        case let .run(run):
            guard row.run != run else { return row }
            var copy = row
            copy.run = run
            return copy
        case let .done(done):
            guard row.done != done else { return row }
            var copy = row
            copy.done = done
            return copy
        case let .label(label):
            guard row.label != label else { return row }
            var copy = row
            copy.label = label
            return copy
        case let .activity(activityAt, messageCount):
            guard row.activityAt != activityAt || row.messageCount != messageCount else { return row }
            var copy = row
            copy.activityAt = activityAt
            copy.messageCount = messageCount
            return copy
        case let .config(state, _):
            guard row.provider != state.config.provider else { return row }
            var copy = row
            copy.provider = state.config.provider
            return copy
        case .queue, .session, .subAgent, .turn, .attempt, .rewritten, .unknown:
            return row
        }
    }

    /// Apply this patch to a loaded `ConversationDetail`, keeping only the newest `SUBAGENT_LIMIT` sub-agents.
    public func apply(to detail: ConversationDetail) -> ConversationDetail {
        var copy = detail
        switch self {
        case let .config(state, _):
            copy.config = state
            return copy
        case let .queue(queue):
            copy.queue = queue
            return copy
        case let .session(sessionId):
            copy.sessionId = sessionId
            return copy
        case let .subAgent(agent):
            if let index = copy.subAgents.firstIndex(where: { $0.id == agent.id }) {
                copy.subAgents[index] = agent
            } else {
                copy.subAgents.append(agent)
                if copy.subAgents.count > SUBAGENT_LIMIT {
                    copy.subAgents = Array(copy.subAgents.suffix(SUBAGENT_LIMIT))
                }
            }
            return copy
        case let .turn(latestTurn):
            copy.latestTurn = latestTurn
            return copy
        case let .attempt(latestAttempt):
            copy.latestAttempt = latestAttempt
            return copy
        case .run, .done, .label, .activity, .rewritten, .unknown:
            return detail
        }
    }

    private enum CodingKeys: String, CodingKey {
        case t, run, done, label, activityAt, messageCount, state, commandId
        case queue, sessionId, subAgent, latestTurn, latestAttempt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let tag = try container.decode(String.self, forKey: .t)
        switch tag {
        case "run":
            self = .run(try container.decode(RunState.self, forKey: .run))
        case "done":
            self = .done(try container.decode(Bool.self, forKey: .done))
        case "label":
            self = .label(try container.decode(String.self, forKey: .label))
        case "activity":
            let activityAt = try container.decode(Double.self, forKey: .activityAt)
            let messageCount = try container.decode(Int.self, forKey: .messageCount)
            self = .activity(activityAt: activityAt, messageCount: messageCount)
        case "config":
            let state = try container.decode(ConversationConfigState.self, forKey: .state)
            let commandId = try container.decodeIfPresent(String.self, forKey: .commandId)
            self = .config(state: state, commandId: commandId)
        case "queue":
            self = .queue(try container.decode([QueuedMessage].self, forKey: .queue))
        case "session":
            self = .session(sessionId: try container.decode(String.self, forKey: .sessionId))
        case "subagent":
            self = .subAgent(try container.decode(SubAgent.self, forKey: .subAgent))
        case "turn":
            self = .turn(latestTurn: try container.decode(TurnObservation.self, forKey: .latestTurn))
        case "attempt":
            self = .attempt(latestAttempt: try container.decodeIfPresent(TurnAttemptSnapshot.self, forKey: .latestAttempt))
        case "rewritten":
            self = .rewritten
        default:
            self = .unknown(t: tag)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .run(run):
            try container.encode("run", forKey: .t)
            try container.encode(run, forKey: .run)
        case let .done(done):
            try container.encode("done", forKey: .t)
            try container.encode(done, forKey: .done)
        case let .label(label):
            try container.encode("label", forKey: .t)
            try container.encode(label, forKey: .label)
        case let .activity(activityAt, messageCount):
            try container.encode("activity", forKey: .t)
            try container.encode(activityAt, forKey: .activityAt)
            try container.encode(messageCount, forKey: .messageCount)
        case let .config(state, commandId):
            try container.encode("config", forKey: .t)
            try container.encode(state, forKey: .state)
            try container.encode(commandId, forKey: .commandId)
        case let .queue(queue):
            try container.encode("queue", forKey: .t)
            try container.encode(queue, forKey: .queue)
        case let .session(sessionId):
            try container.encode("session", forKey: .t)
            try container.encode(sessionId, forKey: .sessionId)
        case let .subAgent(agent):
            try container.encode("subagent", forKey: .t)
            try container.encode(agent, forKey: .subAgent)
        case let .turn(latestTurn):
            try container.encode("turn", forKey: .t)
            try container.encode(latestTurn, forKey: .latestTurn)
        case let .attempt(latestAttempt):
            try container.encode("attempt", forKey: .t)
            try container.encode(latestAttempt, forKey: .latestAttempt)
        case .rewritten:
            try container.encode("rewritten", forKey: .t)
        case let .unknown(tag):
            try container.encode(tag, forKey: .t)
        }
    }
}
