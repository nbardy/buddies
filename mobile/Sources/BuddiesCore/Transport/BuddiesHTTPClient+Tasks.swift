import BuddiesWire
import Foundation

// MARK: - Task Write Payloads (matches crates/unleashd-server/src/buddies_routes.rs)

/// Tri-state `parentId` update for `PATCH /api/buddies/tasks/{taskId}`:
/// omitted when unchanged, `null` to promote to a top-level task, or a parent task id.
public enum TaskParentChange: Encodable, Sendable, Equatable {
    case top
    case task(id: String)

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .top:
            try container.encodeNil()
        case .task(let id):
            try container.encode(id)
        }
    }
}

/// Patch fields for `PATCH /api/buddies/tasks/{taskId}` (`deny_unknown_fields`, `camelCase`).
/// Only non-nil fields are serialized so unchanged fields are never overwritten.
public struct TaskChangesPayload: Encodable, Sendable, Equatable {
    public var title: String?
    public var doneCriteria: String?
    public var status: TaskStatus?
    public var nextAction: String?
    public var blockedReason: String?
    public var evidence: [String]?
    public var paused: Bool?
    public var position: Int?
    public var pin: Int?
    public var ownerId: String?
    public var parentId: TaskParentChange?

    public init(
        title: String? = nil,
        doneCriteria: String? = nil,
        status: TaskStatus? = nil,
        nextAction: String? = nil,
        blockedReason: String? = nil,
        evidence: [String]? = nil,
        paused: Bool? = nil,
        position: Int? = nil,
        pin: Int? = nil,
        ownerId: String? = nil,
        parentId: TaskParentChange? = nil
    ) {
        self.title = title
        self.doneCriteria = doneCriteria
        self.status = status
        self.nextAction = nextAction
        self.blockedReason = blockedReason
        self.evidence = evidence
        self.paused = paused
        self.position = position
        self.pin = pin
        self.ownerId = ownerId
        self.parentId = parentId
    }

    public var isEmpty: Bool {
        title == nil
            && doneCriteria == nil
            && status == nil
            && nextAction == nil
            && blockedReason == nil
            && evidence == nil
            && paused == nil
            && position == nil
            && pin == nil
            && ownerId == nil
            && parentId == nil
    }

    private enum CodingKeys: String, CodingKey {
        case title
        case doneCriteria
        case status
        case nextAction
        case blockedReason
        case evidence
        case paused
        case position
        case pin
        case ownerId
        case parentId
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(title, forKey: .title)
        try container.encodeIfPresent(doneCriteria, forKey: .doneCriteria)
        try container.encodeIfPresent(status, forKey: .status)
        try container.encodeIfPresent(nextAction, forKey: .nextAction)
        try container.encodeIfPresent(blockedReason, forKey: .blockedReason)
        try container.encodeIfPresent(evidence, forKey: .evidence)
        try container.encodeIfPresent(paused, forKey: .paused)
        try container.encodeIfPresent(position, forKey: .position)
        try container.encodeIfPresent(pin, forKey: .pin)
        try container.encodeIfPresent(ownerId, forKey: .ownerId)
        if let parentId {
            try container.encode(parentId, forKey: .parentId)
        }
    }
}

/// Request body for `POST /api/buddies/tasks`.
public struct TaskCreatePayload: Encodable, Sendable, Equatable {
    public let ownerId: String
    public let parentId: String?
    public let title: String
    public let doneCriteria: String
    public let key: String

    public init(
        ownerId: String,
        parentId: String? = nil,
        title: String,
        doneCriteria: String,
        key: String
    ) {
        self.ownerId = ownerId
        self.parentId = parentId
        self.title = title
        self.doneCriteria = doneCriteria
        self.key = key
    }
}

/// Request body for `PATCH /api/buddies/tasks/{taskId}`.
public struct TaskUpdatePayload: Encodable, Sendable, Equatable {
    public let baseRevision: Int
    public let changes: TaskChangesPayload
    public let key: String

