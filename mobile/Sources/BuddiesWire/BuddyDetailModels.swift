import Foundation

// MARK: - Buddy Detail Tabs

/// Canonical tabs on the native Buddy Detail screen, matching `EMPLOYEE_TABS` in
/// `client/src/components/buddies/buddy-tabs.ts`.
public enum BuddyDetailTab: String, CaseIterable, Codable, Sendable, Identifiable {
    case overview = "conversations"
    case work = "work"
    case messages = "mailbox"
    case workers = "background"
    case runs = "runs"
    case schedules = "schedules"
    case memory = "memory"
    case workingMemory = "working-memory"
    case longTermMemory = "long-term-memory"
    case recentTasks = "recent-tasks"
    case settings = "settings"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .overview: "Chats"
        case .work: "Work"
        case .messages: "Messages"
        case .workers: "Workers"
        case .runs: "Runs"
        case .schedules: "Schedules"
        case .memory: "Memory"
        case .workingMemory: "Working"
        case .longTermMemory: "Long-term"
        case .recentTasks: "Recent"
        case .settings: "Settings"
        }
    }

    public var systemImage: String {
        switch self {
        case .overview: "bubble.left.and.bubble.right"
        case .work: "checklist"
        case .messages: "envelope"
        case .workers: "cpu"
        case .runs: "bolt.horizontal"
        case .schedules: "calendar.badge.clock"
        case .memory: "brain.head.profile"
        case .workingMemory: "tray.full"
        case .longTermMemory: "books.vertical"
        case .recentTasks: "clock.arrow.circlepath"
        case .settings: "gearshape"
        }
    }

    /// Parses URL/route tab strings (including legacy web aliases) into a canonical tab.
    public static func parse(_ raw: String?) -> BuddyDetailTab {
        guard let normalized = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !normalized.isEmpty else {
            return .overview
        }
        switch normalized {
        case "overview", "conversations", "chats":
            return .overview
        case "work", "tasks":
            return .work
        case "messages", "mailbox", "dms", "dm":
            return .messages
        case "workers", "background", "background-workers":
            return .workers
        case "runs":
            return .runs
        case "schedules", "automations":
            return .schedules
        case "memory":
            return .memory
        case "working-memory", "working":
            return .workingMemory
        case "long-term-memory", "long-term", "long_term":
            return .longTermMemory
        case "recent-tasks", "recent":
            return .recentTasks
        case "settings":
            return .settings
        default:
            return .overview
        }
    }
}

// MARK: - Runs

/// Compact, UI-friendly Buddy run record matching `GET /api/buddies/runs` and `GET /api/buddies/{id}`.
public struct BuddyRunRecord: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: String
    public var status: RunStatus
    public var purpose: String?
    public var taskId: String?
    public var taskTitle: String?
    public var conversationId: String?
    public var startedAt: String?
    public var endedAt: String?
    public var errorCode: String?
    public var error: String?
    public var model: String?
    public var createdAt: String?
    public var input: RunInput?

    public init(
        id: String,
        status: RunStatus,
        purpose: String? = nil,
        taskId: String? = nil,
        taskTitle: String? = nil,
        conversationId: String? = nil,
        startedAt: String? = nil,
        endedAt: String? = nil,
        errorCode: String? = nil,
        error: String? = nil,
        model: String? = nil,
        createdAt: String? = nil,
        input: RunInput? = nil
    ) {
        self.id = id
        self.status = status
        self.purpose = purpose
        self.taskId = taskId
        self.taskTitle = taskTitle
        self.conversationId = conversationId
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.errorCode = errorCode
        self.error = error
        self.model = model
        self.createdAt = createdAt
        self.input = input
    }

    /// Adapts a full `Run` from the Rust server into a `BuddyRunRecord`.
    public init(run: Run, taskTitle: String? = nil) {
        self.id = run.id
        self.status = run.status
        self.purpose = run.body
        self.taskId = run.taskId
        self.taskTitle = taskTitle
        self.conversationId = run.conversationId
        self.startedAt = run.startedAt
        self.endedAt = run.endedAt
        self.errorCode = run.errorCode
        self.error = run.error
        self.model = run.ran?.model ?? run.config?.model
        self.createdAt = run.createdAt
        self.input = run.input
    }

    public var isCancellable: Bool {
        status == .queued || status == .running
    }

    public var sortTimestamp: String {
        endedAt ?? startedAt ?? createdAt ?? ""
    }

    public var displayTitle: String {
        if let taskTitle, !taskTitle.isEmpty { return taskTitle }
        if let purpose, !purpose.isEmpty { return purpose }
        if let input {
            switch input {
            case .chat: return "Chat turn"
            case .post: return "Answering a post"
            case .deliver: return "New posts in a thread"
            case .message: return "Message on a request"
            case .unknown(let raw): return raw.replacingOccurrences(of: "_", with: " ").capitalized
            }
        }
        return "Run \(id.prefix(8))"
    }
}

