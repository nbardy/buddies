import BuddiesWire
import Foundation
import os

/// Typed HTTP errors produced by `BuddiesHTTPClient`.
public enum BuddiesHTTPError: Error, LocalizedError, Sendable, Equatable {
    case invalidURL(String)
    case unauthorized
    case forbidden(String)
    case notFound(String)
    case conflict(code: String?, message: String)
    case badRequest(String)
    case serverError(status: Int, message: String)
    case networkError(String)
    case decodingError(String)
    case invalidResponse

    public var errorDescription: String? {
        switch self {
        case .invalidURL(let raw):
            return "Invalid URL: \(raw)"
        case .unauthorized:
            return "Authentication required or access key rejected."
        case .forbidden(let message):
            return message.isEmpty ? "Access denied." : message
        case .notFound(let message):
            return message.isEmpty ? "Resource not found." : message
        case .conflict(_, let message):
            return message.isEmpty ? "Request conflicted with current server state." : message
        case .badRequest(let message):
            return message.isEmpty ? "Invalid request." : message
        case .serverError(let status, let message):
            return message.isEmpty ? "Server error (HTTP \(status))." : "Server error (HTTP \(status)): \(message)"
        case .networkError(let message):
            return "Network error: \(message)"
        case .decodingError(let message):
            return "Failed to decode server response: \(message)"
        case .invalidResponse:
            return "Server returned an invalid HTTP response."
        }
    }
}

/// Response from `POST /api/buddies/{buddyId}/direct`.
public struct DirectOpenResponse: Codable, Sendable, Equatable {
    public let conversationId: String
    public let channelId: String

    public init(conversationId: String, channelId: String) {
        self.conversationId = conversationId
        self.channelId = channelId
    }
}

/// Response from `POST /api/buddies/{buddyId}/direct/new-chat`.
public struct NewDirectChatResponse: Codable, Sendable, Equatable {
    public let conversationId: String

    public init(conversationId: String) {
        self.conversationId = conversationId
    }
}

/// Response from `POST /api/buddies/{buddyId}/wake`.
public struct WakeResponse: Codable, Sendable, Equatable {
    public let conversationId: String

    public init(conversationId: String) {
        self.conversationId = conversationId
    }
}

/// Response from `POST /api/buddies/read`.
public struct OKResponse: Codable, Sendable, Equatable {
    public let ok: Bool

    public init(ok: Bool) {
        self.ok = ok
    }
}