    public init(baseRevision: Int, changes: TaskChangesPayload, key: String) {
        self.baseRevision = baseRevision
        self.changes = changes
        self.key = key
    }
}

// MARK: - Task & Run HTTP Endpoints
// Note: `session`, `decoder`, `encoder`, `get`, `send`, `sendEmpty`, `buildURL`, `makeRequest`,
// `execute`, `decode`, `mapError`, and `encodePathSegment` are `private` in
// `BuddiesHTTPClient.swift`. This extension uses only public properties (`baseURL`, `authToken`,
// `sessionCookie`) and `BuddiesDateCoding` so it compiles without modifying `BuddiesHTTPClient.swift`.
// Once those helpers are made `internal`, replace `taskRequest(...)` with `get`/`send`/`sendEmpty`.

extension BuddiesHTTPClient {
    /// `GET /api/buddies/tasks/{taskId}` — task record, task channel, direct children,
    /// latest task-channel comments (newest first, up to 100), and recent runs (up to 20).
    public func fetchTaskDetail(id: String) async throws -> TaskDetailResponse {
        try await fetchTaskDetail(id: id, session: .shared)
    }

    func fetchTaskDetail(id: String, session: URLSession) async throws -> TaskDetailResponse {
        try await taskRequest(
            method: "GET",
            path: "/api/buddies/tasks/\(taskEncodePathSegment(id))",
            queryItems: [],
            body: Optional<Data>.none,
            session: session
        )
    }

    /// `GET /api/buddies/tasks/{taskId}/posts` — every readable post tagged with `taskId`
    /// across all channels, newest first.
    public func fetchTaskPosts(
        taskId: String,
        before: String? = nil,
        limit: Int = 50
    ) async throws -> PostPage {
        try await fetchTaskPosts(taskId: taskId, before: before, limit: limit, session: .shared)
    }

    func fetchTaskPosts(
        taskId: String,
        before: String? = nil,
        limit: Int = 50,
        session: URLSession
    ) async throws -> PostPage {
        var query = [URLQueryItem(name: "limit", value: String(limit))]
        if let before, !before.isEmpty {
            query.append(URLQueryItem(name: "before", value: before))
        }
        return try await taskRequest(
            method: "GET",
            path: "/api/buddies/tasks/\(taskEncodePathSegment(taskId))/posts",
            queryItems: query,
            body: Optional<Data>.none,
            session: session
        )
    }

    /// `POST /api/buddies/tasks` — creates a task or subtask (returns HTTP 201 + created task).
    public func createTask(
        ownerId: String,
        parentId: String? = nil,
        title: String,
        doneCriteria: String,
        key: String = UUID().uuidString
    ) async throws -> BuddyTask {
        try await createTask(
            ownerId: ownerId,
            parentId: parentId,
            title: title,
            doneCriteria: doneCriteria,
            key: key,
            session: .shared
        )
    }

    func createTask(
        ownerId: String,
        parentId: String? = nil,
        title: String,
        doneCriteria: String,
        key: String = UUID().uuidString,
        session: URLSession
    ) async throws -> BuddyTask {
        let payload = TaskCreatePayload(
            ownerId: ownerId,
            parentId: parentId,
            title: title,
            doneCriteria: doneCriteria,
            key: key
        )
        let body = try encodeTaskBody(payload)
        return try await taskRequest(
            method: "POST",
            path: "/api/buddies/tasks",
            queryItems: [],
            body: body,
            session: session
        )
    }

    /// `PATCH /api/buddies/tasks/{taskId}` — applies changed fields guarded by `baseRevision`.
    public func updateTask(
        id: String,
        baseRevision: Int,
        changes: TaskChangesPayload,
        key: String = UUID().uuidString
    ) async throws -> BuddyTask {
        try await updateTask(
            id: id,
            baseRevision: baseRevision,
            changes: changes,
            key: key,
            session: .shared
        )
    }