// MARK: - Schedules

/// Buddy schedule record matching `GET /api/buddies/{buddyId}/schedules`.
public struct BuddyScheduleRecord: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var cron: String
    public var timezone: String
    public var prompt: String
    public var enabled: Bool
    public var taskId: String?
    public var lastRunAt: String?
    public var nextRunAt: String?
    public var archivedAt: String?

    public init(
        id: String,
        name: String,
        cron: String,
        timezone: String,
        prompt: String,
        enabled: Bool,
        taskId: String? = nil,
        lastRunAt: String? = nil,
        nextRunAt: String? = nil,
        archivedAt: String? = nil
    ) {
        self.id = id
        self.name = name
        self.cron = cron
        self.timezone = timezone
        self.prompt = prompt
        self.enabled = enabled
        self.taskId = taskId
        self.lastRunAt = lastRunAt
        self.nextRunAt = nextRunAt
        self.archivedAt = archivedAt
    }

    /// Adapts a `Schedule` wire record (deriving `lastRunAt` from matching schedule runs when supplied).
    public init(schedule: Schedule, lastRunAt: String? = nil) {
        self.id = schedule.id
        self.name = schedule.name
        self.cron = schedule.cron
        self.timezone = schedule.timezone
        self.prompt = schedule.prompt
        self.enabled = schedule.enabled
        self.taskId = schedule.taskId
        self.lastRunAt = lastRunAt
        self.nextRunAt = schedule.nextRunAt
        self.archivedAt = schedule.archivedAt
    }

    public var isArchived: Bool {
        archivedAt != nil
    }
}

/// Request payload for `POST /api/buddies/{buddyId}/schedules` and `PUT /api/buddies/{buddyId}/schedules/{scheduleId}`.
/// Matches `ScheduleBody` (`camelCase`, `deny_unknown_fields`) in `buddies_routes.rs`.
public struct BuddyScheduleInput: Codable, Sendable, Equatable, Hashable {
    public var taskId: String?
    public var name: String
    public var cron: String
    public var timezone: String
    public var prompt: String
    public var enabled: Bool
    public var key: String

    public init(
        taskId: String? = nil,
        name: String,
        cron: String,
        timezone: String = TimeZone.current.identifier,
        prompt: String,
        enabled: Bool = true,
        key: String = UUID().uuidString
    ) {
        self.taskId = taskId
        self.name = name
        self.cron = cron
        self.timezone = timezone
        self.prompt = prompt
        self.enabled = enabled
        self.key = key
    }

    private enum CodingKeys: String, CodingKey {
        case taskId
        case name
        case cron
        case timezone
        case prompt
        case enabled
        case key
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(taskId, forKey: .taskId)
        try container.encode(name, forKey: .name)
        try container.encode(cron, forKey: .cron)
        try container.encode(timezone, forKey: .timezone)
        try container.encode(prompt, forKey: .prompt)
        try container.encode(enabled, forKey: .enabled)
        try container.encode(key, forKey: .key)
    }
}

// MARK: - Memory Docs, Revisions & Conflicts

extension DocKind {
    public var wireKey: String {
        switch self {
        case .soul: "soul"
        case .working: "working"
        case .longTerm: "long_term"
        case .shared: "shared"
        case .unknown(let raw): raw
        }
    }

