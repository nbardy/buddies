import BuddiesWire
import Foundation

// MARK: - Buddy Detail REST Endpoints (matches crates/unleashd-server/src/buddies_routes.rs)

extension BuddiesHTTPClient {
    // MARK: Profile, Archive & Builder

    /// `PATCH /api/buddies/{buddyId}` — updates profile fields; `.clear` sends JSON `null`.
    public func patchBuddy(id: String, request: BuddyPatchRequest) async throws -> Buddy {
        try await send(
            method: "PATCH",
            path: "/api/buddies/\(encodePathSegment(id))",
            body: request
        )
    }

    /// `DELETE /api/buddies/{buddyId}` — archives the Buddy (cancels queued runs, keeps history).
    public func archiveBuddy(id: String) async throws -> Buddy {
        try await sendEmpty(
            method: "DELETE",
            path: "/api/buddies/\(encodePathSegment(id))"
        )
    }

    /// `POST /api/buddies/builder` — opens a fresh Builder conversation to create a new Buddy.
    public func createBuddyBuilderConversation(workspaceId: String? = nil) async throws -> BuddyBuilderResponse {
        let body = BuilderOpenBody(workspaceId: workspaceId)
        return try await send(
            method: "POST",
            path: "/api/buddies/builder",
            body: body
        )
    }

    // MARK: Runs & Workers

    /// `GET /api/buddies/runs?buddyId={buddyId}` — recent runs (up to 100) for a Buddy.
    public func fetchBuddyRuns(buddyId: String) async throws -> [Run] {
        try await get(
            "/api/buddies/runs",
            queryItems: [URLQueryItem(name: "buddyId", value: buddyId)]
        )
    }

    /// `GET /api/buddies/runs/{runId}` — fetches one run including its full `outcome`.
    public func fetchRun(id: String) async throws -> Run {
        try await get("/api/buddies/runs/\(encodePathSegment(id))")
    }

    /// `GET /api/buddies/runs/{runId}/workers` — child session workers spawned by a run.
    public func fetchRunWorkers(runId: String) async throws -> [BuddyWorkerLaunch] {
        try await get("/api/buddies/runs/\(encodePathSegment(runId))/workers")
    }

    /// Fetches all workers launched by a Buddy's recent runs (capped to avoid request storms).
    public func fetchBuddyWorkers(buddyId: String, maxParentRuns: Int = 12) async throws -> [BuddyWorkerSummary] {
        let runs = try await fetchBuddyRuns(buddyId: buddyId)
        let candidateRuns = Array(runs.prefix(maxParentRuns))
        var summaries: [BuddyWorkerSummary] = []

        for run in candidateRuns {
            let launches = (try? await fetchRunWorkers(runId: run.id)) ?? []
            for launch in launches {
                summaries.append(BuddyWorkerSummary(launch: launch, parentRunId: run.id))
            }
        }
        return summaries
    }

    // MARK: Schedules

    /// `GET /api/buddies/{buddyId}/schedules` — lists schedules for a Buddy.
    public func fetchBuddySchedules(buddyId: String) async throws -> [Schedule] {
        try await get("/api/buddies/\(encodePathSegment(buddyId))/schedules")
    }

    /// `POST /api/buddies/{buddyId}/schedules` — creates a new schedule (HTTP 201).
    public func createBuddySchedule(buddyId: String, input: BuddyScheduleInput) async throws -> Schedule {
        try await send(
            method: "POST",
            path: "/api/buddies/\(encodePathSegment(buddyId))/schedules",
            body: input
        )
    }

    /// `PUT /api/buddies/{buddyId}/schedules/{scheduleId}` — replaces an existing schedule.
    public func updateBuddySchedule(
        buddyId: String,
        scheduleId: String,
        input: BuddyScheduleInput
    ) async throws -> Schedule {
        try await send(
            method: "PUT",
            path: "/api/buddies/\(encodePathSegment(buddyId))/schedules/\(encodePathSegment(scheduleId))",
            body: input
        )
    }

    /// Disables a schedule via `PUT` with `enabled: false` (the server has no schedule DELETE route).
    public func disableBuddySchedule(
        buddyId: String,
        schedule: BuddyScheduleRecord,
        key: String = UUID().uuidString
    ) async throws -> Schedule {
        let input = BuddyScheduleInput(
            taskId: schedule.taskId,
            name: schedule.name,
            cron: schedule.cron,
            timezone: schedule.timezone,
            prompt: schedule.prompt,
            enabled: false,
            key: key
        )
        return try await updateBuddySchedule(buddyId: buddyId, scheduleId: schedule.id, input: input)
    }

    /// `POST /api/buddies/{buddyId}/schedules/{scheduleId}/run` — fires a schedule immediately (HTTP 202).
    @discardableResult
    public func runBuddyScheduleNow(buddyId: String, scheduleId: String) async throws -> Run {
        try await sendEmpty(
            method: "POST",
            path: "/api/buddies/\(encodePathSegment(buddyId))/schedules/\(encodePathSegment(scheduleId))/run"
        )
    }

