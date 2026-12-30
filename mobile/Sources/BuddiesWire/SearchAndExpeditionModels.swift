import Foundation

// MARK: - Buddy workspace search (`GET /api/buddies/workspaces/:workspaceId/search`)

public struct SearchResults: Codable, Sendable, Equatable {
    public var channels: [Channel]
    public var posts: [Post]

    public init(channels: [Channel] = [], posts: [Post] = []) {
        self.channels = channels
        self.posts = posts
    }
}

// MARK: - Mobile access & pairing (`GET /api/mobile-access`, `POST /api/mobile-access/pairing`)

public enum MobileAccessKeyLocation: Codable, Sendable, Equatable, Hashable {
    case file(path: String)
    case env
    case unknown(kind: String)

    private enum CodingKeys: String, CodingKey {
        case kind, path
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "file":
            self = .file(path: try container.decode(String.self, forKey: .path))
        case "env":
            self = .env
        default:
            self = .unknown(kind: kind)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .file(path):
            try container.encode("file", forKey: .kind)
            try container.encode(path, forKey: .path)
        case .env:
            try container.encode("env", forKey: .kind)
        case let .unknown(kind):
            try container.encode(kind, forKey: .kind)
        }
    }
}

public enum MobileAccess: Codable, Sendable, Equatable, Hashable {
    case tailscaleMissing
    case tailscaleStopped(state: String)
    case accessKeyMissing(command: String, exposed: Bool)
    case serveMissing(host: String, command: String)
    case ready(url: String, funnel: Bool, key: MobileAccessKeyLocation)
    case failed(message: String)
    case unknown(kind: String)

    private enum CodingKeys: String, CodingKey {
        case kind, state, command, exposed, host, url, funnel, key, message
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "tailscale_missing":
            self = .tailscaleMissing
        case "tailscale_stopped":
            self = .tailscaleStopped(state: try container.decode(String.self, forKey: .state))
        case "access_key_missing":
            let command = try container.decode(String.self, forKey: .command)
            let exposed = try container.decode(Bool.self, forKey: .exposed)
            self = .accessKeyMissing(command: command, exposed: exposed)
        case "serve_missing":
            let host = try container.decode(String.self, forKey: .host)
            let command = try container.decode(String.self, forKey: .command)
            self = .serveMissing(host: host, command: command)
        case "ready":
            let url = try container.decode(String.self, forKey: .url)
            let funnel = try container.decode(Bool.self, forKey: .funnel)
            let key = try container.decode(MobileAccessKeyLocation.self, forKey: .key)
            self = .ready(url: url, funnel: funnel, key: key)
        case "failed":
            self = .failed(message: try container.decode(String.self, forKey: .message))
        default:
            self = .unknown(kind: kind)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .tailscaleMissing:
            try container.encode("tailscale_missing", forKey: .kind)
        case let .tailscaleStopped(state):
            try container.encode("tailscale_stopped", forKey: .kind)
            try container.encode(state, forKey: .state)
        case let .accessKeyMissing(command, exposed):
            try container.encode("access_key_missing", forKey: .kind)
            try container.encode(command, forKey: .command)
            try container.encode(exposed, forKey: .exposed)
        case let .serveMissing(host, command):
            try container.encode("serve_missing", forKey: .kind)
            try container.encode(host, forKey: .host)
            try container.encode(command, forKey: .command)
        case let .ready(url, funnel, key):
            try container.encode("ready", forKey: .kind)
            try container.encode(url, forKey: .url)
            try container.encode(funnel, forKey: .funnel)
            try container.encode(key, forKey: .key)
        case let .failed(message):
            try container.encode("failed", forKey: .kind)
            try container.encode(message, forKey: .message)
        case let .unknown(kind):
            try container.encode(kind, forKey: .kind)
        }
    }
}

public struct MobilePairing: Codable, Sendable, Equatable, Hashable {
    public var url: String
    public var svg: String
    /// Epoch milliseconds when the single-use pairing code expires.
    public var expiresAt: Double

    public var expiresDate: Date {
        Date(timeIntervalSince1970: expiresAt / 1000.0)
    }

    public init(url: String, svg: String, expiresAt: Double) {
        self.url = url
        self.svg = svg
        self.expiresAt = expiresAt
    }
}

// MARK: - Expeditions (`GET /api/expeditions`, `GET /api/expeditions/:id`)

public struct ExpeditionBudget: Codable, Sendable, Equatable, Hashable {
    public var usd: Double?
    public var hours: Double