    public var displayTitle: String {
        switch self {
        case .soul: "Soul"
        case .working: "Working memory"
        case .longTerm: "Long-term memory"
        case .shared: "Shared doc"
        case .unknown(let raw): raw.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    public var hint: String {
        switch self {
        case .soul:
            "Who this Buddy is. New turns read the saved revision."
        case .working:
            "FIFO of active context entries. Oldest whole entries are evicted past 2,000 characters."
        case .longTerm:
            "Durable facts and decisions refined from evicted working entries (4,000 char cap)."
        case .shared:
            "Shared reference document visible across the workspace."
        case .unknown:
            "Memory document."
        }
    }

    /// Server write-time character caps from `crates/unleashd-buddies/src/docs.rs`.
    public var maxChars: Int {
        switch self {
        case .working: 2_000
        case .longTerm: 4_000
        case .soul, .shared, .unknown: 40_000
        }
    }
}

/// Memory document view model matching `GET /api/buddies/{buddyId}/docs/{kind}`.
public struct BuddyMemoryDoc: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: String
    public var kind: DocKind
    public var slug: String
    public var title: String
    public var content: String
    public var revision: Int
    public var updatedAt: String?
    public var maxChars: Int
    public var scope: DocScope?
    public var workspaceId: String?

    public init(
        id: String,
        kind: DocKind,
        slug: String? = nil,
        title: String? = nil,
        content: String,
        revision: Int,
        updatedAt: String? = nil,
        maxChars: Int? = nil,
        scope: DocScope? = .buddy,
        workspaceId: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.slug = slug ?? kind.wireKey
        self.title = title ?? kind.displayTitle
        self.content = content
        self.revision = revision
        self.updatedAt = updatedAt
        self.maxChars = maxChars ?? kind.maxChars
        self.scope = scope
        self.workspaceId = workspaceId
    }

    /// Adapts a `Doc` wire object returned by the Rust server.
    public init(doc: Doc) {
        self.id = doc.id
        self.kind = doc.kind
        self.slug = doc.name.isEmpty ? doc.kind.wireKey : doc.name
        self.title = doc.name.isEmpty ? doc.kind.displayTitle : doc.name
        self.content = doc.content
        self.revision = doc.revision
        self.updatedAt = doc.updatedAt
        self.maxChars = doc.kind.maxChars
        self.scope = doc.scope
        self.workspaceId = doc.workspaceId
    }

    public static func empty(kind: DocKind, name: String = "", scope: DocScope = .buddy) -> BuddyMemoryDoc {
        let slug = name.isEmpty ? kind.wireKey : name
        let title = name.isEmpty ? kind.displayTitle : name
        return BuddyMemoryDoc(
            id: "",
            kind: kind,
            slug: slug,
            title: title,
            content: "",
            revision: 0,
            updatedAt: nil,
            maxChars: kind.maxChars,
            scope: scope
        )
    }

    public var charCount: Int {
        content.count
    }

    public var isOverCap: Bool {
        charCount > maxChars
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case kind
        case slug
        case name
        case title
        case content
        case revision
        case updatedAt
        case maxChars
        case scope
        case workspaceId
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedKind = try container.decode(DocKind.self, forKey: .kind)
        let name = try container.decodeIfPresent(String.self, forKey: .name)
        let slug = try container.decodeIfPresent(String.self, forKey: .slug)
        let title = try container.decodeIfPresent(String.self, forKey: .title)

        self.id = try container.decodeIfPresent(String.self, forKey: .id) ?? ""
        self.kind = decodedKind
        self.slug = (slug?.isEmpty == false ? slug : nil)
            ?? (name?.isEmpty == false ? name : nil)
            ?? decodedKind.wireKey
        self.title = (title?.isEmpty == false ? title : nil)
            ?? (name?.isEmpty == false ? name : nil)
            ?? decodedKind.displayTitle
        self.content = try container.decodeIfPresent(String.self, forKey: .content) ?? ""
        self.revision = try container.decodeIfPresent(Int.self, forKey: .revision) ?? 0
        self.updatedAt = try container.decodeIfPresent(String.self, forKey: .updatedAt)
        self.maxChars = try container.decodeIfPresent(Int.self, forKey: .maxChars) ?? decodedKind.maxChars
        self.scope = try container.decodeIfPresent(DocScope.self, forKey: .scope)
        self.workspaceId = try container.decodeIfPresent(String.self, forKey: .workspaceId)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(kind, forKey: .kind)
        try container.encode(slug, forKey: .slug)
        try container.encode(title, forKey: .title)
        try container.encode(content, forKey: .content)
        try container.encode(revision, forKey: .revision)
        try container.encodeIfPresent(updatedAt, forKey: .updatedAt)
        try container.encode(maxChars, forKey: .maxChars)
        try container.encodeIfPresent(scope, forKey: .scope)
        try container.encodeIfPresent(workspaceId, forKey: .workspaceId)
    }
}

/// Revision entry returned by `GET /api/buddies/docs/{docId}/revisions`.
public struct BuddyDocRevision: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var docId: String
    public var revision: Int
    public var content: String
    public var reason: String
    public var author: String
    public var provenance: String?
    public var sha256: String?
    public var createdAt: String

    public var id: String { "\(docId):\(revision)" }

    public init(
        docId: String,
        revision: Int,
        content: String,
        reason: String,
        author: String,
        provenance: String? = nil,
        sha256: String? = nil,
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

    public init(revision: DocRevision) {
        self.docId = revision.docId
        self.revision = revision.revision
        self.content = revision.content
        self.reason = revision.reason
        self.author = revision.author
        self.provenance = revision.provenance
        self.sha256 = revision.sha256
        self.createdAt = revision.createdAt
    }
}

/// Request body for `PUT /api/buddies/{buddyId}/docs/{kind}` (`DocWriteBody` in `buddies_routes.rs`).
public struct BuddyDocWriteRequest: Codable, Sendable, Equatable, Hashable {
    public var scope: String
    public var scopeId: String?
    public var name: String
    public var content: String
    public var baseRevision: Int
    public var reason: String
    public var key: String

