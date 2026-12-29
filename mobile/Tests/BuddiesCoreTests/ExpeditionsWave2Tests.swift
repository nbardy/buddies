import BuddiesCore
import BuddiesWire
import Foundation
import os
import Testing

@Suite("Expeditions Wave 2 — Chat & Polling")
struct ExpeditionsWave2Tests {
    private static let baseRunFields = """
      "id": "exp_chat_1",
      "workspaceId": "ws_alpha",
      "workspaceName": "Alpha",
      "managerId": "b_lead",
      "managerName": "Lead",
      "at": 1798455900000,
      "updatedAt": 1798455990000,
      "repo": "/repos/alpha",
      "goal": "Ship native expedition chat",
      "budget": { "usd": 4.0, "hours": 2.0 },
      "status": "running",
      "spend": 0.75,
      "reserved": 0,
      "steps": [
        { "key": "wire", "who": "codex:x", "state": "passed", "cost": 0.25, "conversationId": "conv_1" }
      ],
      "questions": [],
      "versions": [1]
    """

    private static let chatJSON = """
    { "channelId": "dm_owner_lead", "rootId": "post_root_1", "buddyId": "b_lead" }
    """

    // MARK: - Wire Models

    @Test("ExpeditionChatRef round-trips through Codable")
    func chatRefCodableRoundTrip() throws {
        let original = ExpeditionChatRef(
            channelId: "dm_owner_lead",
            rootId: "post_root_1",
            buddyId: "b_lead"
        )
        let encoded = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(ExpeditionChatRef.self, from: encoded)
        #expect(decoded == original)
        #expect(Set([original, decoded]).count == 1)
    }

    @Test("ExpeditionView and ExpeditionRow decode with and without chat")
    func decodeWithAndWithoutChat() throws {
        let decoder = JSONDecoder()

        let withoutChatJSON = Data("{\(Self.baseRunFields)}".utf8)
        let rowWithout = try decoder.decode(ExpeditionRow.self, from: withoutChatJSON)
        let viewWithout = try decoder.decode(ExpeditionView.self, from: withoutChatJSON)
        #expect(rowWithout.chat == nil)
        #expect(viewWithout.chat == nil)

        let withChatJSON = Data("{\(Self.baseRunFields), \"chat\": \(Self.chatJSON)}".utf8)
        let rowWith = try decoder.decode(ExpeditionRow.self, from: withChatJSON)
        let viewWith = try decoder.decode(ExpeditionView.self, from: withChatJSON)
        let expected = ExpeditionChatRef(
            channelId: "dm_owner_lead",
            rootId: "post_root_1",
            buddyId: "b_lead"
        )
        #expect(rowWith.chat == expected)
        #expect(viewWith.chat == expected)
    }

    // MARK: - Polling Interval Helper

    @Test("ExpeditionsStore.detailPollInterval uses 3s for active and 10s for terminal statuses")
    func detailPollIntervals() {
        #expect(ExpeditionsStore.detailPollInterval(for: .running) == .seconds(3))
        #expect(ExpeditionsStore.detailPollInterval(for: .proposed) == .seconds(3))
        #expect(ExpeditionsStore.detailPollInterval(for: .paused) == .seconds(3))
        #expect(ExpeditionsStore.detailPollInterval(for: .held) == .seconds(3))
        #expect(ExpeditionsStore.detailPollInterval(for: .unknown("future_state")) == .seconds(3))

        #expect(ExpeditionsStore.detailPollInterval(for: .met) == .seconds(10))
        #expect(ExpeditionsStore.detailPollInterval(for: .stopped) == .seconds(10))
        #expect(ExpeditionsStore.detailPollInterval(for: .declined) == .seconds(10))
    }

    // MARK: - HTTP & Store openChat

    @Test("openExpeditionChat sends empty JSON or buddyId and store caches result")
    @MainActor
    func openChatRequestAndCaching() async throws {
        let host = "exp-chat-\(UUID().uuidString.lowercased()).buddies.local"
        let baseURL = try #require(URL(string: "https://\(host)"))
        let recorded = OSAllocatedUnfairLock<[(method: String, path: String, body: String)]>(initialState: [])

        let listJSON = "[{\(Self.baseRunFields)}]"
        let detailJSON = "{\(Self.baseRunFields)}"

        let session = CoreMockURLProtocol.makeSession(host: host) { request in
            let bodyData = CoreMockURLProtocol.readBodyData(from: request)
            let bodyString = String(data: bodyData, encoding: .utf8) ?? ""
            let path = request.url!.path
            recorded.withLock { $0.append((request.httpMethod ?? "", path, bodyString)) }

            let ok = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            switch (request.httpMethod, path) {
            case ("GET", "/api/expeditions"):
                return (ok, Data(listJSON.utf8))
            case ("GET", "/api/expeditions/exp_chat_1"):
                return (ok, Data(detailJSON.utf8))
            case ("POST", "/api/expeditions/exp_chat_1/chat"):
                return (ok, Data(Self.chatJSON.utf8))
            case ("POST", "/api/expeditions/exp_missing/chat"):
                let bad = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 400,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (bad, Data(#"{"error":"this run has no manager Buddy"}"#.utf8))
            default:
                let notFound = HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (notFound, Data())
            }
        }
        defer {
            session.finishTasksAndInvalidate()
            CoreMockURLProtocol.unregister(host: host)
        }

        let client = BuddiesHTTPClient(baseURL: baseURL, authToken: "tok", session: session)
        let store = ExpeditionsStore()
        store.attach(httpClient: client)

        await store.refreshAll()
        await store.loadDetail(id: "exp_chat_1")
        #expect(store.detailById["exp_chat_1"]?.chat == nil)
        #expect(store.allExpeditions.first?.chat == nil)

        // Managed run: empty body `{}`.
        let opened = await store.openChat(id: "exp_chat_1")
        let expected = ExpeditionChatRef(
            channelId: "dm_owner_lead",
            rootId: "post_root_1",
            buddyId: "b_lead"
        )
        #expect(opened == expected)
        #expect(store.detailById["exp_chat_1"]?.chat == expected)
        #expect(store.allExpeditions.first?.chat == expected)
        #expect(store.actionError == nil)

        // Explicit buddyId body for CLI runs.
        _ = try await client.openExpeditionChat(id: "exp_chat_1", buddyId: "b_cli")

        // Failure records actionError and returns nil.
        let failed = await store.openChat(id: "exp_missing")
        #expect(failed == nil)
        #expect(store.actionError != nil)

        let calls = recorded.withLock { $0 }
        let chatCalls = calls.filter { $0.method == "POST" && $0.path.hasSuffix("/chat") }
        #expect(chatCalls.count == 3)

        let firstBody = try #require(
            JSONSerialization.jsonObject(with: Data(chatCalls[0].body.utf8)) as? [String: Any]
        )
        #expect(firstBody.isEmpty)

        let secondBody = try #require(
            JSONSerialization.jsonObject(with: Data(chatCalls[1].body.utf8)) as? [String: Any]
        )
        #expect(secondBody["buddyId"] as? String == "b_cli")
    }
}
