import BuddiesWire
import Foundation
import Testing

@Suite("EncodedRows, RowPatch & MessageBody")
struct EncodedRowsAndPatchTests {
    private var decoder: JSONDecoder { BuddiesDateCoding.makeDecoder() }
    private var encoder: JSONEncoder { BuddiesDateCoding.makeEncoder() }

    private func makeRow(
        id: String = "conv_1",
        provider: String = "claude",
        label: String = "Initial",
        activityAt: Double = 1_000,
        messageCount: Int = 2,
        run: RunState = .idle,
        done: Bool = false
    ) -> ConversationRow {
        ConversationRow(
            id: id,
            kind: .chat,
            provider: provider,
            cwd: "/repo",
            label: label,
            createdAt: 500,
            activityAt: activityAt,
            messageCount: messageCount,
            run: run,
            done: done
        )
    }

    private func makeConfigState(
        provider: String = "claude",
        revision: Int = 1
    ) -> ConversationConfigState {
        ConversationConfigState(
            config: ConversationConfig(provider: provider, model: .default, reasoning: .default),
            revision: revision,
            resolution: .resolved(
                catalogRevision: "rev1",
                value: ResolvedExecutionConfig(provider: provider, modelId: "model-1", reasoningEffort: "medium")
            )
        )
    }

    private func makeDetail(subAgents: [SubAgent] = []) -> ConversationDetail {
        ConversationDetail(
            id: "conv_1",
            sessionId: "sess_1",
            row: makeRow(),
            config: makeConfigState(),
            queue: [],
            subAgents: subAgents,
            latestTurn: TurnObservation(),
            latestAttempt: nil
        )
    }

    private func makeSubAgent(id: String, status: SubAgentStatus = .running, toolUses: Int = 1) -> SubAgent {
        SubAgent(
            id: id,
            description: "Worker \(id)",
            status: status,
            toolUses: toolUses,
            tokens: 100,
            startedAt: FlexibleTimestamp(Date(timeIntervalSince1970: 10))
        )
    }

    // MARK: - EncodedRows

    @Test("EncodedRows decodes interned cwds and buddies tables and defaults omitted fields")
    func decodeRowsInterningAndDefaults() throws {
        let json = """
        {
          "cwds": ["/repo/alpha", "/repo/beta"],
          "buddies": [["buddy_a", "ws_1"], ["buddy_b", "ws_2"]],
          "rows": [
            {
              "id": "r1",
              "kind": { "t": "chat" },
              "provider": "claude",
              "cwd": 0,
              "label": "Chat 1",
              "createdAt": 1000,
              "activityAt": 2000,
              "messageCount": 5
            },
            {
              "id": "r2",
              "kind": { "t": "buddy", "b": 1, "bg": true },
              "parent": "r1",
              "resumedFrom": "r0",
              "provider": "codex",
              "cwd": 1,
              "label": "Buddy Task",
              "createdAt": 3000,
              "activityAt": 4000,
              "messageCount": 12,
              "run": "streaming",
              "done": true
            },
            {
              "id": "r3",
              "kind": { "t": "buddy", "b": 0, "bg": false },
              "provider": "claude",
              "cwd": 0,
              "label": "Foreground Buddy",
              "createdAt": 5000,
              "activityAt": 5000,
              "messageCount": 1
            },
            {
              "id": "r4",
              "kind": { "t": "future_row_kind" },
              "provider": "claude",
              "cwd": 0,
              "label": "Future Row",
              "createdAt": 6000,
              "activityAt": 6000,
              "messageCount": 0
            }
          ]
        }
        """

        let encoded = try decoder.decode(EncodedRows.self, from: Data(json.utf8))
        let rows = try encoded.decodeRows()
        #expect(rows.count == 4)

        #expect(rows[0].cwd == "/repo/alpha")
        #expect(rows[0].parent == nil)
        #expect(rows[0].resumedFrom == nil)
        #expect(rows[0].run == .idle)
        #expect(rows[0].done == false)

        #expect(rows[1].kind == .buddy(buddyId: "buddy_b", workspaceId: "ws_2", visibility: .background))
        #expect(rows[1].cwd == "/repo/beta")
        #expect(rows[1].parent == "r1")
        #expect(rows[1].resumedFrom == "r0")
        #expect(rows[1].run == .streaming)
        #expect(rows[1].done == true)

        #expect(rows[2].kind == .buddy(buddyId: "buddy_a", workspaceId: "ws_1", visibility: .foreground))
        #expect(rows[3].kind == .unknown(t: "future_row_kind"))
    }

