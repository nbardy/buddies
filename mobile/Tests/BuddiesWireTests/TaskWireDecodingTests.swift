import BuddiesWire
import Foundation
import Testing

@Suite("Task Wire Decoding & Status Forward Compatibility")
struct TaskWireDecodingTests {
    private var decoder: JSONDecoder { BuddiesDateCoding.makeDecoder() }
    private var encoder: JSONEncoder { BuddiesDateCoding.makeEncoder() }

    private func decode<T: Decodable>(_ type: T.Type, json: String) throws -> T {
        try decoder.decode(type, from: Data(json.utf8))
    }

    private func roundTrip<T: Codable & Equatable>(_ value: T) throws -> T {
        let data = try encoder.encode(value)
        return try decoder.decode(T.self, from: data)
    }

    @Test("TaskDetailResponse decodes Rust server JSON shape including children, comments, and runs")
    func taskDetailResponseMatchesRustShape() throws {
        // Mirrors crates/unleashd-server/src/buddies_routes.rs `TaskDetailResponse`
        // (flattened `TaskDetail` + `runs`) and crates/unleashd-buddies/src/types.rs.
        let json = """
        {
          "task": {
            "id": "task_01a2c047-ec6f-7186-baa0-631df20d135c",
            "workspaceId": "project_26fce156",
            "ownerId": "buddy_e87e3e91",
            "parentId": "task_parent_01",
            "title": "Native task detail screen",
            "doneCriteria": "Task chips open a native view with comments, progress, and runs.",
            "status": "in_progress",
            "paused": false,
            "epoch": 3,
            "nextAction": "Wire taskDetailPresenter into ChannelFeedView and ThreadView.",
            "blockedReason": null,
            "evidence": ["commit:5f89208"],
            "position": 2,
            "pin": 1,
            "revision": 7,
            "createdAt": "2026-12-28T10:00:00Z",
            "updatedAt": "2026-12-29T06:30:15.250Z"
          },
          "channel": {
            "id": "ch_task_01a2c047",
            "workspaceId": "project_26fce156",
            "kind": { "type": "task", "taskId": "task_01a2c047-ec6f-7186-baa0-631df20d135c" },
            "createdBy": { "kind": "owner" },
            "createdAt": "2026-12-28T10:00:01Z"
          },
          "children": [
            {
              "id": "task_child_done",
              "workspaceId": "project_26fce156",
              "ownerId": "buddy_e87e3e91",
              "parentId": "task_01a2c047-ec6f-7186-baa0-631df20d135c",
              "title": "Add wire decoding test",
              "doneCriteria": "Swift test passes.",
              "status": "done",
              "paused": false,
              "epoch": 1,
              "evidence": [],
              "position": 0,
              "pin": 0,
              "revision": 2,
              "createdAt": "2026-12-28T11:00:00Z",
              "updatedAt": "2026-12-29T05:00:00Z"
            },
            {
              "id": "task_child_unknown",
              "workspaceId": "project_26fce156",
              "ownerId": "buddy_e87e3e91",
              "parentId": "task_01a2c047-ec6f-7186-baa0-631df20d135c",
              "title": "Future server status check",
              "doneCriteria": "Unknown status decodes without failing.",
              "status": "awaiting_owner",
              "paused": true,
              "epoch": 1,
              "blockedReason": "Waiting on design review",
              "evidence": [],
              "position": 1,
              "pin": 0,
              "revision": 1,
              "createdAt": "2026-12-28T12:00:00Z",
              "updatedAt": "2026-12-29T05:30:00Z"
            }
          ],
          "comments": [
            {
              "id": "post_01",
              "channelId": "ch_task_01a2c047",
              "author": { "kind": "owner" },
              "taskId": "task_01a2c047-ec6f-7186-baa0-631df20d135c",
              "body": "Keep TaskFilter deferred to the ChannelFeedView lane.",
              "evidence": [],
              "request": { "state": "none" },
              "createdAt": "2026-12-29T06:00:00Z",
              "ord": "019a0000-0000-7000-8000-000000000001",
              "broadcast": false
            }
          ],
          "runs": [
            {
              "id": "run_01",
              "inputKey": "post:post_01:buddy_e87e3e91",
              "attempt": 1,
              "input": { "kind": "post", "postId": "post_01" },
              "buddyId": "buddy_e87e3e91",
              "workspaceId": "project_26fce156",
              "conversationId": "conv_123",
              "taskId": "task_01a2c047-ec6f-7186-baa0-631df20d135c",
              "taskEpoch": 3,
              "status": "running",
              "readyAt": "2026-12-29T06:00:01Z",
              "createdAt": "2026-12-29T06:00:01Z",
              "startedAt": "2026-12-29T06:00:02Z",
              "admission": "owner"
            },
            {
              "id": "run_02",
              "inputKey": "message:post_02:buddy_e87e3e91",
              "attempt": 2,
              "input": { "kind": "message", "postId": "post_02", "to": "worker" },
              "buddyId": "buddy_e87e3e91",
              "workspaceId": "project_26fce156",
              "status": "failed",
              "errorCode": "lease_expired",
              "error": "Holder died mid-run",
              "readyAt": "2026-12-29T04:00:00Z",
              "createdAt": "2026-12-29T04:00:00Z",
              "endedAt": "2026-12-29T04:05:00Z",
              "admission": "capped"
            },
            {
              "id": "run_03",
              "inputKey": "chat:turn_01",
              "attempt": 1,
              "input": { "kind": "chat", "turnId": "turn_01" },
              "buddyId": "buddy_e87e3e91",
              "workspaceId": "project_26fce156",
              "status": "cancel_requested",
              "readyAt": "2026-12-29T03:00:00Z",
              "createdAt": "2026-12-29T03:00:00Z",
              "admission": "owner"
            }
          ]
        }
        """

        let response = try decode(TaskDetailResponse.self, json: json)
        #expect(response.task.id == "task_01a2c047-ec6f-7186-baa0-631df20d135c")
        #expect(response.task.parentId == "task_parent_01")
        #expect(response.task.status == .inProgress)
        #expect(response.task.paused == false)
        #expect(response.task.revision == 7)
        #expect(response.task.pin == 1)
        #expect(response.task.evidence == ["commit:5f89208"])
        #expect(response.task.updatedDate != nil)

        #expect(response.channel.id == "ch_task_01a2c047")
        #expect(response.channel.kind == .task(taskId: "task_01a2c047-ec6f-7186-baa0-631df20d135c"))

        #expect(response.children.count == 2)
        #expect(response.children[0].status == .done)
        #expect(response.children[1].status == .unknown("awaiting_owner"))
        #expect(response.children[1].paused == true)

        #expect(response.comments.count == 1)
        #expect(response.comments[0].author == .owner)

        #expect(response.runs.count == 3)
        #expect(response.runs[0].status == .running)
        #expect(response.runs[0].input == .post(postId: "post_01"))
        #expect(response.runs[0].conversationId == "conv_123")
        #expect(response.runs[1].status == .failed)
        #expect(response.runs[1].input == .message(postId: "post_02", to: .worker))
        #expect(response.runs[1].errorCode == "lease_expired")
        #expect(response.runs[1].admission == .capped)
        #expect(response.runs[2].status == .cancelRequested)
        #expect(response.runs[2].input == .chat(turnId: "turn_01"))

        #expect(try roundTrip(response) == response)
    }

    @Test("All TaskStatus variants including unknown decode and round-trip")
    func taskStatusRoundTrip() throws {
        let cases: [(String, TaskStatus)] = [
            (#""open""#, .open),
            (#""in_progress""#, .inProgress),
            (#""blocked""#, .blocked),
            (#""review""#, .review),
            (#""done""#, .done),
            (#""cancelled""#, .cancelled),
            (#""paused_by_owner""#, .unknown("paused_by_owner")),
        ]
        for (raw, expected) in cases {
            let decoded = try decode(TaskStatus.self, json: raw)
            #expect(decoded == expected)
            #expect(try roundTrip(decoded) == expected)
        }
    }
}