    public init(usd: Double? = nil, hours: Double) {
        self.usd = usd
        self.hours = hours
    }
}

public struct ExpeditionStart: Codable, Sendable, Equatable, Hashable {
    public var commit: String
    public var line: String

    public init(commit: String, line: String) {
        self.commit = commit
        self.line = line
    }
}

public struct ExpeditionWaveItem: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var key: String
    public var who: String
    public var usd: Double?

    public var id: String { key }

    public init(key: String, who: String, usd: Double? = nil) {
        self.key = key
        self.who = who
        self.usd = usd
    }
}

public struct ExpeditionPreview: Codable, Sendable, Equatable {
    public var goal: String
    public var leader: String
    public var repo: String
    public var start: ExpeditionStart?
    public var budget: ExpeditionBudget
    public var costUsd: Double?
    public var firstWave: [ExpeditionWaveItem]
    public var defaults: [String]

    public init(
        goal: String,
        leader: String,
        repo: String,
        start: ExpeditionStart? = nil,
        budget: ExpeditionBudget,
        costUsd: Double? = nil,
        firstWave: [ExpeditionWaveItem],
        defaults: [String]
    ) {
        self.goal = goal
        self.leader = leader
        self.repo = repo
        self.start = start
        self.budget = budget
        self.costUsd = costUsd
        self.firstWave = firstWave
        self.defaults = defaults
    }
}

public struct ExpeditionProposalInfo: Codable, Sendable, Equatable {
    public var hash: String
    public var preview: ExpeditionPreview

    public init(hash: String, preview: ExpeditionPreview) {
        self.hash = hash
        self.preview = preview
    }
}

public struct ExpeditionProposal: Codable, Sendable, Equatable {
    public var file: String
    public var hash: String
    public var workspaceId: String
    public var source: String?
    public var preview: ExpeditionPreview

    public init(
        file: String,
        hash: String,
        workspaceId: String,
        source: String? = nil,
        preview: ExpeditionPreview
    ) {
        self.file = file
        self.hash = hash
        self.workspaceId = workspaceId
        self.source = source
        self.preview = preview
    }
}

public struct ExpeditionStep: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var key: String
    /// Present in `ExpeditionView` (and emitted by Rust `run_row`); optional on list rows.
    public var hash: String?
    public var who: String
    public var state: String
    public var cost: Double
    public var attempt: Int?
    public var why: String?
    public var conversationId: String?
    public var commit: String?

    public var id: String { key }

    public init(
        key: String,
        hash: String? = nil,
        who: String,
        state: String,
        cost: Double,
        attempt: Int? = nil,
        why: String? = nil,
        conversationId: String? = nil,
        commit: String? = nil
    ) {
        self.key = key
        self.hash = hash
        self.who = who
        self.state = state
        self.cost = cost
        self.attempt = attempt
        self.why = why
        self.conversationId = conversationId
        self.commit = commit
    }
}

public enum ExpeditionQuestionKind: Codable, Sendable, Equatable, Hashable {
    case text
    case confirm
    case manager
    case unknown(String)