    public init(
        scope: String = "buddy",
        scopeId: String? = nil,
        name: String = "",
        content: String,
        baseRevision: Int,
        reason: String,
        key: String = UUID().uuidString
    ) {
        self.scope = scope
        self.scopeId = scopeId
        self.name = name
        self.content = content
        self.baseRevision = baseRevision
        self.reason = reason
        self.key = key
    }

    private enum CodingKeys: String, CodingKey {
        case scope
        case scopeId
        case name
        case content
        case baseRevision
        case reason
        case key
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(scope, forKey: .scope)
        try container.encodeIfPresent(scopeId, forKey: .scopeId)
        try container.encode(name, forKey: .name)
        try container.encode(content, forKey: .content)
        try container.encode(baseRevision, forKey: .baseRevision)
        try container.encode(reason, forKey: .reason)
        try container.encode(key, forKey: .key)
    }
}

/// Structured HTTP 409 conflict payload for optimistic doc writes.
/// Can be decoded directly from a 409 JSON body or constructed with the freshly fetched server doc.
public struct BuddyDocConflict: Codable, Sendable, Equatable, Hashable, Error, LocalizedError {
    public var code: String
    public var message: String
    public var docKind: DocKind?
    public var baseRevision: Int?
    public var baseContent: String?
    public var myContent: String?
    public var serverRevision: Int?
    public var serverContent: String?
    public var serverUpdatedAt: String?

    public init(
        code: String = "revision_conflict",
        message: String = "Another edit was saved while you were editing.",
        docKind: DocKind? = nil,
        baseRevision: Int? = nil,
        baseContent: String? = nil,
        myContent: String? = nil,
        serverRevision: Int? = nil,
        serverContent: String? = nil,
        serverUpdatedAt: String? = nil
    ) {
        self.code = code
        self.message = message
        self.docKind = docKind
        self.baseRevision = baseRevision
        self.baseContent = baseContent
        self.myContent = myContent
        self.serverRevision = serverRevision
        self.serverContent = serverContent
        self.serverUpdatedAt = serverUpdatedAt
    }

    public var errorDescription: String? {
        message
    }

    private enum CodingKeys: String, CodingKey {
        case code
        case message
        case error
        case docKind
        case baseRevision
        case baseContent
        case myContent
        case serverRevision
        case currentRevision
        case serverContent
        case currentContent
        case serverUpdatedAt
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.code = try container.decodeIfPresent(String.self, forKey: .code) ?? "revision_conflict"
        let msg = try container.decodeIfPresent(String.self, forKey: .message)
        let err = try container.decodeIfPresent(String.self, forKey: .error)
        self.message = (msg?.isEmpty == false ? msg : nil)
            ?? (err?.isEmpty == false ? err : nil)
            ?? "Revision conflict."
        self.docKind = try container.decodeIfPresent(DocKind.self, forKey: .docKind)
        self.baseRevision = try container.decodeIfPresent(Int.self, forKey: .baseRevision)
        self.baseContent = try container.decodeIfPresent(String.self, forKey: .baseContent)
        self.myContent = try container.decodeIfPresent(String.self, forKey: .myContent)
        self.serverRevision = try container.decodeIfPresent(Int.self, forKey: .serverRevision)
            ?? container.decodeIfPresent(Int.self, forKey: .currentRevision)
        self.serverContent = try container.decodeIfPresent(String.self, forKey: .serverContent)
            ?? container.decodeIfPresent(String.self, forKey: .currentContent)
        self.serverUpdatedAt = try container.decodeIfPresent(String.self, forKey: .serverUpdatedAt)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(code, forKey: .code)
        try container.encode(message, forKey: .message)
        try container.encodeIfPresent(docKind, forKey: .docKind)
        try container.encodeIfPresent(baseRevision, forKey: .baseRevision)
        try container.encodeIfPresent(baseContent, forKey: .baseContent)
        try container.encodeIfPresent(myContent, forKey: .myContent)
        try container.encodeIfPresent(serverRevision, forKey: .serverRevision)
        try container.encodeIfPresent(serverContent, forKey: .serverContent)
        try container.encodeIfPresent(serverUpdatedAt, forKey: .serverUpdatedAt)
    }
}

// MARK: - 3-Way Line Merge for Doc Conflicts (matches soul-merge.ts)

public enum BuddyDocMergeBlock: Sendable, Equatable, Hashable, Identifiable {
    case text(id: Int, lines: [String])
    case conflict(id: Int, original: [String], mine: [String], server: [String])

