import BuddiesCore
import BuddiesWire
import Foundation
import os
import Testing

@Suite("Expeditions Store & API Contract")
struct ExpeditionsStoreTests {
    // Fixtures copied directly from the Rust projection in `crates/unleashd-server/src/expedition.rs`
    // (`run_row`, `proposal_row`, and `scan` tests).
    private static let runningRunJSON = """
    {
      "id": "r1",
      "workspaceId": "ws_alpha",
      "workspaceName": "Alpha",
      "managerId": "b1",
      "managerName": "Lead",
      "at": 1798455900000,
      "updatedAt": 1798455990000,
      "repo": "/repos/alpha",
      "goal": "Ship native expeditions",
      "budget": { "usd": 3.0, "hours": 2.0 },
      "status": "running",
      "spend": 0.5,
      "reserved": 0,
      "steps": [
        { "key": "z-second", "hash": "h2", "who": "codex:x", "state": "running", "cost": 0, "attempt": 2 },
        { "key": "a-first", "hash": "h1", "who": "claude:y", "state": "passed", "cost": 0.25, "conversationId": "sess-1", "commit": "abc1234def" }
      ],
      "questions": [
        { "key": "go", "question": "Proceed to archive?", "kind": "confirm" }
      ],
      "versions": [1],
      "discussion": { "channelId": "ch_1", "rootId": "post_1" }
    }
    """

    private static let pausedRunJSON = """
    {
      "id": "r2",
      "workspaceId": "ws_beta",
      "workspaceName": "Beta",
      "managerId": "b2",
      "at": 1798455800000,
      "updatedAt": 1798455850000,
      "repo": "/repos/beta",
      "goal": "Audit billing ledger",
      "budget": { "usd": 5.0, "hours": 4.0 },
      "status": "paused",
      "reason": "paused by owner",
      "spend": 1.25,
      "reserved": 0,
      "steps": [
        { "key": "scan", "hash": "h3", "who": "claude:z", "state": "passed", "cost": 1.25 },
        { "key": "fix", "hash": "h4", "who": "codex:w", "state": "queued", "cost": 0 }
      ],
      "questions": [
        { "key": "note", "question": "Include legacy rows?", "kind": "text" }
      ],
      "versions": [1, 2]
    }
    """

    // Mirrors `proposal_row` in `crates/unleashd-server/src/expedition.rs`:
    // no `versions`, no `discussion`, no `reason`, includes `proposal`.
    private static let proposalJSON = """
    {
      "id": "exp_0a1b2c",
      "workspaceId": "ws_alpha",
      "workspaceName": "Alpha",
      "managerId": "b1",
      "at": 1798455950000,
      "updatedAt": 1798455950000,
      "repo": "/repos/alpha",
      "status": "proposed",
      "goal": "Refactor search index",
      "budget": { "usd": 2.0, "hours": 1.0 },
      "spend": 0,
      "reserved": 0,
      "steps": [],
      "questions": [],
      "proposal": {
        "hash": "sha256_plan_abc",
        "preview": {
          "goal": "Refactor search index",
          "leader": "buddy:b1",
          "repo": "/repos/alpha",
          "start": { "commit": "deadbeef123", "line": "main" },
          "budget": { "usd": 2.0, "hours": 1.0 },
          "costUsd": 0.45,
          "firstWave": [
            { "key": "design", "who": "claude:sonnet", "usd": 0.25 }
          ],
          "defaults": ["claude:sonnet"]
        }
      }
    }
    """

    private static let doneLocalJSON = """
    {
      "id": "r_local",
      "workspaceId": "local",
      "managerId": "",
      "at": 1798455100000,
      "updatedAt": 1798455200000,
      "repo": "/repos/alpha/worktree-1",
      "mainRepo": "/repos/alpha",
      "goal": "Local benchmark run",
      "budget": { "usd": 1.0, "hours": 1.0 },
      "status": "met",
      "spend": 0.35,
      "reserved": 0,
      "steps": [
        { "key": "bench", "who": "codex:luna", "state": "passed", "cost": 0.35 }
      ],
      "questions": [],
      "versions": [1]
    }
    """

    private static let listJSON = "[\(runningRunJSON),\(pausedRunJSON),\(proposalJSON),\(doneLocalJSON)]"

    private static func makeWorkspace(id: String, name: String, rootPath: String) -> WorkspaceRoster {
        WorkspaceRoster(
            id: id,
            name: name,
            rootPath: rootPath,
            createdAt: "2026-12-01T00:00:00Z",
            buddies: [],
            taskCounts: []
        )
    }

    // MARK: - Wire Decoding