    // MARK: Memory Docs, Revisions & Refine

    /// `GET /api/buddies/{buddyId}/docs/{kind}?scope=...&name=...` — returns `nil` when never written.
    public func fetchBuddyDoc(
        buddyId: String,
        kind: DocKind,
        scope: String = "buddy",
        scopeId: String? = nil,
        name: String = ""
    ) async throws -> BuddyMemoryDoc? {
        var query = [
            URLQueryItem(name: "scope", value: scope),
            URLQueryItem(name: "name", value: name),
        ]
        if let scopeId, !scopeId.isEmpty {
            query.append(URLQueryItem(name: "scopeId", value: scopeId))
        }
        let doc: Doc? = try await get(
            "/api/buddies/\(encodePathSegment(buddyId))/docs/\(encodePathSegment(kind.wireKey))",
            queryItems: query
        )
        return doc.map(BuddyMemoryDoc.init(doc:))
    }

    /// `GET /api/buddies/{buddyId}/docs/{kind}?all=1` — lists all docs of `kind` (e.g. `shared`).
    public func fetchAllBuddyDocs(buddyId: String, kind: DocKind) async throws -> [BuddyMemoryDoc] {
        let docs: [Doc] = try await get(
            "/api/buddies/\(encodePathSegment(buddyId))/docs/\(encodePathSegment(kind.wireKey))",
            queryItems: [URLQueryItem(name: "all", value: "1")]
        )
        return docs.map(BuddyMemoryDoc.init(doc:))
    }

    /// `PUT /api/buddies/{buddyId}/docs/{kind}` — optimistic CAS doc write.
    /// On HTTP 409, fetches the latest server doc and throws a rich `BuddyDocConflict`
    /// carrying base, mine, and server text for 3-way conflict resolution.
    public func writeBuddyDoc(
        buddyId: String,
        kind: DocKind,
        request: BuddyDocWriteRequest,
        baseContent: String
    ) async throws -> BuddyMemoryDoc {
        do {
            let saved: Doc = try await send(
                method: "PUT",
                path: "/api/buddies/\(encodePathSegment(buddyId))/docs/\(encodePathSegment(kind.wireKey))",
                body: request
            )
            return BuddyMemoryDoc(doc: saved)
        } catch let BuddiesHTTPError.conflict(code, message) {
            let latest = try? await fetchBuddyDoc(
                buddyId: buddyId,
                kind: kind,
                scope: request.scope,
                scopeId: request.scopeId,
                name: request.name
            )
            throw BuddyDocConflict(
                code: code ?? "revision_conflict",
                message: message.isEmpty ? "Another edit was saved while you were editing." : message,
                docKind: kind,
                baseRevision: request.baseRevision,
                baseContent: baseContent,
                myContent: request.content,
                serverRevision: latest?.revision ?? request.baseRevision,
                serverContent: latest?.content ?? "",
                serverUpdatedAt: latest?.updatedAt
            )
        }
    }

    /// `GET /api/buddies/docs/{docId}/revisions` — full revision history for one doc.
    public func fetchDocRevisions(docId: String) async throws -> [BuddyDocRevision] {
        let revisions: [DocRevision] = try await get(
            "/api/buddies/docs/\(encodePathSegment(docId))/revisions"
        )
        return revisions.map(BuddyDocRevision.init(revision:))
    }

    /// `GET /api/buddies/{buddyId}/memory-reviews?limit=...` — recent memory review/refine receipts.
    public func fetchBuddyMemoryReviews(buddyId: String, limit: Int = 20) async throws -> BuddyMemoryReviewList {
        try await get(
            "/api/buddies/\(encodePathSegment(buddyId))/memory-reviews",
            queryItems: [URLQueryItem(name: "limit", value: String(limit))]
        )
    }

    /// `POST /api/buddies/memory/refine` — queues a long-term memory refine for a Buddy (HTTP 202).
    @discardableResult
    public func refineBuddyMemory(buddyId: String) async throws -> BuddyMemoryRefineResponse {
        try await send(
            method: "POST",
            path: "/api/buddies/memory/refine",
            body: RefineBuddyBody(buddyId: buddyId)
        )
    }

    // MARK: Buddy Tasks & Workspace Inbox (for Messages tab)

    /// `GET /api/buddies/tasks?buddyId={buddyId}` — full task records owned by this Buddy.
    public func fetchBuddyTasks(buddyId: String) async throws -> [BuddyTask] {
        try await get(
            "/api/buddies/tasks",
            queryItems: [URLQueryItem(name: "buddyId", value: buddyId)]
        )
    }

    /// `GET /api/buddies/workspaces/{workspaceId}/inbox` — workspace requests, waitingOn, and channels.
    public func fetchWorkspaceInbox(workspaceId: String) async throws -> Inbox {
        try await get("/api/buddies/workspaces/\(encodePathSegment(workspaceId))/inbox")
    }
}

private struct BuilderOpenBody: Encodable {
    let workspaceId: String?
}

private struct RefineBuddyBody: Encodable {
    let buddyId: String
}