    public var id: Int {
        switch self {
        case .text(let id, _), .conflict(let id, _, _, _):
            return id
        }
    }
}

/// Deterministic line-based 3-way merge preserving non-overlapping edits from both sides.
public enum BuddyDocThreeWayMerge {
    public static func merge(original: String, mine: String, server: String) -> [BuddyDocMergeBlock] {
        let baseLines = splitLines(original)
        let mineLines = splitLines(mine)
        let serverLines = splitLines(server)

        // Fast paths
        if mineLines == serverLines {
            return [.text(id: 0, lines: mineLines)]
        }
        if mineLines == baseLines {
            return [.text(id: 0, lines: serverLines)]
        }
        if serverLines == baseLines {
            return [.text(id: 0, lines: mineLines)]
        }

        let mineEdits = diffEdits(from: baseLines, to: mineLines)
        let serverEdits = diffEdits(from: baseLines, to: serverLines)

        var blocks: [BuddyDocMergeBlock] = []
        var nextId = 0
        var baseCursor = 0
        var i = 0
        var j = 0

        func appendText(_ lines: [String]) {
            guard !lines.isEmpty else { return }
            if case .text(let id, let existing) = blocks.last {
                blocks[blocks.count - 1] = .text(id: id, lines: existing + lines)
            } else {
                blocks.append(.text(id: nextId, lines: lines))
                nextId += 1
            }
        }

        while i < mineEdits.count || j < serverEdits.count {
            let nextMine = i < mineEdits.count ? mineEdits[i] : nil
            let nextServer = j < serverEdits.count ? serverEdits[j] : nil

            if let m = nextMine, nextServer == nil || m.end < nextServer!.start {
                if baseCursor < m.start {
                    appendText(Array(baseLines[baseCursor..<m.start]))
                }
                appendText(m.replacement)
                baseCursor = m.end
                i += 1
            } else if let s = nextServer, nextMine == nil || s.end < nextMine!.start {
                if baseCursor < s.start {
                    appendText(Array(baseLines[baseCursor..<s.start]))
                }
                appendText(s.replacement)
                baseCursor = s.end
                j += 1
            } else if let m = nextMine, let s = nextServer {
                // Overlapping or touching edits: grow the union span until neither side extends further.
                var spanStart = min(m.start, s.start)
                var spanEnd = max(m.end, s.end)
                var mineSlice: [Edit] = [m]
                var serverSlice: [Edit] = [s]
                i += 1
                j += 1

                var expanded = true
                while expanded {
                    expanded = false
                    while i < mineEdits.count, mineEdits[i].start <= spanEnd {
                        let e = mineEdits[i]
                        mineSlice.append(e)
                        spanEnd = max(spanEnd, e.end)
                        i += 1
                        expanded = true
                    }
                    while j < serverEdits.count, serverEdits[j].start <= spanEnd {
                        let e = serverEdits[j]
                        serverSlice.append(e)
                        spanEnd = max(spanEnd, e.end)
                        j += 1
                        expanded = true
                    }
                }

                spanStart = max(baseCursor, spanStart)
                if baseCursor < spanStart {
                    appendText(Array(baseLines[baseCursor..<spanStart]))
                }

                let origSpan = Array(baseLines[spanStart..<spanEnd])
                let mineResult = applyEdits(mineSlice, to: baseLines, start: spanStart, end: spanEnd)
                let serverResult = applyEdits(serverSlice, to: baseLines, start: spanStart, end: spanEnd)

                if mineResult == serverResult {
                    appendText(mineResult)
                } else {
                    blocks.append(.conflict(id: nextId, original: origSpan, mine: mineResult, server: serverResult))
                    nextId += 1
                }
                baseCursor = spanEnd
            }
        }

        if baseCursor < baseLines.count {
            appendText(Array(baseLines[baseCursor...]))
        }

        return blocks
    }

    /// Combines resolved blocks into final document text. Returns `nil` if any conflict block is unresolved.
    public static func resolve(
        blocks: [BuddyDocMergeBlock],
        resolutions: [Int: [String]]
    ) -> String? {
        var output: [String] = []
        for block in blocks {
            switch block {
            case .text(_, let lines):
                output.append(contentsOf: lines)
            case .conflict(let id, _, _, _):
                guard let chosen = resolutions[id] else { return nil }
                output.append(contentsOf: chosen)
            }
        }
        return output.joined(separator: "\n")
    }

    public static func splitLines(_ text: String) -> [String] {
        text.components(separatedBy: "\n")
    }

    private struct Edit {
        let start: Int
        let end: Int
        let replacement: [String]
    }