    @Test("ExpeditionRow and ExpeditionView decode Rust run_row and proposal_row payloads")
    func decodeRealRustPayloads() throws {
        let decoder = JSONDecoder()

        let rows = try decoder.decode([ExpeditionRow].self, from: Data(Self.listJSON.utf8))
        #expect(rows.count == 4)

        let running = rows[0]
        #expect(running.id == "r1")
        #expect(running.status == .running)
        #expect(running.displayState == .waiting)
        #expect(running.steps.map(\.key) == ["z-second", "a-first"])
        #expect(running.steps[0].attempt == 2)
        #expect(running.steps[1].attempt == nil)
        #expect(running.steps[1].conversationId == "sess-1")
        #expect(running.questions.first?.kind == .confirm)
        #expect(running.discussion?.channelId == "ch_1")
        #expect(running.discussion?.rootId == "post_1")

        let paused = rows[1]
        #expect(paused.status == .paused)
        #expect(paused.displayState == .paused)
        #expect(paused.questions.count == 1)

        // Ensure ExpeditionView decodes a proposal without `versions`.
        let proposalView = try decoder.decode(ExpeditionView.self, from: Data(Self.proposalJSON.utf8))
        #expect(proposalView.id == "exp_0a1b2c")
        #expect(proposalView.status == .proposed)
        #expect(proposalView.displayState == .proposed)
        #expect(proposalView.versions.isEmpty)
        #expect(proposalView.proposal?.hash == "sha256_plan_abc")
        #expect(proposalView.proposal?.preview.firstWave.first?.key == "design")

        // Ensure ExpeditionView decodes a full run with `discussion`.
        let runView = try decoder.decode(ExpeditionView.self, from: Data(Self.runningRunJSON.utf8))
        #expect(runView.versions == [1])
        #expect(runView.discussion == ExpeditionDiscussion(channelId: "ch_1", rootId: "post_1"))
    }

    @Test("ExpeditionRow and ExpeditionView decode uncapped payloads without usd or costUsd")
    func decodeUncappedPayloads() throws {
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()

        let uncappedRunJSON = """
        {
          "id": "r_uncapped",
          "workspaceId": "ws_alpha",
          "managerId": "b1",
          "at": 1798455900000,
          "goal": "Time-only run",
          "budget": { "hours": 12.0 },
          "status": "running",
          "spend": 4.25,
          "reserved": 0,
          "steps": [],
          "questions": [],
          "versions": [1]
        }
        """
        let uncappedProposalJSON = """
        {
          "id": "exp_uncapped",
          "workspaceId": "ws_alpha",
          "managerId": "b1",
          "at": 1798455950000,
          "status": "proposed",
          "goal": "Time-only proposal",
          "budget": { "hours": 8.0 },
          "spend": 0,
          "reserved": 0,
          "steps": [],
          "questions": [],
          "proposal": {
            "hash": "sha256_uncapped",
            "preview": {
              "goal": "Time-only proposal",
              "leader": "buddy:b1",
              "repo": "/repos/alpha",
              "budget": { "hours": 8.0 },
              "firstWave": [
                { "key": "design", "who": "codex:gpt-6.3-astra" }
              ],
              "defaults": []
            }
          }
        }
        """

        let runRow = try decoder.decode(ExpeditionRow.self, from: Data(uncappedRunJSON.utf8))
        #expect(runRow.budget.usd == nil)
        #expect(runRow.budget.hours == 12.0)
        #expect(try decoder.decode(ExpeditionRow.self, from: encoder.encode(runRow)) == runRow)

        let proposalView = try decoder.decode(ExpeditionView.self, from: Data(uncappedProposalJSON.utf8))
        #expect(proposalView.budget.usd == nil)
        #expect(proposalView.proposal?.preview.budget.usd == nil)
        #expect(proposalView.proposal?.preview.costUsd == nil)
        #expect(proposalView.proposal?.preview.firstWave.first?.usd == nil)
        #expect(try decoder.decode(ExpeditionView.self, from: encoder.encode(proposalView)) == proposalView)
    }

    // MARK: - Store Filtering & Attribution

    @Test("ExpeditionsStore sorts by urgency, counts active/attention, and resolves local worktrees")
    @MainActor
    func storeFilteringAndAttribution() async throws {
        let host = "exp-store-\(UUID().uuidString.lowercased()).buddies.local"
        let baseURL = try #require(URL(string: "https://\(host)"))
        let session = CoreMockURLProtocol.makeSession(host: host) { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(Self.listJSON.utf8))
        }
        defer {
            session.finishTasksAndInvalidate()
            CoreMockURLProtocol.unregister(host: host)
        }

        let client = BuddiesHTTPClient(baseURL: baseURL, authToken: "tok", session: session)
        let store = ExpeditionsStore()
        store.attach(httpClient: client)

        let alpha = Self.makeWorkspace(id: "ws_alpha", name: "Alpha", rootPath: "/repos/alpha")
        let beta = Self.makeWorkspace(id: "ws_beta", name: "Beta", rootPath: "/repos/beta")
        await store.refreshAll(workspaces: [alpha, beta])