/// Actor-isolated REST client for the native Rust `unleashd-server` API.
public actor BuddiesHTTPClient {
    public let baseURL: URL
    public private(set) var authToken: String?
    public private(set) var sessionCookie: String?

    private let session: URLSession
    private let decoder: JSONDecoder
    private let encoder: JSONEncoder
    private var etagCache: [URL: (etag: String, data: Data)] = [:]

    /// Mirror of `authToken` so `nonisolated` URL builders stay Swift 6 data-race-free.
    private let tokenSnapshot: OSAllocatedUnfairLock<String?>

    public init(
        baseURL: URL,
        authToken: String? = nil,
        sessionCookie: String? = nil,
        session: URLSession = .shared
    ) {
        self.baseURL = Self.normalizedOrigin(baseURL)
        self.authToken = Self.normalizedNonEmpty(authToken)
        self.sessionCookie = Self.normalizedNonEmpty(sessionCookie)
        self.session = session
        self.decoder = BuddiesDateCoding.makeDecoder()
        self.encoder = BuddiesDateCoding.makeEncoder()
        self.tokenSnapshot = OSAllocatedUnfairLock(initialState: Self.normalizedNonEmpty(authToken))
    }

    public init(profile: ServerProfile, session: URLSession = .shared) {
        self.init(
            baseURL: profile.baseURL,
            authToken: profile.token,
            sessionCookie: profile.cookieHeader,
            session: session
        )
    }

    public func updateCredentials(authToken: String?, sessionCookie: String?) {
        let token = Self.normalizedNonEmpty(authToken)
        let cookie = Self.normalizedNonEmpty(sessionCookie)
        self.authToken = token
        self.sessionCookie = cookie
        self.tokenSnapshot.withLock { $0 = token }
    }

    public func clearETagCache() {
        etagCache.removeAll()
    }

    // MARK: - Authenticated URL Builders

    /// Builds an authenticated URL for a server-relative path (e.g. `WKWebView` routes).
    /// Appends `?token=<key>` when an auth token is configured so the server's auth gate
    /// establishes the session cookie via redirect (`AuthDecision::Establish`).
    public nonisolated func authenticatedURL(forPath path: String) -> URL? {
        guard !path.isEmpty else { return nil }

        let targetURL: URL
        if let absolute = URL(string: path), let scheme = absolute.scheme, !scheme.isEmpty {
            targetURL = absolute
        } else {
            let normalized = path.hasPrefix("/") ? path : "/\(path)"
            guard let resolved = URL(string: normalized, relativeTo: baseURL)?.absoluteURL else {
                return nil
            }
            targetURL = resolved
        }

        guard var components = URLComponents(url: targetURL, resolvingAgainstBaseURL: false) else {
            return nil
        }

        // Only attach the access token when targetURL matches this server's exact origin
        // (scheme + host + normalized port) so credentials never leak to external hosts.
        let sameOrigin = Self.normalizedOrigin(targetURL) == Self.normalizedOrigin(baseURL)
        if sameOrigin, let token = tokenSnapshot.withLock({ $0 }) {
            var items = components.queryItems ?? []
            if !items.contains(where: { $0.name == "token" }) {
                items.append(URLQueryItem(name: "token", value: token))
                components.queryItems = items
            }
        }
        return components.url
    }

    private nonisolated static func normalizedOrigin(_ url: URL) -> (scheme: String, host: String, port: Int)? {
        guard let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(),
              !scheme.isEmpty, !host.isEmpty else {
            return nil
        }
        let port = url.port ?? (scheme == "https" || scheme == "wss" ? 443 : 80)
        return (scheme, host, port)
    }

    /// Builds an authenticated `/api/serve/<path>` URL for an absolute file path returned by the server.
    public nonisolated func mediaURL(for serverPath: String) -> URL? {
        let trimmed = serverPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else { return nil }

        let segments = trimmed.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !segments.isEmpty, !segments.contains("..") else { return nil }

        let encodedSegments = segments.map { segment in
            segment.addingPercentEncoding(withAllowedCharacters: Self.pathSegmentAllowed) ?? segment
        }
        let servePath = "/api/serve/" + encodedSegments.joined(separator: "/")

        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        components.percentEncodedPath = servePath
        if let token = tokenSnapshot.withLock({ $0 }) {
            components.queryItems = [URLQueryItem(name: "token", value: token)]
        }
        return components.url
    }

    // MARK: - Overview / Workspaces / Buddies / Catalog

    public func fetchOverview() async throws -> [WorkspaceRoster] {
        try await get("/api/buddies/overview", useETag: true)
    }

    public func fetchUnread() async throws -> [OwnerUnread] {
        try await get("/api/buddies/unread", useETag: true)
    }

    public func fetchBuddy(id: String) async throws -> BuddyDetail {
        try await get("/api/buddies/\(encodePathSegment(id))", useETag: true)
    }

    public func fetchProviderCatalog() async throws -> ProviderCatalog {
        try await get("/api/provider-catalog", useETag: true)
    }

    // MARK: - Settings & Color Palettes

    public func fetchSettings() async throws -> ServerSettings {
        try await get("/api/settings")
    }

    @discardableResult
    public func saveSettings(_ settings: ServerSettings) async throws -> ServerSettings {
        try await send(method: "POST", path: "/api/settings", body: settings)
    }

    public func fetchCustomPalettes() async throws -> [String: Palette16] {
        try await get("/api/custom-palettes")
    }

    // MARK: - Channels & Posts

    public func fetchChannels(
        workspaceId: String,
        includeArchived: Bool = false
    ) async throws -> [Channel] {
        var query: [URLQueryItem] = []
        if includeArchived {
            query.append(URLQueryItem(name: "archived", value: "1"))
        }
        return try await get(
            "/api/buddies/workspaces/\(encodePathSegment(workspaceId))/channels",
            queryItems: query,
            useETag: true
        )
    }

    public func createChannel(
        workspaceId: String,
        name: String,
        purpose: String,
        key: String = UUID().uuidString
    ) async throws -> Channel {
        let body = ChannelBody(name: name, purpose: purpose, key: key)
        return try await send(
            method: "POST",
            path: "/api/buddies/workspaces/\(encodePathSegment(workspaceId))/channels",
            body: body
        )
    }

    public func archiveChannel(
        channelId: String,
        archived: Bool,
        key: String = UUID().uuidString
    ) async throws -> Channel {
        let body = ArchiveBody(archived: archived, key: key)
        return try await send(
            method: "POST",
            path: "/api/buddies/channels/\(encodePathSegment(channelId))/archive",
            body: body
        )
    }

    /// Restores (unarchives) a channel via `POST /api/buddies/channels/{channelId}/archive`
    /// with `archived: false` (the server has no separate `/restore` route).
    public func restoreChannel(
        channelId: String,
        key: String = UUID().uuidString
    ) async throws -> Channel {
        try await archiveChannel(channelId: channelId, archived: false, key: key)
    }

    /// Fetches the owner's channel inbox (requests, waitingOn, channels with `unread` and
    /// `lastReadOrd`, and `unreadThreads`) from `GET /api/buddies/workspaces/{workspaceId}/inbox`.
    public func fetchChannelInbox(workspaceId: String) async throws -> Inbox {
        try await get(
            "/api/buddies/workspaces/\(encodePathSegment(workspaceId))/inbox",
            useETag: true
        )
    }

    /// Registers a workspace via `POST /api/buddies/workspaces`.
    public func createWorkspace(name: String? = nil, rootPath: String) async throws -> Workspace {
        let body = WorkspaceCreateBody(name: Self.normalizedNonEmpty(name), rootPath: rootPath)
        return try await send(
            method: "POST",
            path: "/api/buddies/workspaces",
            body: body
        )
    }

    public func renameChannel(
        channelId: String,
        name: String,
        key: String = UUID().uuidString
    ) async throws -> Channel {
        let body = RenameBody(name: name, key: key)
        return try await send(
            method: "POST",
            path: "/api/buddies/channels/\(encodePathSegment(channelId))/rename",
            body: body
        )
    }

    public func fetchChannelPosts(
        channelId: String,
        before: String? = nil,
        from: String? = nil,
        limit: Int = 50
    ) async throws -> ChannelPage {
        var query = [URLQueryItem(name: "limit", value: String(limit))]
        if let before, !before.isEmpty {
            query.append(URLQueryItem(name: "before", value: before))
        } else if let from, !from.isEmpty {
            query.append(URLQueryItem(name: "from", value: from))
        }
        return try await get(
            "/api/buddies/channels/\(encodePathSegment(channelId))/posts",
            queryItems: query,
            useETag: true
        )
    }

    /// Creates a post in a channel (or replies in a thread when `replyToId` is set).
    /// Note: the Rust server returns `{ "post": Post }`, which this method unwraps.
    /// Broadcast replies are rejected server-side and therefore intentionally omitted.
    public func createPost(
        channelId: String,
        body: String,
        replyToId: String? = nil,
        kind: PostKind = .inform,
        taskId: String? = nil,
        purpose: String? = nil,
        evidence: [String] = [],
        mentionConfigs: [OwnerPostMentionConfig] = [],
        asBuddyId: String? = nil,
        answers: String? = nil,
        key: String = UUID().uuidString
    ) async throws -> Post {
        // CreatePostRequest is the one encoding of PostBody; an empty list is omitted (server default).
        let payload = CreatePostRequest(
            body: body,
            kind: kind,
            replyToId: replyToId,
            taskId: taskId,
            purpose: purpose,
            evidence: evidence,
            mentionConfigs: mentionConfigs.isEmpty ? nil : mentionConfigs,
            asBuddyId: asBuddyId,
            answers: answers,
            key: key
        )
        let envelope: PostCreatedEnvelope = try await send(
            method: "POST",
            path: "/api/buddies/channels/\(encodePathSegment(channelId))/posts",
            body: payload
        )
        return envelope.post
    }

    public func editPost(
        postId: String,
        body: String,
        baseRevision: Int,
        key: String = UUID().uuidString
    ) async throws -> Post {
        let payload = PostEditBody(body: body, baseRevision: baseRevision, key: key)
        return try await send(
            method: "PATCH",
            path: "/api/buddies/posts/\(encodePathSegment(postId))",
            body: payload
        )
    }

    public func fetchThread(
        postId: String,
        before: String? = nil,
        from: String? = nil,
        limit: Int = 50
    ) async throws -> ThreadPage {
        var query = [URLQueryItem(name: "limit", value: String(limit))]
        if let before, !before.isEmpty {
            query.append(URLQueryItem(name: "before", value: before))
        } else if let from, !from.isEmpty {
            query.append(URLQueryItem(name: "from", value: from))
        }
        return try await get(
            "/api/buddies/posts/\(encodePathSegment(postId))/thread",
            queryItems: query,
            useETag: true
        )
    }

    public func fetchThreadSeats(roots: [String]) async throws -> [String: ThreadSeatsResult] {
        let query = [URLQueryItem(name: "roots", value: roots.joined(separator: ","))]
        return try await get("/api/buddies/threads/seats", queryItems: query)
    }

    public func fetchFollowedThreads(_ scope: ThreadScope, limit: Int = 30) async throws -> FollowedThreads {
        let path = switch scope {
        case .all: "/api/buddies/threads"
        case .project(let id): "/api/buddies/workspaces/\(encodePathSegment(id))/threads"
        }
        return try await get(path, queryItems: [URLQueryItem(name: "limit", value: String(limit))], useETag: true)
    }

    public func fetchResponding() async throws -> [ChannelResponse] {
        try await get("/api/buddies/responding", useETag: true)
    }

    /// Toggles an emoji reaction (`active: true` adds, `active: false` removes).
    public func react(
        postId: String,
        emoji: String,
        active: Bool = true,
        key: String = UUID().uuidString
    ) async throws -> Post {
        let payload = ReactionBody(emoji: emoji, active: active, key: key)
        return try await send(
            method: "PUT",
            path: "/api/buddies/posts/\(encodePathSegment(postId))/reaction",
            body: payload
        )
    }

    public func retryReply(
        postId: String,
        config: ConversationConfig,
        key: String = UUID().uuidString
    ) async throws -> ReplyRetryResult {
        let payload = RetryBody(config: config, key: key)
        return try await send(
            method: "POST",
            path: "/api/buddies/posts/\(encodePathSegment(postId))/retry",
            body: payload
        )
    }

    public func fetchResponding(channelId: String) async throws -> [ChannelResponse] {
        try await get("/api/buddies/channels/\(encodePathSegment(channelId))/responding")
    }

    /// Marks a channel read through `postId`.
    @discardableResult
    public func markChannelRead(channelId: String, postId: String) async throws -> OKResponse {
        let payload = ChannelReadMarkBody(channelId: channelId, postId: postId)
        return try await send(method: "POST", path: "/api/buddies/read", body: payload)
    }

    /// Marks a single thread read through `postId`.
    @discardableResult
    public func markThreadRead(rootId: String, postId: String) async throws -> OKResponse {
        let payload = ThreadReadMarkBody(rootId: rootId, postId: postId)
        return try await send(method: "POST", path: "/api/buddies/read", body: payload)
    }

    /// Marks multiple threads read (1–200 items) in one request.
    @discardableResult
    public func markThreadsRead(_ reads: [(rootId: String, postId: String)]) async throws -> OKResponse {
        let payload = ThreadReadBatchBody(
            reads: reads.map { ThreadReadMarkBody(rootId: $0.rootId, postId: $0.postId) }
        )
        return try await send(method: "POST", path: "/api/buddies/read", body: payload)
    }

    // Pattern: one-write-path (docs/patterns.md#one-write-path)
    enum UploadTarget {
        case channel(String)
        case conversation(String)
    }

    /// DMs use the conversation upload route but share the channel composer's Markdown.
    /// A missing descriptor must fail the send, especially when the image is the whole message.
    func attach(_ attachments: [MediaAttachmentUpload], to body: String, in target: UploadTarget) async throws -> String {
        var text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !attachments.isEmpty else { return text }
        let path: String
        let fields: [(name: String, value: String)]
        switch target {
        case .channel(let id):
            path = "/api/buddies/channels/\(encodePathSegment(id))/media"
            fields = []
        case .conversation(let id):
            path = "/api/upload"
            // The server streams parts to disk, so conversationId must precede the files.
            fields = [("conversationId", id)]
        }
        var links: [String] = []
        for attachment in attachments {
            let boundary = "Buddies-\(UUID().uuidString)"
            let multipart = Self.buildMultipartBody(
                boundary: boundary,
                fields: fields,
                files: [("files", attachment.filename, attachment.mimeType, attachment.data)]
            )
            let request = makeRequest(
                url: try buildURL(path: path, queryItems: []),
                method: "POST",
                body: multipart,
                contentType: "multipart/form-data; boundary=\(boundary)"
            )
            let result = try decode(BuddyMediaResult.self, from: await execute(request))
            guard result.files.count == 1, let file = result.files.first, file.absolutePath.hasPrefix("/") else {
                throw BuddiesHTTPError.invalidResponse
            }
            links.append(ChannelsStore.mediaMarkdown(
                originalName: file.originalName, absolutePath: file.absolutePath, mimeType: file.mimeType
            ))
        }
        if !text.isEmpty { text += "\n\n" }
        return text + links.joined(separator: "\n")
    }

    public func openBuddyDirect(buddyId: String) async throws -> DirectOpenResponse {
        try await sendEmpty(
            method: "POST",
            path: "/api/buddies/\(encodePathSegment(buddyId))/direct"
        )
    }

    public func fetchDirectChain(buddyId: String) async throws -> DirectChain {
        try await get("/api/buddies/\(encodePathSegment(buddyId))/direct/chain")
    }

    public func newBuddyDirectChat(
        buddyId: String,
        config: ConversationConfig? = nil,
        message: String? = nil,
        key: String = UUID().uuidString
    ) async throws -> NewDirectChatResponse {
        let payload = NewDirectBody(config: config, message: message, key: key)
        return try await send(
            method: "POST",
            path: "/api/buddies/\(encodePathSegment(buddyId))/direct/new-chat",
            body: payload
        )
    }

    public func wakeBuddy(buddyId: String) async throws -> WakeResponse {
        try await sendEmpty(
            method: "POST",
            path: "/api/buddies/\(encodePathSegment(buddyId))/wake"
        )
    }

    // MARK: - Conversations

    public func fetchConversations(
        limit: Int = 50,
        before: RowCursor? = nil
    ) async throws -> ConversationListPage {
        var query = [URLQueryItem(name: "limit", value: String(limit))]
        if let before {
            query.append(URLQueryItem(name: "beforeActivityAt", value: String(before.activityAt)))
            query.append(URLQueryItem(name: "beforeId", value: before.id))
        }
        return try await get("/api/conversations", queryItems: query, useETag: true)
    }

    public func fetchConversationDetail(id: String) async throws -> ConversationDetail {
        try await get("/api/conversations/\(encodePathSegment(id))", useETag: true)
    }

    public func fetchMessages(
        conversationId: String,
        afterSeq: Int = -1,
        limit: Int = 50,
        beforeSeq: Int? = nil,
        tail: Int? = nil
    ) async throws -> MessagePage {
        var query = [URLQueryItem(name: "limit", value: String(limit))]
        if let tail {
            query.append(URLQueryItem(name: "tail", value: String(tail)))
        } else if let beforeSeq {
            query.append(URLQueryItem(name: "beforeSeq", value: String(beforeSeq)))
        } else {
            query.append(URLQueryItem(name: "afterSeq", value: String(afterSeq)))
        }
        return try await get(
            "/api/conversations/\(encodePathSegment(conversationId))/messages",
            queryItems: query,
            useETag: true
        )
    }

    // MARK: - Search & Expeditions

    public func searchWorkspace(workspaceId: String, query: String) async throws -> SearchResults {
        try await get(
            "/api/buddies/workspaces/\(encodePathSegment(workspaceId))/search",
            queryItems: [URLQueryItem(name: "q", value: query)]
        )
    }

    public func fetchExpeditions() async throws -> [ExpeditionRow] {
        try await get("/api/expeditions", useETag: true)
    }

    // MARK: - Multipart Builder

    static func buildMultipartBody(
        boundary: String,
        fields: [(name: String, value: String)] = [],
        files: [(fieldName: String, filename: String, mimeType: String, data: Data)]
    ) -> Data {
        var body = Data()
        let lineBreak = Data("\r\n".utf8)

        for field in fields {
            let escapedName = escapeHeaderParameter(field.name)
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(Data("Content-Disposition: form-data; name=\"\(escapedName)\"\r\n\r\n".utf8))
            body.append(Data(field.value.utf8))
            body.append(lineBreak)
        }

        for file in files {
            let escapedField = escapeHeaderParameter(file.fieldName)
            let escapedName = escapeHeaderParameter(file.filename)
            let safeMime = file.mimeType
                .replacingOccurrences(of: "\r", with: "")
                .replacingOccurrences(of: "\n", with: "")
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(
                Data("Content-Disposition: form-data; name=\"\(escapedField)\"; filename=\"\(escapedName)\"\r\n".utf8)
            )
            body.append(Data("Content-Type: \(safeMime)\r\n\r\n".utf8))
            body.append(file.data)
            body.append(lineBreak)
        }

        body.append(Data("--\(boundary)--\r\n".utf8))
        return body
    }

    private static func escapeHeaderParameter(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\"", with: "_")
    }

    // MARK: - Core Request Pipeline

    func get<T: Decodable>(
        _ path: String,
        queryItems: [URLQueryItem] = [],
        useETag: Bool = false
    ) async throws -> T {
        let url = try buildURL(path: path, queryItems: queryItems)
        let request = makeRequest(url: url, method: "GET", body: nil, contentType: nil, useETag: useETag)
        let data = try await execute(request, allowETagCache: useETag)
        return try decode(T.self, from: data)
    }

    func send<Body: Encodable, Response: Decodable>(
        method: String,
        path: String,
        body: Body
    ) async throws -> Response {
        let url = try buildURL(path: path, queryItems: [])
        let encoded: Data
        do {
            encoded = try encoder.encode(body)
        } catch {
            throw BuddiesHTTPError.encodingError(error.localizedDescription)
        }
        let request = makeRequest(url: url, method: method, body: encoded, contentType: "application/json")
        let data = try await execute(request)
        return try decode(Response.self, from: data)
    }

    func sendEmpty<Response: Decodable>(method: String, path: String) async throws -> Response {
        let url = try buildURL(path: path, queryItems: [])
        let request = makeRequest(url: url, method: method, body: nil, contentType: nil)
        let data = try await execute(request)
        return try decode(Response.self, from: data)
    }

    private func buildURL(path: String, queryItems: [URLQueryItem]) throws -> URL {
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
        return url
    }

    private func makeRequest(
        url: URL,
        method: String,
        body: Data?,
        contentType: String?,
        useETag: Bool = false
    ) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let contentType {
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        if let body {
            request.httpBody = body
        }
        if let authToken {
            request.setValue("Bearer \(authToken)", forHTTPHeaderField: "Authorization")
        }
        if let sessionCookie {
            let formatted = sessionCookie.contains("=") ? sessionCookie : "\(PairingClient.sessionCookieName)=\(sessionCookie)"
            request.setValue(formatted, forHTTPHeaderField: "Cookie")
        }
        if useETag, let cached = etagCache[url] {
            request.setValue(cached.etag, forHTTPHeaderField: "If-None-Match")
            request.cachePolicy = .reloadIgnoringLocalCacheData
        }
        return request
    }

    private func execute(_ request: URLRequest, allowETagCache: Bool = false) async throws -> Data {
        let url = request.url!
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

        if http.statusCode == 304, allowETagCache, let cached = etagCache[url] {
            return cached.data
        }

        guard (200...299).contains(http.statusCode) else {
            throw mapError(status: http.statusCode, data: data)
        }

        if allowETagCache, let etag = headerValue("ETag", in: http), !etag.isEmpty {
            etagCache[url] = (etag: etag, data: data)
        }

        return data
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            throw BuddiesHTTPError.decodingError(error.localizedDescription)
        }
    }

    private func mapError(status: Int, data: Data) -> BuddiesHTTPError {
        let (code, message) = parseServerError(data)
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

    private func parseServerError(_ data: Data) -> (code: String?, message: String) {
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

    func encodePathSegment(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: Self.pathSegmentAllowed) ?? value
    }

    private func headerValue(_ name: String, in response: HTTPURLResponse) -> String? {
        let target = name.lowercased()
        for (key, value) in response.allHeaderFields {
            if String(describing: key).lowercased() == target {
                return String(describing: value)
            }
        }
        return nil
    }

    private static let pathSegmentAllowed: CharacterSet = {
        var set = CharacterSet.urlPathAllowed
        set.remove(charactersIn: "/?#%;")
        return set
    }()

    private static func normalizedOrigin(_ url: URL) -> URL {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme,
              let host = components.host else {
            return url
        }
        var origin = URLComponents()
        origin.scheme = scheme
        origin.host = host
        origin.port = components.port
        return origin.url ?? url
    }

    private static func normalizedNonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

// MARK: - Internal Wire Request/Envelope Shapes (Verified vs Rust Server)

private struct PostCreatedEnvelope: Decodable {
    let post: Post
}

private struct ChannelBody: Encodable {
    let name: String
    let purpose: String
    let key: String
}

private struct ArchiveBody: Encodable {
    let archived: Bool
    let key: String
}

private struct WorkspaceCreateBody: Encodable {
    let name: String?
    let rootPath: String
}

private struct RenameBody: Encodable {
    let name: String
    let key: String
}

private struct PostEditBody: Encodable {
    let body: String
    let baseRevision: Int
    let key: String
}

private struct ReactionBody: Encodable {
    let emoji: String
    let active: Bool
    let key: String
}

private struct RetryBody: Encodable {
    let config: ConversationConfig
    let key: String
}

private struct NewDirectBody: Encodable {
    let config: ConversationConfig?
    let message: String?
    let key: String
}

private struct ChannelReadMarkBody: Encodable {
    let channelId: String
    let postId: String
}

private struct ThreadReadMarkBody: Encodable {
    let rootId: String
    let postId: String
}

private struct ThreadReadBatchBody: Encodable {
    let reads: [ThreadReadMarkBody]
}

private extension BuddiesHTTPError {
    static func encodingError(_ message: String) -> BuddiesHTTPError {
        .badRequest("Failed to encode request body: \(message)")
    }
}