    /// Computes minimal replacement hunks using trimmed prefix/suffix + bounded LCS.
    private static func diffEdits(from a: [String], to b: [String]) -> [Edit] {
        if a == b { return [] }
        let m = a.count
        let n = b.count

        var prefix = 0
        while prefix < m && prefix < n && a[prefix] == b[prefix] {
            prefix += 1
        }
        var suffix = 0
        while suffix < (m - prefix) && suffix < (n - prefix) && a[m - 1 - suffix] == b[n - 1 - suffix] {
            suffix += 1
        }

        let aMid = Array(a[prefix..<(m - suffix)])
        let bMid = Array(b[prefix..<(n - suffix)])

        // Guard against huge docs creating a giant DP table; fall back to a single hunk.
        if aMid.count * bMid.count > 160_000 {
            return [Edit(start: prefix, end: m - suffix, replacement: bMid)]
        }

        let am = aMid.count
        let bn = bMid.count
        var dp = Array(repeating: Array(repeating: 0, count: bn + 1), count: am + 1)
        if am > 0 && bn > 0 {
            for r in stride(from: am - 1, through: 0, by: -1) {
                for c in stride(from: bn - 1, through: 0, by: -1) {
                    if aMid[r] == bMid[c] {
                        dp[r][c] = dp[r + 1][c + 1] + 1
                    } else {
                        dp[r][c] = max(dp[r + 1][c], dp[r][c + 1])
                    }
                }
            }
        }

        var edits: [Edit] = []
        var r = 0
        var c = 0
        var hunkStart: Int?
        var hunkEnd = 0
        var hunkRep: [String] = []

        func flush() {
            if let start = hunkStart {
                edits.append(Edit(start: prefix + start, end: prefix + hunkEnd, replacement: hunkRep))
                hunkStart = nil
                hunkRep = []
            }
        }

        while r < am || c < bn {
            if r < am && c < bn && aMid[r] == bMid[c] {
                flush()
                r += 1
                c += 1
            } else if r < am && (c == bn || dp[r + 1][c] >= dp[r][c + 1]) {
                if hunkStart == nil { hunkStart = r }
                hunkEnd = r + 1
                r += 1
            } else {
                if hunkStart == nil { hunkStart = r; hunkEnd = r }
                hunkRep.append(bMid[c])
                c += 1
            }
        }
        flush()
        return edits
    }

    private static func applyEdits(_ edits: [Edit], to base: [String], start: Int, end: Int) -> [String] {
        var result: [String] = []
        var cursor = start
        for edit in edits.sorted(by: { $0.start < $1.start }) {
            if cursor < edit.start {
                result.append(contentsOf: base[cursor..<edit.start])
            }
            result.append(contentsOf: edit.replacement)
            cursor = max(cursor, edit.end)
        }
        if cursor < end {
            result.append(contentsOf: base[cursor..<end])
        }
        return result
    }
}

// MARK: - Memory Reviews & Refine

public struct BuddyMemoryReview: Codable, Sendable, Equatable, Hashable, Identifiable {
    public struct Sizes: Codable, Sendable, Equatable, Hashable {
        public var before: Int
        public var after: Int

        public init(before: Int, after: Int) {
            self.before = before
            self.after = after
        }
    }

    public struct Writes: Codable, Sendable, Equatable, Hashable {
        public var working: Int
        public var longTerm: Int

        public init(working: Int = 0, longTerm: Int = 0) {
            self.working = working
            self.longTerm = longTerm
        }
    }

    public struct Characters: Codable, Sendable, Equatable, Hashable {
        public var working: Sizes
        public var longTerm: Sizes

        public init(working: Sizes, longTerm: Sizes) {
            self.working = working
            self.longTerm = longTerm
        }
    }

    public var id: String
    public var mode: String
    public var status: String
    public var model: String
    public var trigger: String?
    public var at: String?
    public var finishedAt: String?
    public var writes: Writes?
    public var characters: Characters?
    public var evicted: [String]
    public var promoted: [String]
    public var discarded: [String]
    public var report: String?
    public var error: String?

    private enum CodingKeys: String, CodingKey {
        case id, mode, status, model, trigger, at, finishedAt, writes, characters, evicted, promoted, discarded, report, error
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        self.mode = try container.decodeIfPresent(String.self, forKey: .mode) ?? "review"
        self.status = try container.decodeIfPresent(String.self, forKey: .status) ?? "complete"
        self.model = try container.decodeIfPresent(String.self, forKey: .model) ?? "unknown"
        self.trigger = try container.decodeIfPresent(String.self, forKey: .trigger)
        self.at = try container.decodeIfPresent(String.self, forKey: .at)
        self.finishedAt = try container.decodeIfPresent(String.self, forKey: .finishedAt)
        self.writes = try container.decodeIfPresent(Writes.self, forKey: .writes)
        self.characters = try container.decodeIfPresent(Characters.self, forKey: .characters)
        self.evicted = try container.decodeIfPresent([String].self, forKey: .evicted) ?? []
        self.promoted = try container.decodeIfPresent([String].self, forKey: .promoted) ?? []
        self.discarded = try container.decodeIfPresent([String].self, forKey: .discarded) ?? []
        self.report = try container.decodeIfPresent(String.self, forKey: .report)
        self.error = try container.decodeIfPresent(String.self, forKey: .error)
    }

