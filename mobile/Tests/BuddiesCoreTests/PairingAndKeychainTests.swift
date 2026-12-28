import BuddiesCore
import Foundation
import os
import Testing

@Suite("PairingClient & Credential Store")
struct PairingAndKeychainTests {
    // MARK: - PairingClient.parse(_:)

    @Test("PairingClient.parse handles pair links, token links, deep links, and bare hosts")
    func parseAllForms() throws {
        let pairURL = try #require(URL(string: "https://mac.ts.net"))
        #expect(
            PairingClient.parse("https://mac.ts.net/__auth/pair?code=abc")
                == .pairingCode(baseURL: pairURL, code: "abc")
        )
        #expect(
            PairingClient.parse("  https://mac.ts.net/?token=secret  ")
                == .directToken(baseURL: pairURL, token: "secret")
        )
        #expect(
            PairingClient.parse("buddies://pair?url=https%3A%2F%2Fmac.ts.net&code=abc")
                == .pairingCode(baseURL: pairURL, code: "abc")
        )
        #expect(
            PairingClient.parse("buddies://pair?url=https%3A%2F%2Fmac.ts.net&token=tok123")
                == .directToken(baseURL: pairURL, token: "tok123")
        )
        #expect(
            PairingClient.parse("buddies://pair?url=https%3A%2F%2Fmac.ts.net")
                == .baseURLOnly(pairURL)
        )
        #expect(
            PairingClient.parse("mac.ts.net")
                == .baseURLOnly(pairURL)
        )
        #expect(
            PairingClient.parse("localhost:3000")
                == .baseURLOnly(try #require(URL(string: "http://localhost:3000")))
        )
        #expect(
            PairingClient.parse("127.0.0.1:4123")
                == .baseURLOnly(try #require(URL(string: "http://127.0.0.1:4123")))
        )
        #expect(PairingClient.parse("") == nil)
        #expect(PairingClient.parse("   ") == nil)
        #expect(PairingClient.parse("buddies://pair?code=missing-url") == nil)
    }

    // MARK: - PairingClient.exchangePairingCode

    @Test("exchangePairingCode captures Set-Cookie unleashd_auth from 302 Found")
    func exchangePairingCodeSuccess() async throws {
        let host = "pair-ok-\(UUID().uuidString.lowercased()).buddies.local"
        let baseURL = try #require(URL(string: "https://\(host)"))
        let capturedQuery = OSAllocatedUnfairLock<String?>(initialState: nil)

        let session = CoreMockURLProtocol.makeSession(host: host) { request in
            capturedQuery.withLock { $0 = request.url?.query }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 302,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "Location": "/",
                    "Set-Cookie": "unleashd_auth=my%2Bsecret%2Ftoken%3D; Path=/; HttpOnly; SameSite=Lax",
                ]
            )!
            return (response, Data())
        }
        defer {
            session.finishTasksAndInvalidate()
            CoreMockURLProtocol.unregister(host: host)
        }

        let result = try await PairingClient.exchangePairingCode(
            baseURL: baseURL,
            code: "one-time-code",
            session: session
        )
        #expect(capturedQuery.withLock { $0 } == "code=one-time-code")
        #expect(result.baseURL == baseURL)
        #expect(result.token == "my+secret/token=")
        #expect(result.cookieHeader == "unleashd_auth=my%2Bsecret%2Ftoken%3D")
    }

    @Test("exchangePairingCode maps pairing-expired, invalid-key, 401, and 503 responses")
    func exchangePairingCodeErrors() async throws {
        // pairing-expired
        do {
            let host = "pair-exp-\(UUID().uuidString.lowercased()).buddies.local"
            let baseURL = try #require(URL(string: "https://\(host)"))
            let session = CoreMockURLProtocol.makeSession(host: host) { request in
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 302,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Location": "/__auth/login?error=pairing-expired"]
                )!
                return (response, Data())
            }
            defer {
                session.finishTasksAndInvalidate()
                CoreMockURLProtocol.unregister(host: host)
            }
            await #expect(throws: PairingError.pairingExpired) {
                _ = try await PairingClient.exchangePairingCode(baseURL: baseURL, code: "used", session: session)
            }
        }

        // invalid-key
        do {
            let host = "pair-inv-\(UUID().uuidString.lowercased()).buddies.local"
            let baseURL = try #require(URL(string: "https://\(host)"))
            let session = CoreMockURLProtocol.makeSession(host: host) { request in
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 302,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Location": "/__auth/login?error=invalid-key"]
                )!
                return (response, Data())
            }
            defer {
                session.finishTasksAndInvalidate()
                CoreMockURLProtocol.unregister(host: host)
            }
            await #expect(throws: PairingError.unauthorized) {
                _ = try await PairingClient.exchangePairingCode(baseURL: baseURL, code: "bad", session: session)
            }
        }

        // 503 Service Unavailable
        do {
            let host = "pair-503-\(UUID().uuidString.lowercased()).buddies.local"
            let baseURL = try #require(URL(string: "https://\(host)"))
            let session = CoreMockURLProtocol.makeSession(host: host) { request in
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 503,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (response, Data(#"{"message":"Server starting up"}"#.utf8))
            }
            defer {
                session.finishTasksAndInvalidate()
                CoreMockURLProtocol.unregister(host: host)
            }
            await #expect(throws: PairingError.serverError(503, "Server starting up")) {
                _ = try await PairingClient.exchangePairingCode(baseURL: baseURL, code: "abc", session: session)
            }
        }
    }

    // MARK: - probeConnection

    @Test("probeConnection sends Bearer token and handles 200 vs 401")
    func probeConnectionBehavior() async throws {
        let host = "probe-\(UUID().uuidString.lowercased()).buddies.local"
        let baseURL = try #require(URL(string: "https://\(host)"))
        let authHeader = OSAllocatedUnfairLock<String?>(initialState: nil)
        let statusCode = OSAllocatedUnfairLock<Int>(initialState: 200)

        let session = CoreMockURLProtocol.makeSession(host: host) { request in
            authHeader.withLock { $0 = request.value(forHTTPHeaderField: "Authorization") }
            let code = statusCode.withLock { $0 }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: code,
                httpVersion: "HTTP/1.1",
                headerFields: nil
            )!
            return (response, Data("[]".utf8))
        }
        defer {
            session.finishTasksAndInvalidate()
            CoreMockURLProtocol.unregister(host: host)
        }

        let profile = ServerProfile(name: "Mac", baseURL: baseURL, token: "tok_abc")
        try await PairingClient.probeConnection(profile: profile, session: session)
        #expect(authHeader.withLock { $0 } == "Bearer tok_abc")

        statusCode.withLock { $0 = 401 }
        await #expect(throws: PairingError.unauthorized) {
            try await PairingClient.probeConnection(profile: profile, session: session)
        }
    }

    // MARK: - InMemoryCredentialStore & ServerProfile

    @Test("InMemoryCredentialStore supports CRUD, active profile persistence, and clearAll")
    func inMemoryCredentialStoreCRUD() throws {
        let store = InMemoryCredentialStore()
        #expect(try store.loadProfiles().isEmpty)
        #expect(try store.activeProfileId() == nil)

        let p1 = ServerProfile(
            name: "Studio",
            baseURL: try #require(URL(string: "https://studio.ts.net")),
            token: "secret-1"
        )
        let p2 = ServerProfile(
            name: "Local",
            baseURL: try #require(URL(string: "http://127.0.0.1:4123")),
            cookieHeader: "unleashd_auth=cookie-2"
        )
        #expect(p1.displayHost == "studio.ts.net")
        #expect(p2.displayHost == "127.0.0.1:4123")

        try store.saveProfiles([p1, p2])
        #expect(try store.loadProfiles() == [p1, p2])

        try store.setActiveProfileId(p2.id)
        #expect(try store.activeProfileId() == p2.id)

        try store.saveProfiles([p1])
        #expect(try store.loadProfiles() == [p1])

        try store.setActiveProfileId(nil)
        #expect(try store.activeProfileId() == nil)

        try store.setActiveProfileId(p1.id)
        try store.clearAll()
        #expect(try store.loadProfiles().isEmpty)
        #expect(try store.activeProfileId() == nil)
    }
}