    public var rawValue: String {
        switch self {
        case .text: return "text"
        case .confirm: return "confirm"
        case .manager: return "manager"
        case let .unknown(value): return value
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        switch raw {
        case "text": self = .text
        case "confirm": self = .confirm
        case "manager": self = .manager
        default: self = .unknown(raw)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public struct ExpeditionQuestion: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var key: String
    public var question: String
    public var kind: ExpeditionQuestionKind

    public var id: String { key }

    public init(key: String, question: String, kind: ExpeditionQuestionKind) {
        self.key = key
        self.question = question
        self.kind = kind
    }
}

public struct ExpeditionDiscussion: Codable, Sendable, Equatable, Hashable {
    public var channelId: String
    public var rootId: String

    public init(channelId: String, rootId: String) {
        self.channelId = channelId
        self.rootId = rootId
    }
}

/// Persistent owner chat thread for an expedition (`POST /api/expeditions/{id}/chat`).
public struct ExpeditionChatRef: Codable, Sendable, Equatable, Hashable {
    public var channelId: String
    public var rootId: String
    public var buddyId: String

    public init(channelId: String, rootId: String, buddyId: String) {
        self.channelId = channelId
        self.rootId = rootId
        self.buddyId = buddyId
    }
}

/// Forward-compatible expedition status (`shared/src/expedition.ts` & `crates/unleashd-server/src/expedition.rs`).
/// Unknown status strings decode to `.unknown(raw)` instead of rejecting the whole list.
public enum ExpeditionStatus: Codable, Sendable, Equatable, Hashable {
    case proposed
    case declined
    case running
    case paused
    case held
    case met
    case stopped
    case unknown(String)

    public var rawValue: String {
        switch self {
        case .proposed: return "proposed"
        case .declined: return "declined"
        case .running: return "running"
        case .paused: return "paused"
        case .held: return "held"
        case .met: return "met"
        case .stopped: return "stopped"
        case let .unknown(value): return value
        }
    }

    public init(rawValue: String) {
        switch rawValue {
        case "proposed": self = .proposed
        case "declined": self = .declined
        case "running": self = .running
        case "paused": self = .paused
        case "held": self = .held
        case "met": self = .met
        case "stopped": self = .stopped
        default: self = .unknown(rawValue)
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.init(rawValue: try container.decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// Display state derived by `expeditionState(row)` in `shared/src/expedition.ts`.
public enum ExpeditionState: String, Codable, Sendable, Equatable, Hashable {
    case proposed
    case declined
    case running
    case waiting
    case paused
    case held
    case done
    case stopped
    case unknown
}

public func expeditionDisplayState(status: ExpeditionStatus, hasQuestions: Bool) -> ExpeditionState {
    switch status {
    case .proposed: return .proposed
    case .declined: return .declined
    case .running: return hasQuestions ? .waiting : .running
    case .paused: return .paused
    case .held: return .held
    case .met: return .done
    case .stopped: return .stopped
    case .unknown: return .unknown
    }
}

public struct ExpeditionView: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var workspaceId: String
    /// Epoch milliseconds.
    public var at: Double
    /// Present for runs and proposals with a checkout; optional to match `GET /api/expeditions/{id}`.
    public var repo: String?
    public var managerId: String
    public var status: ExpeditionStatus
    public var goal: String
    public var budget: ExpeditionBudget
    public var spend: Double
    public var reserved: Double
    public var steps: [ExpeditionStep]
    public var questions: [ExpeditionQuestion]
    /// Omitted by the server on unapproved proposals (`proposal_row`); defaults to `[]`.
    public var versions: [Int]
    public var discussion: ExpeditionDiscussion?
    public var chat: ExpeditionChatRef?
    public var reason: String?
    public var mainRepo: String?
    public var proposal: ExpeditionProposalInfo?
    /// Epoch milliseconds when the run's state last changed.
    public var updatedAt: Double?
    public var workspaceName: String?
    public var managerName: String?

    public var atDate: Date {
        Date(timeIntervalSince1970: at / 1000.0)
    }

    public var updatedDate: Date? {
        updatedAt.map { Date(timeIntervalSince1970: $0 / 1000.0) }
    }

    public var displayState: ExpeditionState {
        expeditionDisplayState(status: status, hasQuestions: !questions.isEmpty)
    }

    private enum CodingKeys: String, CodingKey {
        case id, workspaceId, at, repo, managerId, status, goal, budget
        case spend, reserved, steps, questions, versions, discussion, chat, reason
        case mainRepo, proposal, updatedAt, workspaceName, managerName
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        workspaceId = try container.decodeIfPresent(String.self, forKey: .workspaceId) ?? "local"
        at = try container.decodeIfPresent(Double.self, forKey: .at) ?? 0
        repo = try container.decodeIfPresent(String.self, forKey: .repo)
        managerId = try container.decodeIfPresent(String.self, forKey: .managerId) ?? ""
        status = try container.decode(ExpeditionStatus.self, forKey: .status)
        goal = try container.decode(String.self, forKey: .goal)
        budget = try container.decode(ExpeditionBudget.self, forKey: .budget)
        spend = try container.decodeIfPresent(Double.self, forKey: .spend) ?? 0
        reserved = try container.decodeIfPresent(Double.self, forKey: .reserved) ?? 0
        steps = try container.decodeIfPresent([ExpeditionStep].self, forKey: .steps) ?? []
        questions = try container.decodeIfPresent([ExpeditionQuestion].self, forKey: .questions) ?? []
        versions = try container.decodeIfPresent([Int].self, forKey: .versions) ?? []
        discussion = try container.decodeIfPresent(ExpeditionDiscussion.self, forKey: .discussion)
        chat = try container.decodeIfPresent(ExpeditionChatRef.self, forKey: .chat)
        reason = try container.decodeIfPresent(String.self, forKey: .reason)
        mainRepo = try container.decodeIfPresent(String.self, forKey: .mainRepo)
        proposal = try container.decodeIfPresent(ExpeditionProposalInfo.self, forKey: .proposal)
        updatedAt = try container.decodeIfPresent(Double.self, forKey: .updatedAt)
        workspaceName = try container.decodeIfPresent(String.self, forKey: .workspaceName)
        managerName = try container.decodeIfPresent(String.self, forKey: .managerName)
    }

    public init(
        id: String,
        workspaceId: String,
        at: Double,
        repo: String? = nil,
        managerId: String,
        status: ExpeditionStatus,
        goal: String,
        budget: ExpeditionBudget,
        spend: Double,
        reserved: Double,
        steps: [ExpeditionStep],
        questions: [ExpeditionQuestion],
        versions: [Int] = [],
        discussion: ExpeditionDiscussion? = nil,
        reason: String? = nil,
        mainRepo: String? = nil,
        proposal: ExpeditionProposalInfo? = nil,
        updatedAt: Double? = nil,
        workspaceName: String? = nil,
        managerName: String? = nil,
        chat: ExpeditionChatRef? = nil
    ) {
        self.id = id
        self.workspaceId = workspaceId
        self.at = at
        self.repo = repo
        self.managerId = managerId
        self.status = status
        self.goal = goal
        self.budget = budget
        self.spend = spend
        self.reserved = reserved
        self.steps = steps
        self.questions = questions
        self.versions = versions
        self.discussion = discussion
        self.chat = chat
        self.reason = reason
        self.mainRepo = mainRepo
        self.proposal = proposal
        self.updatedAt = updatedAt
        self.workspaceName = workspaceName
        self.managerName = managerName
    }
}

public struct ExpeditionRow: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var workspaceId: String
    /// Epoch milliseconds.
    public var at: Double
    public var repo: String?
    public var managerId: String
    public var status: ExpeditionStatus
    public var goal: String
    public var budget: ExpeditionBudget
    public var spend: Double
    public var reserved: Double
    public var reason: String?
    public var steps: [ExpeditionStep]
    public var questions: [ExpeditionQuestion]
    public var versions: [Int]?
    public var discussion: ExpeditionDiscussion?
    public var chat: ExpeditionChatRef?
    public var mainRepo: String?
    public var proposal: ExpeditionProposalInfo?
    /// Epoch milliseconds when the run's state last changed.
    public var updatedAt: Double?
    public var workspaceName: String?
    public var managerName: String?

    public var atDate: Date {
        Date(timeIntervalSince1970: at / 1000.0)
    }

    public var updatedDate: Date? {
        updatedAt.map { Date(timeIntervalSince1970: $0 / 1000.0) }
    }

    public var displayState: ExpeditionState {
        expeditionDisplayState(status: status, hasQuestions: !questions.isEmpty)
    }

    public init(
        id: String,
        workspaceId: String,
        at: Double,
        repo: String? = nil,
        managerId: String,
        status: ExpeditionStatus,
        goal: String,
        budget: ExpeditionBudget,
        spend: Double,
        reserved: Double,
        reason: String? = nil,
        steps: [ExpeditionStep] = [],
        questions: [ExpeditionQuestion] = [],
        versions: [Int]? = nil,
        discussion: ExpeditionDiscussion? = nil,
        mainRepo: String? = nil,
        proposal: ExpeditionProposalInfo? = nil,
        updatedAt: Double? = nil,
        workspaceName: String? = nil,
        managerName: String? = nil,
        chat: ExpeditionChatRef? = nil
    ) {
        self.id = id
        self.workspaceId = workspaceId
        self.at = at
        self.repo = repo
        self.managerId = managerId
        self.status = status
        self.goal = goal
        self.budget = budget
        self.spend = spend
        self.reserved = reserved
        self.reason = reason
        self.steps = steps
        self.questions = questions
        self.versions = versions
        self.discussion = discussion
        self.chat = chat
        self.mainRepo = mainRepo
        self.proposal = proposal
        self.updatedAt = updatedAt
        self.workspaceName = workspaceName
        self.managerName = managerName
    }
}

// MARK: - File upload (`POST /api/upload`)

/// Response from `POST /api/upload` (server returns `BuddyMediaResult` shape).
public struct UploadResponse: Codable, Sendable, Equatable {
    public var files: [MediaFile]

    public init(files: [MediaFile] = []) {
        self.files = files
    }
}
