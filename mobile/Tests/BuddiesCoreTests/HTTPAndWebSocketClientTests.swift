@testable import BuddiesCore
import BuddiesWire
import Foundation
import os
import Testing

/// Parallel-safe mock `URLProtocol` keyed by request host for Swift Testing suites.
final class CoreMockURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)

    private static let handlers = OSAllocatedUnfairLock<[String: Handler]>(initialState: [:])

    static func makeSession(host: String, handler: @escaping Handler) -> URLSession {
        handlers.withLock { $0[host.lowercased()] = handler }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CoreMockURLProtocol.self]
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }

    static func unregister(host: String) {
        _ = handlers.withLock { $0.removeValue(forKey: host.lowercased()) }
    }

    static func readBodyData(from request: URLRequest) -> Data {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else {
            return Data()
        }
        stream.open()
        defer { stream.close() }
        var result = Data()
        let bufferSize = 4096
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let read = stream.read(buffer, maxLength: bufferSize)
            if read <= 0 { break }
            result.append(buffer, count: read)
        }
        return result
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host?.lowercased() else { return false }
        return handlers.withLock { $0[host] != nil }
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let host = request.url?.host?.lowercased(),
              let handler = Self.handlers.withLock({ $0[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !data.isEmpty {
                client?.urlProtocol(self, didLoad: data)
            }
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

@Suite("BuddiesHTTPClient & BuddiesWebSocketClient Helpers")
struct HTTPAndWebSocketClientTests {
    // MARK: - BuddiesHTTPClient Auth & ETag Caching

    @Test("HTTP client sends Authorization Bearer header and hits ETag 304 cache")
    func bearerHeaderAndETag304Cache() async throws {
        let host = "http-etag-\(UUID().uuidString.lowercased()).buddies.local"
        let baseURL = try #require(URL(string: "https://\(host)"))
        let state = OSAllocatedUnfairLock<(callCount: Int, auths: [String?], ifNoneMatches: [String?])>(
            initialState: (0, [], [])
        )

        let payload = Data(#"[{"workspaceId":"ws_1","requests":3,"unreadChannels":1,"unreadThreads":2},{"workspaceId":"ws_2","requests":0,"unreadChannels":0,"unreadThreads":4}]"#.utf8)
        let session = CoreMockURLProtocol.makeSession(host: host) { request in
            let currentCall = state.withLock { s -> Int in
                s.callCount += 1
                s.auths.append(request.value(forHTTPHeaderField: "Authorization"))
                s.ifNoneMatches.append(request.value(forHTTPHeaderField: "If-None-Match"))
                return s.callCount
            }
            if currentCall == 1 {
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json", "ETag": "\"v1-etag\""]
                )!
                return (response, payload)
            } else {
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 304,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["ETag": "\"v1-etag\""]
                )!
                return (response, Data())
            }
        }
        defer {
            session.finishTasksAndInvalidate()
            CoreMockURLProtocol.unregister(host: host)
        }

        let client = BuddiesHTTPClient(baseURL: baseURL, authToken: "tok_secret", session: session)
        let first = try await client.fetchUnread()
        let second = try await client.fetchUnread()

        #expect(first == [
            OwnerUnread(workspaceId: "ws_1", requests: 3, unreadChannels: 1, unreadThreads: 2),
            OwnerUnread(workspaceId: "ws_2", requests: 0, unreadChannels: 0, unreadThreads: 4),
        ])
        #expect(second == first)

        let snapshot = state.withLock { $0 }
        #expect(snapshot.callCount == 2)
        #expect(snapshot.auths == ["Bearer tok_secret", "Bearer tok_secret"])
        #expect(snapshot.ifNoneMatches == [nil, "\"v1-etag\""])
    }

    // MARK: - createPost & react

    @Test("createPost unwraps { post: ... } envelope and react sends active Bool")
    func createPostAndReact() async throws {
        let host = "http-post-\(UUID().uuidString.lowercased()).buddies.local"
        let baseURL = try #require(URL(string: "https://\(host)"))
        let captured = OSAllocatedUnfairLock<[(path: String, method: String, body: Data)]>(initialState: [])

        let postJSON = """
        {
          "id": "p_1",
          "channelId": "ch_1",
          "author": { "kind": "owner" },
          "body": "Hello team",
          "evidence": [],
          "request": { "state": "none" },
          "createdAt": "2026-12-28T10:00:00Z",
          "ord": "0001",
          "broadcast": false,
          "reactions": [{ "emoji": "👍", "actorKey": "owner" }]
        }
        """

        let session = CoreMockURLProtocol.makeSession(host: host) { request in
            let body = CoreMockURLProtocol.readBodyData(from: request)
            captured.withLock {
                $0.append((request.url!.path, request.httpMethod ?? "", body))
            }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            if request.httpMethod == "POST" {
                return (response, Data("{\"post\":\(postJSON)}".utf8))
            }
            return (response, Data(postJSON.utf8))
        }
        defer {
            session.finishTasksAndInvalidate()
            CoreMockURLProtocol.unregister(host: host)
        }

        let client = BuddiesHTTPClient(baseURL: baseURL, authToken: "tok", session: session)
        let created = try await client.createPost(channelId: "ch_1", body: "Hello team", key: "idem-1")
        #expect(created.id == "p_1")
        #expect(created.body == "Hello team")

        let reacted = try await client.react(postId: "p_1", emoji: "👍", active: false, key: "idem-2")
        #expect(reacted.id == "p_1")

        let calls = captured.withLock { $0 }
        #expect(calls.count == 2)
        #expect(calls[0].method == "POST")
        #expect(calls[0].path == "/api/buddies/channels/ch_1/posts")
        let postObj = try JSONSerialization.jsonObject(with: calls[0].body) as? [String: Any]
        #expect(postObj?["body"] as? String == "Hello team")
        #expect(postObj?["key"] as? String == "idem-1")

        #expect(calls[1].method == "PUT")
        #expect(calls[1].path == "/api/buddies/posts/p_1/reaction")
        let reactObj = try JSONSerialization.jsonObject(with: calls[1].body) as? [String: Any]
        #expect(reactObj?["emoji"] as? String == "👍")
        #expect(reactObj?["active"] as? Bool == false)
        #expect(reactObj?["key"] as? String == "idem-2")
    }

    // MARK: - Multipart Uploads

    @Test("Image-only messages use the conversation upload route, with the ID before the files")
    func multipartUploads() async throws {
        let host = "http-upload-\(UUID().uuidString.lowercased()).buddies.local"
        let baseURL = try #require(URL(string: "https://\(host)"))
        let captured = OSAllocatedUnfairLock<[(path: String, bodyString: String)]>(initialState: [])

        let responseJSON = """
        {
          "files": [
            {
              "originalName": "shot.png",
              "absolutePath": "/tmp/uploads/shot.png",
              "mimeType": "image/png",
              "size": 4
            }
          ]
        }
        """

        let session = CoreMockURLProtocol.makeSession(host: host) { request in
            let body = CoreMockURLProtocol.readBodyData(from: request)
            let bodyString = String(decoding: body, as: UTF8.self)
            captured.withLock { $0.append((request.url!.path, bodyString)) }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(responseJSON.utf8))
        }
        defer {
            session.finishTasksAndInvalidate()
            CoreMockURLProtocol.unregister(host: host)
        }

        let client = BuddiesHTTPClient(baseURL: baseURL, authToken: "tok", session: session)
        let bytes = Data([0x89, 0x50, 0x4E, 0x47])

        let image = MediaAttachmentUpload(filename: "shot.png", mimeType: "image/png", data: bytes)
        let post = try await client.attach([image], to: "See this", in: .channel("ch_9"))
        let dm = try await client.attach([image], to: "", in: .conversation("conv_42"))
        #expect(dm == "![shot.png](/tmp/uploads/shot.png)")
        #expect(post == "See this\n\n" + dm)

        let calls = captured.withLock { $0 }
        #expect(calls.count == 2)

        #expect(calls[0].path == "/api/buddies/channels/ch_9/media")
        #expect(calls[0].bodyString.contains("name=\"files\"; filename=\"shot.png\""))
        #expect(calls[0].bodyString.contains("Content-Type: image/png"))

        #expect(calls[1].path == "/api/upload")
        let convIdx = try #require(calls[1].bodyString.range(of: "name=\"conversationId\"")?.lowerBound)
        let fileIdx = try #require(calls[1].bodyString.range(of: "name=\"files\"; filename=\"shot.png\"")?.lowerBound)
        #expect(convIdx < fileIdx)
        #expect(calls[1].bodyString.contains("conv_42"))
    }

    @Test("A correlated config patch finishes the command, a conflict patch does not")
    func configAcknowledgement() throws {
        let state = ConversationConfigState(
            config: .defaultConfig(provider: "codex"), revision: 2,
            resolution: .resolved(catalogRevision: "v", value: .init(provider: "codex", modelId: "model"))
        )
        let patch = ServerFrame.patch(id: "dm", patch: .config(state: state, commandId: "apply"))
        let decoded = try BuddiesWebSocketClient.decodeFrameData(JSONEncoder().encode(patch))
        #expect(decoded.commandResult?.0 == "apply")
        #expect(decoded.commandResult?.1 == .accepted)
        let conflict = ServerFrame.patch(id: "dm", patch: .config(state: state, commandId: nil))
        #expect(conflict.commandResult == nil)
    }

    // MARK: - mediaURL & authenticatedURL

    @Test("mediaURL rejects path traversal and relative paths, encodes valid paths with token")
    func mediaURLSecurityAndEncoding() throws {
        let baseURL = try #require(URL(string: "https://mac.ts.net"))
        let client = BuddiesHTTPClient(baseURL: baseURL, authToken: "tok_123")

        #expect(client.mediaURL(for: "/Users/dev/../etc/passwd") == nil)
        #expect(client.mediaURL(for: "../secret") == nil)
        #expect(client.mediaURL(for: "relative/file.png") == nil)
        #expect(client.mediaURL(for: "/") == nil)

        let valid = try #require(client.mediaURL(for: "/Users/dev/my image.png"))
        #expect(valid.absoluteString == "https://mac.ts.net/api/serve/Users/dev/my%20image.png?token=tok_123")

        let authURL = try #require(client.authenticatedURL(forPath: "/expeditions/exp_1"))
        #expect(authURL.absoluteString == "https://mac.ts.net/expeditions/exp_1?token=tok_123")
    }

    // MARK: - HTTP error mapping

    @Test("HTTP client maps 401 and 409 conflict responses cleanly")
    func httpErrorMapping() async throws {
        let host = "http-err-\(UUID().uuidString.lowercased()).buddies.local"
        let baseURL = try #require(URL(string: "https://\(host)"))
        let mode = OSAllocatedUnfairLock<Int>(initialState: 401)

        let session = CoreMockURLProtocol.makeSession(host: host) { request in
            let code = mode.withLock { $0 }
            let body = code == 409
                ? Data(#"{"code":"edit_conflict","message":"Revision stale"}"#.utf8)
                : Data(#"{"message":"Unauthorized"}"#.utf8)
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: code,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, body)
        }
        defer {
            session.finishTasksAndInvalidate()
            CoreMockURLProtocol.unregister(host: host)
        }

        let client = BuddiesHTTPClient(baseURL: baseURL, authToken: "bad", session: session)
        await #expect(throws: BuddiesHTTPError.unauthorized) {
            _ = try await client.fetchUnread()
        }

        mode.withLock { $0 = 409 }
        await #expect(throws: BuddiesHTTPError.conflict(code: "edit_conflict", message: "Revision stale")) {
            _ = try await client.editPost(postId: "p1", body: "x", baseRevision: 1)
        }
    }

    // MARK: - BuddiesWebSocketClient static helpers

    @Test("buildWebSocketURL converts schemes, normalizes /ws, and sets query items")
    func buildWebSocketURLTests() throws {
        let httpURL = try BuddiesWebSocketClient.buildWebSocketURL(
            baseURL: try #require(URL(string: "http://localhost:3000/")),
            protocolVersion: 4,
            helloLimit: 60
        )
        #expect(httpURL.absoluteString == "ws://localhost:3000/ws?protocol=4&limit=60")

        let httpsURL = try BuddiesWebSocketClient.buildWebSocketURL(
            baseURL: try #require(URL(string: "https://mac.ts.net/ws")),
            protocolVersion: 4,
            helloLimit: 0
        )
        #expect(httpsURL.absoluteString == "wss://mac.ts.net/ws?protocol=4&limit=1")

        #expect(throws: WebSocketClientError.invalidURL) {
            _ = try BuddiesWebSocketClient.buildWebSocketURL(
                baseURL: try #require(URL(string: "ftp://example.com"))
            )
        }
    }

    @Test("makeWebSocketRequest attaches Bearer token and formatted unleashd_auth cookie")
    func makeWebSocketRequestHeaders() throws {
        let req = try BuddiesWebSocketClient.makeWebSocketRequest(
            baseURL: try #require(URL(string: "https://mac.ts.net")),
            authToken: "secret-tok",
            sessionCookie: "encoded-val"
        )
        #expect(req.url?.absoluteString == "wss://mac.ts.net/ws?protocol=4&limit=80")
        #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer secret-tok")
        #expect(req.value(forHTTPHeaderField: "Cookie") == "unleashd_auth=encoded-val")

        let req2 = try BuddiesWebSocketClient.makeWebSocketRequest(
            baseURL: try #require(URL(string: "https://mac.ts.net")),
            authToken: nil,
            sessionCookie: "unleashd_auth=already-prefixed"
        )
        #expect(req2.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(req2.value(forHTTPHeaderField: "Cookie") == "unleashd_auth=already-prefixed")
    }

    @Test("decodeFrameData decodes plain JSON and gzipped binary hello frames")
    func decodeFrameDataPlainAndGzipped() throws {
        let helloJSON = Data("""
        {
          "type": "hello",
          "protocol": { "version": 4 },
          "defaultCwd": "/repo",
          "loading": false,
          "archivedBuddyIds": [],
          "totalRows": 0,
          "hasMore": false,
          "cwds": [],
          "buddies": [],
          "rows": []
        }
        """.utf8)

        let plain = try BuddiesWebSocketClient.decodeFrameData(helloJSON)
        let gzippedBytes = try GzipInflate.gzip(helloJSON)
        #expect(GzipInflate.isGzipped(gzippedBytes))
        let inflated = try BuddiesWebSocketClient.decodeFrameData(gzippedBytes)

        guard case let .hello(plainPayload) = plain,
              case let .hello(inflatedPayload) = inflated else {
            Issue.record("Expected both frames to decode as .hello")
            return
        }
        #expect(plainPayload == inflatedPayload)
        #expect(plainPayload.defaultCwd == "/repo")
        #expect(plainPayload.protocolVersion == 4)
    }

    @Test("reconnectDelay follows capped exponential curve with zero and max jitter")
    func reconnectDelayCurve() {
        #expect(BuddiesWebSocketClient.reconnectDelay(attempt: 1, jitterRatio: 0) == .seconds(0.5))
        #expect(BuddiesWebSocketClient.reconnectDelay(attempt: 2, jitterRatio: 0) == .seconds(1.0))
        #expect(BuddiesWebSocketClient.reconnectDelay(attempt: 3, jitterRatio: 0) == .seconds(2.0))
        #expect(BuddiesWebSocketClient.reconnectDelay(attempt: 4, jitterRatio: 0) == .seconds(4.0))
        #expect(BuddiesWebSocketClient.reconnectDelay(attempt: 5, jitterRatio: 0) == .seconds(8.0))
        #expect(BuddiesWebSocketClient.reconnectDelay(attempt: 6, jitterRatio: 0) == .seconds(15.0))
        #expect(BuddiesWebSocketClient.reconnectDelay(attempt: 10, jitterRatio: 0) == .seconds(15.0))
        #expect(BuddiesWebSocketClient.reconnectDelay(attempt: 6, jitterRatio: 0.2) == .seconds(18.0))
        // Clamped above maxJitterRatio
        #expect(BuddiesWebSocketClient.reconnectDelay(attempt: 6, jitterRatio: 5.0) == .seconds(18.0))
    }
}