        // Urgency order: waiting (r1) -> proposed (exp_0a1b2c) -> paused (r2) -> done (r_local)
        #expect(store.allExpeditions.map(\.id) == ["r1", "exp_0a1b2c", "r2", "r_local"])
        #expect(store.runningExpeditions.map(\.id) == ["r1"])
        #expect(store.activeCount == 3)
        #expect(store.needsAttentionCount == 2)

        // Standalone local run with mainRepo `/repos/alpha` is attributed to ws_alpha.
        #expect(store.expeditions(for: "ws_alpha").map(\.id) == ["r1", "exp_0a1b2c", "r_local"])
        #expect(store.expeditions(for: "ws_beta").map(\.id) == ["r2"])
        #expect(store.lastError == nil)

        // Progress helper counts non-queued steps as completed.
        let progress = ExpeditionsStore.stepProgress(for: store.allExpeditions[0].steps)
        #expect(progress.completed == 1)
        #expect(progress.running == 1)
        #expect(progress.failed == 0)
        #expect(progress.total == 2)
    }

    // MARK: - HTTP Requests: Filter, Approve, Decline, Answer

    @Test("HTTP client encodes approve hash, decline reason, and typed answer payloads")
    func httpMutationRequestShapes() async throws {
        let host = "exp-http-\(UUID().uuidString.lowercased()).buddies.local"
        let baseURL = try #require(URL(string: "https://\(host)"))
        let recorded = OSAllocatedUnfairLock<[(method: String, path: String, body: String)]>(initialState: [])

        let declinedJSON = Self.proposalJSON.replacingOccurrences(of: #""status": "proposed""#, with: #""status": "declined""#)
        let approvedJSON = Self.runningRunJSON.replacingOccurrences(of: #""id": "r1""#, with: #""id": "exp_0a1b2c""#)

        let session = CoreMockURLProtocol.makeSession(host: host) { request in
            let bodyData = CoreMockURLProtocol.readBodyData(from: request)
            let bodyString = String(data: bodyData, encoding: .utf8) ?? ""
            let path = request.url!.path
            recorded.withLock { $0.append((request.httpMethod ?? "", path, bodyString)) }

            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            switch (request.httpMethod, path) {
            case ("GET", "/api/expeditions"):
                return (response, Data(Self.listJSON.utf8))
            case ("GET", "/api/expeditions/exp_0a1b2c"):
                return (response, Data(Self.proposalJSON.utf8))
            case ("POST", "/api/expeditions/exp_0a1b2c/approve"):
                return (response, Data(approvedJSON.utf8))
            case ("POST", "/api/expeditions/exp_0a1b2c/decline"):
                return (response, Data(declinedJSON.utf8))
            case ("POST", "/api/expeditions/r1/answer"):
                return (response, Data(#"{"id":"r1","running":true,"pid":4242}"#.utf8))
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

        let betaOnly = try await client.listExpeditions(workspaceId: "ws_beta")
        #expect(betaOnly.map(\.id) == ["r2"])

        let proposal = try await client.getExpedition(id: "exp_0a1b2c")
        #expect(proposal.proposal?.hash == "sha256_plan_abc")

        let approved = try await client.approveExpedition(id: "exp_0a1b2c", hash: "sha256_plan_abc")
        #expect(approved.status == .running)

        let declined = try await client.declineExpedition(id: "exp_0a1b2c", reason: "Not now")
        #expect(declined.status == .declined)

        let responses = try await client.answerExpedition(
            id: "r1",
            answers: [
                "go": .confirm(true),
                "note": .text("ship it"),
            ]
        )
        #expect(responses.count == 2)
        #expect(responses[0].running == true)
        #expect(responses[0].pid == 4242)

        let calls = recorded.withLock { $0 }
        #expect(calls.count == 6)

        // Verify approve body contains exact hash.
        let approveObj = try #require(
            JSONSerialization.jsonObject(with: Data(calls[2].body.utf8)) as? [String: Any]
        )
        #expect(approveObj["hash"] as? String == "sha256_plan_abc")

        // Verify decline body contains optional reason.
        let declineObj = try #require(
            JSONSerialization.jsonObject(with: Data(calls[3].body.utf8)) as? [String: Any]
        )
        #expect(declineObj["reason"] as? String == "Not now")

        // Verify answer payloads preserve bool vs string JSON types (sorted keys: "go", then "note").
        let goObj = try #require(
            JSONSerialization.jsonObject(with: Data(calls[4].body.utf8)) as? [String: Any]
        )
        #expect(goObj["key"] as? String == "go")
        #expect(goObj["value"] as? Bool == true)

        let noteObj = try #require(
            JSONSerialization.jsonObject(with: Data(calls[5].body.utf8)) as? [String: Any]
        )
        #expect(noteObj["key"] as? String == "note")
        #expect(noteObj["value"] as? String == "ship it")
    }
}