    func updateTask(
        id: String,
        baseRevision: Int,
        changes: TaskChangesPayload,
        key: String = UUID().uuidString,
        session: URLSession
    ) async throws -> BuddyTask {
        let payload = TaskUpdatePayload(baseRevision: baseRevision, changes: changes, key: key)
        let body = try encodeTaskBody(payload)
        return try await taskRequest(
            method: "PATCH",
            path: "/api/buddies/tasks/\(taskEncodePathSegment(id))",
            queryItems: [],
            body: body,
            session: session
        )
    }

    /// `POST /api/buddies/runs/{runId}/cancel` — requests cancellation of a queued or running run.
    public func cancelRun(id: String) async throws -> Run {
        try await cancelRun(id: id, session: .shared)
    }

    func cancelRun(id: String, session: URLSession) async throws -> Run {
        try await taskRequest(
            method: "POST",
            path: "/api/buddies/runs/\(taskEncodePathSegment(id))/cancel",
            queryItems: [],
            body: Optional<Data>.none,
            session: session
        )
    }

    // MARK: - Private Transport Helpers (Mirrors BuddiesHTTPClient Pipeline)

    private func encodeTaskBody<Body: Encodable>(_ body: Body) throws -> Data {
        do {
            return try BuddiesDateCoding.makeEncoder().encode(body)
        } catch {
            throw BuddiesHTTPError.badRequest("Failed to encode request body: \(error.localizedDescription)")
        }
    }

    private func taskRequest<Response: Decodable>(
        method: String,
        path: String,
        queryItems: [URLQueryItem],
        body: Data?,
        session: URLSession
    ) async throws -> Response {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw BuddiesHTTPError.invalidURL(path)
        }
        let normalizedPath = path.hasPrefix("/") ? path : "/\(path)"
        components.percentEncodedPath = normalizedPath
        if !queryItems.isEmpty {
            components.queryItems = queryItems
        }
        guard let url = components.url else {
            throw BuddiesHTTPError.invalidURL(normalizedPath)
        }

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if let authToken {
            request.setValue("Bearer \(authToken)", forHTTPHeaderField: "Authorization")
        }
        if let sessionCookie {
            let formatted = sessionCookie.contains("=")
                ? sessionCookie
                : "\(PairingClient.sessionCookieName)=\(sessionCookie)"
            request.setValue(formatted, forHTTPHeaderField: "Cookie")
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError {
            throw BuddiesHTTPError.networkError(error.localizedDescription)
        } catch {
            throw BuddiesHTTPError.networkError(error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            throw BuddiesHTTPError.invalidResponse
        }

        guard (200...299).contains(http.statusCode) else {
            throw taskMapError(status: http.statusCode, data: data)
        }

        do {
            return try BuddiesDateCoding.makeDecoder().decode(Response.self, from: data)
        } catch {
            throw BuddiesHTTPError.decodingError(error.localizedDescription)
        }
    }

    private func taskMapError(status: Int, data: Data) -> BuddiesHTTPError {
        let (code, message) = taskParseServerError(data)
        switch status {
        case 400:
            return .badRequest(message)
        case 401:
            return .unauthorized
        case 403:
            return .forbidden(message)
        case 404:
            return .notFound(message)
        case 409:
            return .conflict(code: code, message: message)
        default:
            return .serverError(status: status, message: message)
        }
    }

    private func taskParseServerError(_ data: Data) -> (code: String?, message: String) {
        guard !data.isEmpty else { return (nil, "") }
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let code = object["code"] as? String
            if let message = object["message"] as? String, !message.isEmpty {
                return (code, message)
            }
            if let error = object["error"] as? String, !error.isEmpty {
                return (code, error)
            }
            return (code, "")
        }
        let fallback = String(data: data.prefix(240), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (nil, fallback)
    }

    private func taskEncodePathSegment(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: Self.taskPathSegmentAllowed) ?? value
    }

    private static let taskPathSegmentAllowed: CharacterSet = {
        var set = CharacterSet.urlPathAllowed
        set.remove(charactersIn: "/?#%;")
        return set
    }()
}
