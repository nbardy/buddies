import BuddiesCore
import BuddiesWire
import Foundation
import Testing

@Suite("BuddyDetail Wave 2 wire models & 3-way merge")
struct BuddyDetailWave2Tests {
    @Test("BuddyRunRecord decodes full payload and adapts Run")
    func runRecordDecodeAndAdapt() throws {
        let json = """
        {
          "id": "run_abc123",
          "status": "running",
          "purpose": "Investigate build failure",
          "taskId": "task_1",
          "taskTitle": "Fix CI",
          "conversationId": "conv_9",
          "startedAt": "2026-12-29T08:00:00Z",
          "endedAt": null,
          "errorCode": null,
          "model": "claude-sonnet-4"
        }
        """.data(using: .utf8)!

        let record = try JSONDecoder().decode(BuddyRunRecord.self, from: json)
        #expect(record.id == "run_abc123")
        #expect(record.status == .running)
        #expect(record.purpose == "Investigate build failure")
        #expect(record.taskId == "task_1")
        #expect(record.taskTitle == "Fix CI")
        #expect(record.conversationId == "conv_9")
        #expect(record.model == "claude-sonnet-4")
        #expect(record.isCancellable == true)
        #expect(record.displayTitle == "Fix CI")

        let encoded = try JSONEncoder().encode(record)
        let roundTrip = try JSONDecoder().decode(BuddyRunRecord.self, from: encoded)
        #expect(roundTrip == record)

        let rawRun = Run(
            id: "run_xyz",
            inputKey: "k",
            attempt: 1,
            input: .chat(turnId: "turn_1"),
            buddyId: "b_1",
            workspaceId: "ws_1",
            conversationId: "conv_2",
            taskId: "task_2",
            status: .failed,
            errorCode: "timeout",
            error: "Timed out",
            readyAt: "2026-12-29T07:00:00Z",
            createdAt: "2026-12-29T07:00:00Z",
            admission: .owner
        )
        let adapted = BuddyRunRecord(run: rawRun, taskTitle: "Audit")
        #expect(adapted.id == "run_xyz")
        #expect(adapted.status == .failed)
        #expect(adapted.isCancellable == false)
        #expect(adapted.taskTitle == "Audit")
        #expect(adapted.errorCode == "timeout")
    }

    @Test("BuddyScheduleRecord & BuddyScheduleInput round-trip and omit nil taskId")
    func scheduleModels() throws {
        let json = """
        {
          "id": "sched_1",
          "name": "Daily standup",
          "cron": "0 9 * * 1-5",
          "timezone": "America/New_York",
          "prompt": "Summarize open tasks.",
          "enabled": true,
          "lastRunAt": "2026-12-28T14:00:00Z",
          "nextRunAt": "2026-12-29T14:00:00Z"
        }
        """.data(using: .utf8)!

        let record = try JSONDecoder().decode(BuddyScheduleRecord.self, from: json)
        #expect(record.id == "sched_1")
        #expect(record.name == "Daily standup")
        #expect(record.cron == "0 9 * * 1-5")
        #expect(record.timezone == "America/New_York")
        #expect(record.enabled == true)
        #expect(record.lastRunAt == "2026-12-28T14:00:00Z")
        #expect(record.nextRunAt == "2026-12-29T14:00:00Z")

        let input = BuddyScheduleInput(
            name: "Weekly sync",
            cron: "0 10 * * 1",
            timezone: "UTC",
            prompt: "Post weekly summary",
            enabled: false,
            key: "sched-key-1"
        )
        let data = try JSONEncoder().encode(input)
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        #expect(object?["name"] as? String == "Weekly sync")
        #expect(object?["cron"] as? String == "0 10 * * 1")
        #expect(object?["timezone"] as? String == "UTC")
        #expect(object?["enabled"] as? Bool == false)
        #expect(object?["key"] as? String == "sched-key-1")
        #expect(object?.keys.contains("taskId") == false)
    }

    @Test("BuddyMemoryDoc decodes server Doc shape and computes caps")
    func memoryDocDecode() throws {
        let workingJSON = """
        {
          "id": "doc_w1",
          "buddyId": "b_1",
          "workspaceId": "ws_1",
          "scope": { "kind": "buddy" },
          "kind": "working",
          "name": "",
          "revision": 7,
          "content": "- Active item one",
          "updatedAt": "2026-12-29T08:15:00Z"
        }
        """.data(using: .utf8)!

        let doc = try JSONDecoder().decode(Doc.self, from: workingJSON)
        let mem = BuddyMemoryDoc(doc: doc)
        #expect(mem.id == "doc_w1")
        #expect(mem.kind == .working)
        #expect(mem.slug == "working")
        #expect(mem.title == "Working memory")
        #expect(mem.maxChars == 2_000)
        #expect(mem.revision == 7)
        #expect(mem.isOverCap == false)

        let direct = try JSONDecoder().decode(BuddyMemoryDoc.self, from: workingJSON)
        #expect(direct.maxChars == 2_000)
        #expect(direct.slug == "working")

        let longTerm = BuddyMemoryDoc.empty(kind: .longTerm)
        #expect(longTerm.maxChars == 4_000)
        #expect(longTerm.revision == 0)

        let overCap = BuddyMemoryDoc(
            id: "d",
            kind: .working,
            content: String(repeating: "a", count: 2_001),
            revision: 1
        )
        #expect(overCap.isOverCap == true)
    }