    @Test("WireRow omits default run and done on encode")
    func wireRowOmitsDefaults() throws {
        let row = WireRow(
            id: "r1",
            kind: .chat,
            provider: "claude",
            cwd: 0,
            label: "Defaulted",
            createdAt: 1,
            activityAt: 2,
            messageCount: 3,
            run: .idle,
            done: false
        )
        let data = try encoder.encode(row)
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        #expect(object?["run"] == nil)
        #expect(object?["done"] == nil)
    }

    @Test("EncodedRows throws on out-of-bounds cwd, buddy index, and short buddy entry")
    func decodeRowsErrors() {
        let badCwd = EncodedRows(
            cwds: ["/only-one"],
            buddies: [],
            rows: [WireRow(id: "r1", kind: .chat, provider: "claude", cwd: 2, label: "x", createdAt: 0, activityAt: 0, messageCount: 0)]
        )
        #expect(throws: EncodedRowsError.missingCwd(index: 2)) {
            _ = try badCwd.decodeRows()
        }

        let badBuddy = EncodedRows(
            cwds: ["/ok"],
            buddies: [["b1", "ws1"]],
            rows: [WireRow(id: "r2", kind: .buddy(b: 5, bg: false), provider: "claude", cwd: 0, label: "x", createdAt: 0, activityAt: 0, messageCount: 0)]
        )
        #expect(throws: EncodedRowsError.missingBuddy(index: 5)) {
            _ = try badBuddy.decodeRows()
        }

        let shortBuddy = EncodedRows(
            cwds: ["/ok"],
            buddies: [["b1"]],
            rows: [WireRow(id: "r3", kind: .buddy(b: 0, bg: false), provider: "claude", cwd: 0, label: "x", createdAt: 0, activityAt: 0, messageCount: 0)]
        )
        #expect(throws: EncodedRowsError.invalidBuddyEntry(index: 0, count: 1)) {
            _ = try shortBuddy.decodeRows()
        }
    }

    // MARK: - RowPatch.apply(to: ConversationRow)

    @Test("RowPatch applies supported mutations to ConversationRow and ignores detail-only/rewritten patches")
    func patchApplyToRow() {
        let base = makeRow(provider: "claude", label: "Old", activityAt: 100, messageCount: 1, run: .idle, done: false)

        #expect(RowPatch.run(.streaming).apply(to: base).run == .streaming)
        #expect(RowPatch.done(true).apply(to: base).done == true)
        #expect(RowPatch.label("New Title").apply(to: base).label == "New Title")

        let activityUpdated = RowPatch.activity(activityAt: 999, messageCount: 7).apply(to: base)
        #expect(activityUpdated.activityAt == 999)
        #expect(activityUpdated.messageCount == 7)

        let configUpdated = RowPatch.config(state: makeConfigState(provider: "codex", revision: 2), commandId: "cmd_1").apply(to: base)
        #expect(configUpdated.provider == "codex")

        // No-op patches leave the row untouched
        #expect(RowPatch.run(.idle).apply(to: base) == base)
        #expect(RowPatch.queue([]).apply(to: base) == base)
        #expect(RowPatch.session(sessionId: "s2").apply(to: base) == base)
        #expect(RowPatch.subAgent(makeSubAgent(id: "sa1")).apply(to: base) == base)
        #expect(RowPatch.turn(latestTurn: TurnObservation(observedModel: "m")).apply(to: base) == base)
        #expect(RowPatch.attempt(latestAttempt: nil).apply(to: base) == base)
        #expect(RowPatch.rewritten.apply(to: base) == base)
        #expect(RowPatch.unknown(t: "future").apply(to: base) == base)
    }

    // MARK: - RowPatch.apply(to: ConversationDetail)

    @Test("RowPatch updates config, queue, session, turn, attempt, and caps subAgents at SUBAGENT_LIMIT")
    func patchApplyToDetail() {
        #expect(SUBAGENT_LIMIT == 10)
        var detail = makeDetail()

        let newConfig = makeConfigState(provider: "codex", revision: 3)
        detail = RowPatch.config(state: newConfig, commandId: "cmd_2").apply(to: detail)
        #expect(detail.config == newConfig)

        let queued = [
            QueuedMessage(id: "q1", content: "Next", queuedAt: FlexibleTimestamp(Date(timeIntervalSince1970: 5)), status: .pending),
        ]
        detail = RowPatch.queue(queued).apply(to: detail)
        #expect(detail.queue == queued)

        detail = RowPatch.session(sessionId: "sess_updated").apply(to: detail)
        #expect(detail.sessionId == "sess_updated")

        let turn = TurnObservation(
            observedModel: "gpt-6.3",
            usage: ProviderTurnUsage(contextTokens: 1200, outputTokens: 300, observedAt: "2026-12-28T11:00:00Z")
        )
        detail = RowPatch.turn(latestTurn: turn).apply(to: detail)
        #expect(detail.latestTurn == turn)

        let attempt = TurnAttemptSnapshot(
            attemptId: "att_1",
            conversationId: "conv_1",
            originServerBootId: "boot_1",
            state: .running,
            createdAt: "2026-12-28T11:00:00Z",
            updatedAt: "2026-12-28T11:00:05Z"
        )
        detail = RowPatch.attempt(latestAttempt: attempt).apply(to: detail)
        #expect(detail.latestAttempt == attempt)
        detail = RowPatch.attempt(latestAttempt: nil).apply(to: detail)
        #expect(detail.latestAttempt == nil)

        // Append 12 unique sub-agents; only newest SUBAGENT_LIMIT (10) are kept
        for i in 1...12 {
            detail = RowPatch.subAgent(makeSubAgent(id: "sa_\(i)")).apply(to: detail)
        }
        #expect(detail.subAgents.count == SUBAGENT_LIMIT)
        #expect(detail.subAgents.first?.id == "sa_3")
        #expect(detail.subAgents.last?.id == "sa_12")

        // Updating an existing sub-agent modifies it in place without growing the array
        detail = RowPatch.subAgent(makeSubAgent(id: "sa_5", status: .completed, toolUses: 9)).apply(to: detail)
        #expect(detail.subAgents.count == SUBAGENT_LIMIT)
        let updatedAgent = detail.subAgents.first(where: { $0.id == "sa_5" })
        #expect(updatedAgent?.status == .completed)
        #expect(updatedAgent?.toolUses == 9)

        // Row-only and rewritten patches are no-ops on detail
        let before = detail
        #expect(RowPatch.run(.running).apply(to: detail) == before)
        #expect(RowPatch.done(true).apply(to: detail) == before)
        #expect(RowPatch.label("X").apply(to: detail) == before)
        #expect(RowPatch.activity(activityAt: 99, messageCount: 99).apply(to: detail) == before)
        #expect(RowPatch.rewritten.apply(to: detail) == before)
        #expect(RowPatch.unknown(t: "future").apply(to: detail) == before)
    }

    // MARK: - MessageBody & legacy content

    @Test("MessageBody.plainText projects only text parts in order")
    func messageBodyPlainText() {
        #expect(MessageBody.text("Simple reply").plainText == "Simple reply")

        let parts: [ContentPart] = [
            .text("Start "),
            .tool(name: "bash", input: .object(["cmd": .string("ls")]), displayText: "ls", status: "done"),
            .text("middle "),
            .expedition(id: "exp_1"),
            .swarmLaunch(command: "/swarm"),
            .unknown(kind: "chart_v2"),
            .text("end"),
        ]
        #expect(MessageBody.parts(parts).plainText == "Start middle end")
    }

    @Test("ConversationMessage decodes legacy content string and rejects missing body/content")
    func conversationMessageLegacyContent() throws {
        let legacyJSON = """
        {
          "role": "assistant",
          "content": "Legacy v3 message",
          "timestamp": 1798455916000
        }
        """
        let msg = try decoder.decode(ConversationMessage.self, from: Data(legacyJSON.utf8))
        #expect(msg.role == .assistant)
        #expect(msg.body == .text("Legacy v3 message"))
        #expect(msg.body.plainText == "Legacy v3 message")

        let missingJSON = """
        {
          "role": "user",
          "timestamp": 1798455916000
        }
        """
        #expect(throws: DecodingError.self) {
            _ = try decoder.decode(ConversationMessage.self, from: Data(missingJSON.utf8))
        }
    }
}