    public var summaryLine: String {
        let what = mode == "refine" ? "Refine" : "Review"
        switch status {
        case "complete":
            if mode == "refine", let chars = characters {
                let trig = trigger.map { " (\($0))" } ?? ""
                return "\(what) by \(model): long-term \(chars.longTerm.before)→\(chars.longTerm.after) chars from \(evicted.count) evicted\(trig)."
            }
            let w = writes?.working ?? 0
            let l = writes?.longTerm ?? 0
            let ev = evicted.isEmpty ? "" : ", \(evicted.count) evicted"
            return "\(what) by \(model): \(w) working, \(l) long-term revisions\(ev)."
        case "failed":
            return "\(what) failed: \(error ?? "no reviewer read the memory")"
        case "skipped":
            return "\(what) skipped: \(error ?? "nothing to review")"
        default:
            return "\(what) \(status): \(error ?? model)"
        }
    }
}

public struct BuddyMemoryReviewList: Codable, Sendable, Equatable, Hashable {
    public var reviews: [BuddyMemoryReview]
    public var refineRefused: String?

    public init(reviews: [BuddyMemoryReview] = [], refineRefused: String? = nil) {
        self.reviews = reviews
        self.refineRefused = refineRefused
    }
}

public struct BuddyMemoryRefineStart: Codable, Sendable, Equatable, Hashable {
    public var status: String
    public var buddyId: String
    public var reviewId: String?

    public init(status: String, buddyId: String, reviewId: String? = nil) {
        self.status = status
        self.buddyId = buddyId
        self.reviewId = reviewId
    }
}

public struct BuddyMemoryRefineResponse: Codable, Sendable, Equatable, Hashable {
    public var refines: [BuddyMemoryRefineStart]

    public init(refines: [BuddyMemoryRefineStart]) {
        self.refines = refines
    }
}

// MARK: - Buddy Settings PATCH Request

/// Tri-state patch field matching `buddies_routes.rs` `nullable` deserializer:
/// omitted (`unchanged`), explicit JSON `null` (`clear`), or a concrete string (`set`).
public enum NullablePatchValue: Codable, Sendable, Equatable, Hashable {
    case clear
    case set(String)

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .clear
        } else {
            self = .set(try container.decode(String.self))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .clear:
            try container.encodeNil()
        case .set(let value):
            try container.encode(value)
        }
    }
}

/// Request payload for `PATCH /api/buddies/{buddyId}` (`BuddyPatchBody`, `deny_unknown_fields`, `camelCase`).
/// Only non-nil fields are emitted; `.clear` emits explicit JSON `null` to reset a field to server default.
public struct BuddyPatchRequest: Codable, Sendable, Equatable, Hashable {
    public var name: String?
    public var role: String?
    public var managerId: NullablePatchValue?
    public var provider: NullablePatchValue?
    public var model: NullablePatchValue?
    public var modelExact: Bool?
    public var reasoningEffort: NullablePatchValue?
    public var maxActiveRuns: Int?
    public var status: BuddyStatus?
    public var key: String

    public init(
        name: String? = nil,
        role: String? = nil,
        managerId: NullablePatchValue? = nil,
        provider: NullablePatchValue? = nil,
        model: NullablePatchValue? = nil,
        modelExact: Bool? = nil,
        reasoningEffort: NullablePatchValue? = nil,
        maxActiveRuns: Int? = nil,
        status: BuddyStatus? = nil,
        key: String = UUID().uuidString
    ) {
        self.name = name
        self.role = role
        self.managerId = managerId
        self.provider = provider
        self.model = model
        self.modelExact = modelExact
        self.reasoningEffort = reasoningEffort
        self.maxActiveRuns = maxActiveRuns
        self.status = status
        self.key = key
    }

    public var hasChanges: Bool {
        name != nil
            || role != nil
            || managerId != nil
            || provider != nil
            || model != nil
            || modelExact != nil
            || reasoningEffort != nil
            || maxActiveRuns != nil
            || status != nil
    }