    @Test("BuddyDocConflict decodes 409 server error and round-trips merge data")
    func docConflictDecode() throws {
        let errorJSON = """
        {
          "code": "revision_conflict",
          "error": "expected revision 3, got 4"
        }
        """.data(using: .utf8)!

        let conflict = try JSONDecoder().decode(BuddyDocConflict.self, from: errorJSON)
        #expect(conflict.code == "revision_conflict")
        #expect(conflict.message == "expected revision 3, got 4")

        let rich = BuddyDocConflict(
            code: "revision_conflict",
            message: "Conflict",
            docKind: .soul,
            baseRevision: 3,
            baseContent: "line 1\nline 2",
            myContent: "line 1\nmine",
            serverRevision: 4,
            serverContent: "line 1\nserver"
        )
        let encoded = try JSONEncoder().encode(rich)
        let decoded = try JSONDecoder().decode(BuddyDocConflict.self, from: encoded)
        #expect(decoded == rich)
    }

    @Test("BuddyPatchRequest omits unchanged fields and encodes explicit nulls for clear")
    func patchRequestTriStateEncoding() throws {
        let buddy = Buddy(
            id: "b_1",
            workspaceId: "ws_1",
            slug: "atlas",
            name: "Atlas",
            role: "Engineer",
            status: .active,
            managerId: "b_mgr",
            provider: "claude",
            model: "claude-sonnet-4",
            reasoningEffort: "high",
            maxActiveRuns: 2,
            createdAt: "2026-12-01T00:00:00Z",
            modelExact: true
        )

        let patch = BuddyPatchRequest.diff(
            from: buddy,
            name: "Atlas Prime",
            role: "Engineer",
            managerId: "",
            provider: "claude",
            model: "",
            modelExact: false,
            reasoningEffort: "high",
            maxActiveRuns: 4,
            key: "patch-1"
        )

        #expect(patch.hasChanges == true)
        let data = try JSONEncoder().encode(patch)
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        #expect(obj?["name"] as? String == "Atlas Prime")
        #expect(obj?["maxActiveRuns"] as? Int == 4)
        #expect(obj?["modelExact"] as? Bool == false)
        #expect(obj?["key"] as? String == "patch-1")
        // Unchanged fields must be omitted
        #expect(obj?.keys.contains("role") == false)
        #expect(obj?.keys.contains("provider") == false)
        #expect(obj?.keys.contains("reasoningEffort") == false)
        // Cleared fields must encode as explicit JSON null
        #expect(obj?.keys.contains("managerId") == true)
        #expect(obj?["managerId"] is NSNull)
        #expect(obj?.keys.contains("model") == true)
        #expect(obj?["model"] is NSNull)
    }

    @Test("BuddyDocThreeWayMerge combines disjoint edits and flags overlapping edits")
    func threeWayMerge() {
        let base = "alpha\nbeta\ngamma\ndelta"
        let mine = "ALPHA\nbeta\ngamma\ndelta"
        let server = "alpha\nbeta\ngamma\nDELTA"

        let disjoint = BuddyDocThreeWayMerge.merge(original: base, mine: mine, server: server)
        let resolvedDisjoint = BuddyDocThreeWayMerge.resolve(blocks: disjoint, resolutions: [:])
        #expect(resolvedDisjoint == "ALPHA\nbeta\ngamma\nDELTA")

        let overlapMine = "alpha\nMINE\ngamma\ndelta"
        let overlapServer = "alpha\nSERVER\ngamma\ndelta"
        let overlapping = BuddyDocThreeWayMerge.merge(original: base, mine: overlapMine, server: overlapServer)
        let conflicts = overlapping.compactMap { block -> (Int, [String], [String])? in
            if case let .conflict(id, _, m, s) = block { return (id, m, s) }
            return nil
        }
        #expect(conflicts.count == 1)
        #expect(conflicts[0].1 == ["MINE"])
        #expect(conflicts[0].2 == ["SERVER"])
        #expect(BuddyDocThreeWayMerge.resolve(blocks: overlapping, resolutions: [:]) == nil)

        let manual = BuddyDocThreeWayMerge.resolve(blocks: overlapping, resolutions: [conflicts[0].0: ["BOTH"]])
        #expect(manual == "alpha\nBOTH\ngamma\ndelta")
    }
}
