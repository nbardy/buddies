import BuddiesWire
import Foundation

/// Typed answer payload for `POST /api/expeditions/{id}/answer`.
/// Matches the Rust server's contract: `confirm` questions require a JSON boolean,
/// while text/manager questions require a JSON string.
public enum ExpeditionAnswerValue: Codable, Sendable, Equatable, Hashable {
    case text(String)
    case confirm(Bool)

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let flag = try? container.decode(Bool.self) {
            self = .confirm(flag)
        } else {
            self = .text(try container.decode(String.self))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .text(let value):
            try container.encode(value)
        case .confirm(let flag):
            try container.encode(flag)
        }
    }
}

/// Response from host-driving expedition actions (`/answer`, `/resume`).
/// The Rust server returns `{ "id", "running", "pid", "log" }` when the host stays live,
/// `{ "issues": [...] }` on refusal/error, or arbitrary CLI JSON on fast completion.
public struct ExpeditionActionResponse: Codable, Sendable, Equatable {
    public let id: String?
    public let running: Bool?
    public let pid: Int?
    public let log: String?
    public let issues: [String]?
    public let output: String?

    public init(
        id: String? = nil,
        running: Bool? = nil,
        pid: Int? = nil,
        log: String? = nil,
        issues: [String]? = nil,
        output: String? = nil
    ) {
        self.id = id
        self.running = running
        self.pid = pid
        self.log = log
        self.issues = issues
        self.output = output
    }
}

extension BuddiesHTTPClient {
    /// Lists expeditions across all workspaces (`GET /api/expeditions`), optionally
    /// filtered to a single `workspaceId`. Note that the Rust server returns all runs
    /// and ignores query-param filtering, so filtering is applied cleanly client-side.
    public func listExpeditions(workspaceId: String? = nil) async throws -> [ExpeditionRow] {
        let rows: [ExpeditionRow] = try await get("/api/expeditions", useETag: true)
        guard let workspaceId, !workspaceId.isEmpty else {
            return rows
        }
        return rows.filter { $0.workspaceId == workspaceId }
    }

    /// Loads one expedition run or unapproved proposal (`GET /api/expeditions/{id}`).
    public func getExpedition(id: String) async throws -> ExpeditionView {
        try await get("/api/expeditions/\(encodePathSegment(id))", useETag: true)
    }

    /// Starts a proposed expedition (`POST /api/expeditions/{id}/approve`).
    /// The server requires `{ "hash": "<proposal.hash>" }` matching the plan shown to the owner.
    public func approveExpedition(id: String, hash: String) async throws -> ExpeditionRow {
        let body = ApproveExpeditionBody(hash: hash)
        return try await send(
            method: "POST",
            path: "/api/expeditions/\(encodePathSegment(id))/approve",
            body: body
        )
    }

    /// Declines a proposed expedition (`POST /api/expeditions/{id}/decline`).
    /// Idempotent on the server; returns the updated proposal row with status `declined`.
    public func declineExpedition(id: String, reason: String? = nil) async throws -> ExpeditionRow {
        let trimmed = reason?.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = DeclineExpeditionBody(reason: (trimmed?.isEmpty == false) ? trimmed : nil)
        return try await send(
            method: "POST",
            path: "/api/expeditions/\(encodePathSegment(id))/decline",
            body: body
        )
    }

    /// Answers a single pending owner question (`POST /api/expeditions/{id}/answer`).
    public func answerExpedition(
        id: String,
        key: String,
        value: ExpeditionAnswerValue
    ) async throws -> ExpeditionActionResponse {
        let body = AnswerExpeditionBody(key: key, value: value)
        return try await send(
            method: "POST",
            path: "/api/expeditions/\(encodePathSegment(id))/answer",
            body: body
        )
    }

    /// Submits answers for one or more pending questions sequentially (sorted by key)
    /// to match the Rust server's single-question `POST /api/expeditions/{id}/answer` route.
    @discardableResult
    public func answerExpedition(
        id: String,
        answers: [String: ExpeditionAnswerValue]
    ) async throws -> [ExpeditionActionResponse] {
        var responses: [ExpeditionActionResponse] = []
        responses.reserveCapacity(answers.count)
        for key in answers.keys.sorted() {
            guard let value = answers[key] else { continue }
            let response = try await answerExpedition(id: id, key: key, value: value)
            responses.append(response)
        }
        return responses
    }

    /// Non-terminal pause (`POST /api/expeditions/{id}/pause`).
    public func pauseExpedition(id: String, why: String? = nil) async throws -> ExpeditionActionResponse {
        let trimmed = why?.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = PauseResumeExpeditionBody(why: (trimmed?.isEmpty == false) ? trimmed : nil)
        return try await send(
            method: "POST",
            path: "/api/expeditions/\(encodePathSegment(id))/pause",
            body: body
        )
    }

    /// Resumes a paused or held expedition (`POST /api/expeditions/{id}/resume`).
    public func resumeExpedition(id: String, why: String? = nil) async throws -> ExpeditionActionResponse {
        let trimmed = why?.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = PauseResumeExpeditionBody(why: (trimmed?.isEmpty == false) ? trimmed : nil)
        return try await send(
            method: "POST",
            path: "/api/expeditions/\(encodePathSegment(id))/resume",
            body: body
        )
    }

    /// Opens or returns the owner's persistent chat thread for an expedition
    /// (`POST /api/expeditions/{id}/chat`). Managed runs chat with their manager and ignore
    /// `buddyId` (send `{}`); CLI-started runs without a manager require `buddyId`.
    public func openExpeditionChat(id: String, buddyId: String? = nil) async throws -> ExpeditionChatRef {
        let trimmed = buddyId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = OpenExpeditionChatBody(buddyId: (trimmed?.isEmpty == false) ? trimmed : nil)
        return try await send(
            method: "POST",
            path: "/api/expeditions/\(encodePathSegment(id))/chat",
            body: body
        )
    }
}

private struct ApproveExpeditionBody: Encodable {
    let hash: String
}

private struct DeclineExpeditionBody: Encodable {
    let reason: String?
}

private struct AnswerExpeditionBody: Encodable {
    let key: String
    let value: ExpeditionAnswerValue
}

private struct PauseResumeExpeditionBody: Encodable {
    let why: String?
}

private struct OpenExpeditionChatBody: Encodable {
    let buddyId: String?
}
