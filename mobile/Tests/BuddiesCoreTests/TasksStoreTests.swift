@testable import BuddiesCore
import BuddiesWire
import Foundation
import os
import Testing

@Suite("Tasks HTTP Extension & TasksStore")
@MainActor
struct TasksStoreTests {
    private func makeTaskJSON(
        id: String = "task_1",
        parentId: String? = nil,
        status: String = "in_progress",
        paused: Bool = false,
        revision: Int = 2,
        nextAction: String? = "Ship W4",
        blockedReason: String? = nil
    ) -> String {
        let parent = parentId.map { #""\#($0)""# } ?? "null"
        let next = nextAction.map { #""\#($0)""# } ?? "null"
        let blocked = blockedReason.map { #""\#($0)""# } ?? "null"
        return """
        {
          "id": "\(id)",
          "workspaceId": "ws_1",
          "ownerId": "buddy_1",
          "parentId": \(parent),
          "title": "Task \(id)",
          "doneCriteria": "Done when tests pass",
          "status": "\(status)",
          "paused": \(paused),
          "epoch": 1,
          "nextAction": \(next),
          "blockedReason": \(blocked),
          "evidence": [],
          "position": 0,
          "pin": 0,
          "revision": \(revision),
          "createdAt": "2026-12-29T00:00:00Z",
          "updatedAt": "2026-12-29T01:00:00Z"
        }
        """
    }

    private func makeDetailJSON(taskId: String = "task_1", runStatus: String = "running") -> String {
        """
        {
          "task": \(makeTaskJSON(id: taskId)),
          "channel": {
            "id": "ch_task_1",
            "workspaceId": "ws_1",
            "kind": { "type": "task", "taskId": "\(taskId)" },
            "createdBy": { "kind": "owner" },
            "createdAt": "2026-12-29T00:00:00Z"
          },
          "children": [],
          "comments": [],
          "runs": [
            {
              "id": "run_1",
              "inputKey": "post:p1:buddy_1",
              "attempt": 1,
              "input": { "kind": "post", "postId": "p1" },
              "buddyId": "buddy_1",
              "workspaceId": "ws_1",
              "conversationId": "conv_1",
              "taskId": "\(taskId)",
              "status": "\(runStatus)",
              "readyAt": "2026-12-29T00:00:00Z",
              "createdAt": "2026-12-29T00:00:00Z",
              "admission": "owner"
            }
          ]
        }
        """
    }

    @Test("TaskChangesPayload encodes only changed fields and tri-state parentId")
    func changesPayloadEncoding() throws {
        let encoder = BuddiesDateCoding.makeEncoder()

        let partial = TaskChangesPayload(status: .blocked, blockedReason: "Waiting")
        let partialObj = try #require(
            try JSONSerialization.jsonObject(with: encoder.encode(partial)) as? [String: Any]
        )
        #expect(Set(partialObj.keys) == ["status", "blockedReason"])
        #expect(partialObj["status"] as? String == "blocked")
        #expect(partialObj["blockedReason"] as? String == "Waiting")

        let promote = TaskChangesPayload(parentId: .top)
        let promoteObj = try #require(
            try JSONSerialization.jsonObject(with: encoder.encode(promote)) as? [String: Any]
        )
        #expect(Set(promoteObj.keys) == ["parentId"])
        #expect(promoteObj["parentId"] is NSNull)
    }

    @Test("TasksStore loads detail, surfaces errors without fallback, and updates task + run")
    func storeLifecycleAndErrors() async throws {
        let host = "tasks-store-\(UUID().uuidString.lowercased()).buddies.local"
        let baseURL = try #require(URL(string: "https://\(host)"))
        let shouldFail = OSAllocatedUnfairLock(initialState: false)
        let recorded = OSAllocatedUnfairLock<[(method: String, path: String, auth: String?, body: String)]>(
            initialState: []
        )

        let detailJSON = makeDetailJSON()
        let updatedTaskJSON = makeTaskJSON(status: "review", revision: 3, nextAction: "Verify")
        let createdTaskJSON = makeTaskJSON(id: "task_child", parentId: "task_1", status: "open", revision: 1)
        let cancelledRunJSON = """
        {
          "id": "run_1",
          "inputKey": "post:p1:buddy_1",
          "attempt": 1,
          "input": { "kind": "post", "postId": "p1" },
          "buddyId": "buddy_1",
          "workspaceId": "ws_1",
          "conversationId": "conv_1",
          "taskId": "task_1",
          "status": "cancel_requested",
          "readyAt": "2026-12-29T00:00:00Z",
          "createdAt": "2026-12-29T00:00:00Z",
          "admission": "owner"
        }
        """

        let session = CoreMockURLProtocol.makeSession(host: host) { request in
            let path = request.url?.path ?? ""
            let method = request.httpMethod ?? "GET"
            let bodyString = String(data: CoreMockURLProtocol.readBodyData(from: request), encoding: .utf8) ?? ""
            recorded.withLock {
                $0.append((method, path, request.value(forHTTPHeaderField: "Authorization"), bodyString))
            }

            if shouldFail.withLock({ $0 }) {
                let response = HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (response, Data(#"{"error":"task not found"}"#.utf8))
            }

            let responseBody: String
            var status = 200
            switch (method, path) {
            case ("GET", "/api/buddies/tasks/task_1"):
                responseBody = detailJSON
            case ("PATCH", "/api/buddies/tasks/task_1"):
                responseBody = updatedTaskJSON
            case ("POST", "/api/buddies/runs/run_1/cancel"):
                responseBody = cancelledRunJSON
            case ("POST", "/api/buddies/tasks"):
                status = 201
                responseBody = createdTaskJSON
            default:
                let response = HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (response, Data())
            }

            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(responseBody.utf8))
        }
        defer {
            session.finishTasksAndInvalidate()
            CoreMockURLProtocol.unregister(host: host)
        }

        let client = BuddiesHTTPClient(baseURL: baseURL, authToken: "secret-key", session: session)
        let store = TasksStore(session: session)
        store.attach(httpClient: client)

        await store.loadTaskDetail(taskId: "task_1")
        #expect(store.detail(for: "task_1")?.task.status == .inProgress)
        #expect(store.detailError(for: "task_1") == nil)

        let updated = try await store.updateTask(
            id: "task_1",
            baseRevision: 2,
            changes: TaskChangesPayload(status: .review, nextAction: "Verify")
        )
        #expect(updated.revision == 3)
        #expect(store.detail(for: "task_1")?.task.status == .review)

        let created = try await store.createTask(
            ownerId: "buddy_1",
            parentId: "task_1",
            title: "Task task_child",
            doneCriteria: "Done when tests pass"
        )
        #expect(created.id == "task_child")
        #expect(store.detail(for: "task_1")?.children.count == 1)

        let cancelled = try await store.cancelRun(runId: "run_1", taskId: "task_1")
        #expect(cancelled.status == .cancelRequested)
        #expect(store.detail(for: "task_1")?.runs.first?.status == .cancelRequested)

        // Error surfaces explicitly with no silent fallback
        shouldFail.withLock { $0 = true }
        await store.loadTaskDetail(taskId: "task_missing")
        #expect(store.detail(for: "task_missing") == nil)
        #expect(store.detailError(for: "task_missing")?.contains("task not found") == true)

        let authHeaders = recorded.withLock { $0.map(\.auth) }
        #expect(authHeaders.allSatisfy { $0 == "Bearer secret-key" })
    }

    @Test("TasksStore merges posts oldest-first and keeps stale error on refresh failure")
    func postsPaginationAndStaleError() async throws {
        let host = "tasks-posts-\(UUID().uuidString.lowercased()).buddies.local"
        let baseURL = try #require(URL(string: "https://\(host)"))
        let callIndex = OSAllocatedUnfairLock(initialState: 0)

        let page1 = """
        {
          "posts": [
            {
              "id": "p2",
              "channelId": "ch_1",
              "author": { "kind": "owner" },
              "body": "Second",
              "evidence": [],
              "request": { "state": "none" },
              "createdAt": "2026-12-29T01:00:00Z",
              "ord": "0002",
              "broadcast": false
            }
          ],
          "next": { "ord": "0002" }
        }
        """
        let page2 = """
        {
          "posts": [
            {
              "id": "p1",
              "channelId": "ch_1",
              "author": { "kind": "buddy", "id": "b1" },
              "body": "First",
              "evidence": [],
              "request": { "state": "none" },
              "createdAt": "2026-12-29T00:00:00Z",
              "ord": "0001",
              "broadcast": false
            }
          ]
        }
        """

        let session = CoreMockURLProtocol.makeSession(host: host) { request in
            let step = callIndex.withLock { value -> Int in
                value += 1
                return value
            }
            if step == 3 {
                let response = HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (response, Data(#"{"error":"backend busy"}"#.utf8))
            }
            let body = step == 1 ? page1 : page2
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(body.utf8))
        }
        defer {
            session.finishTasksAndInvalidate()
            CoreMockURLProtocol.unregister(host: host)
        }

        let client = BuddiesHTTPClient(baseURL: baseURL, session: session)
        let store = TasksStore(session: session)
        store.attach(httpClient: client)

        await store.loadTaskPosts(taskId: "task_1")
        #expect(store.posts(for: "task_1")?.map(\.id) == ["p2"])
        #expect(store.hasMorePosts(for: "task_1") == true)

        await store.loadOlderTaskPosts(taskId: "task_1")
        #expect(store.posts(for: "task_1")?.map(\.id) == ["p1", "p2"])
        #expect(store.hasMorePosts(for: "task_1") == false)

        await store.loadTaskPosts(taskId: "task_1", refresh: true)
        #expect(store.posts(for: "task_1")?.map(\.id) == ["p1", "p2"])
        #expect(store.postsError(for: "task_1")?.contains("backend busy") == true)
    }
}