    private enum CodingKeys: String, CodingKey {
        case name
        case role
        case managerId
        case provider
        case model
        case modelExact
        case reasoningEffort
        case maxActiveRuns
        case status
        case key
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(name, forKey: .name)
        try container.encodeIfPresent(role, forKey: .role)
        if let managerId {
            try container.encode(managerId, forKey: .managerId)
        }
        if let provider {
            try container.encode(provider, forKey: .provider)
        }
        if let model {
            try container.encode(model, forKey: .model)
        }
        try container.encodeIfPresent(modelExact, forKey: .modelExact)
        if let reasoningEffort {
            try container.encode(reasoningEffort, forKey: .reasoningEffort)
        }
        try container.encodeIfPresent(maxActiveRuns, forKey: .maxActiveRuns)
        try container.encodeIfPresent(status, forKey: .status)
        try container.encode(key, forKey: .key)
    }

    /// Computes a minimal patch from `original` Buddy to edited form values.
    public static func diff(
        from original: Buddy,
        name: String,
        role: String,
        managerId: String,
        provider: String,
        model: String,
        modelExact: Bool,
        reasoningEffort: String,
        maxActiveRuns: Int,
        key: String = UUID().uuidString
    ) -> BuddyPatchRequest {
        func nullableChange(old: String?, new: String) -> NullablePatchValue? {
            let oldNormalized = old ?? ""
            guard oldNormalized != new else { return nil }
            return new.isEmpty ? .clear : .set(new)
        }

        return BuddyPatchRequest(
            name: name != original.name ? name : nil,
            role: role != original.role ? role : nil,
            managerId: nullableChange(old: original.managerId, new: managerId),
            provider: nullableChange(old: original.provider, new: provider),
            model: nullableChange(old: original.model, new: model),
            modelExact: modelExact != (original.modelExact == true) ? modelExact : nil,
            reasoningEffort: nullableChange(old: original.reasoningEffort, new: reasoningEffort),
            maxActiveRuns: maxActiveRuns != original.maxActiveRuns ? maxActiveRuns : nil,
            key: key
        )
    }
}

// MARK: - Workers

/// Worker launch record returned by `GET /api/buddies/runs/{runId}/workers`.
public struct BuddyWorkerLaunch: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var name: String
    public var purpose: String
    public var requestId: String
    public var channelId: String
    public var rootId: String
    public var workspaceId: String
    public var status: RunStatus
    public var conversationId: String?
    public var errorCode: String?
    public var error: String?
    public var config: RunConfig?

    public var id: String { requestId }

    public init(
        name: String,
        purpose: String,
        requestId: String,
        channelId: String,
        rootId: String,
        workspaceId: String,
        status: RunStatus,
        conversationId: String? = nil,
        errorCode: String? = nil,
        error: String? = nil,
        config: RunConfig? = nil
    ) {
        self.name = name
        self.purpose = purpose
        self.requestId = requestId
        self.channelId = channelId
        self.rootId = rootId
        self.workspaceId = workspaceId
        self.status = status
        self.conversationId = conversationId
        self.errorCode = errorCode
        self.error = error
        self.config = config
    }
}

/// Unified background worker summary displayed in `BuddyWorkersView`.
public struct BuddyWorkerSummary: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var runId: String
    public var parentRunId: String?
    public var status: RunStatus
    public var title: String
    public var purpose: String?
    public var conversationId: String?
    public var startedAt: String?
    public var provider: String?
    public var error: String?
    public var isSessionWorker: Bool

    public var id: String { runId }

    public init(
        runId: String,
        parentRunId: String? = nil,
        status: RunStatus,
        title: String,
        purpose: String? = nil,
        conversationId: String? = nil,
        startedAt: String? = nil,
        provider: String? = nil,
        error: String? = nil,
        isSessionWorker: Bool = false
    ) {
        self.runId = runId
        self.parentRunId = parentRunId
        self.status = status
        self.title = title
        self.purpose = purpose
        self.conversationId = conversationId
        self.startedAt = startedAt
        self.provider = provider
        self.error = error
        self.isSessionWorker = isSessionWorker
    }

    public init(launch: BuddyWorkerLaunch, parentRunId: String) {
        self.runId = launch.requestId
        self.parentRunId = parentRunId
        self.status = launch.status
        self.title = launch.name
        self.purpose = launch.purpose
        self.conversationId = launch.conversationId
        self.startedAt = nil
        self.provider = launch.config?.provider
        self.error = launch.error
        self.isSessionWorker = true
    }

    public init(run: BuddyRunRecord) {
        self.runId = run.id
        self.parentRunId = nil
        self.status = run.status
        self.title = run.displayTitle
        self.purpose = run.purpose
        self.conversationId = run.conversationId
        self.startedAt = run.startedAt ?? run.createdAt
        self.provider = run.model
        self.error = run.error
        self.isSessionWorker = false
    }
}

/// Response from `POST /api/buddies/builder`.
public struct BuddyBuilderResponse: Codable, Sendable, Equatable, Hashable {
    public var conversationId: String

    public init(conversationId: String) {
        self.conversationId = conversationId
    }
}
