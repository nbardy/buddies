import BuddiesCore
import BuddiesVoice
import BuddiesWire
import SwiftUI

// MARK: - Shared Wave-2 HTTP Helpers (BuddiesUI)

/// Lightweight REST helpers for endpoints not yet exposed directly on `BuddiesHTTPClient`.
/// Mirrors `BuddiesHTTPClient+Tasks.swift` using public client origin and credential properties.
enum WorkspaceWave2API {
    private struct WorkspaceCreatePayload: Encodable {
        let rootPath: String
        let name: String?
    }

    static func fetchTasks(client: BuddiesHTTPClient, workspaceId: String) async throws -> [TaskSummary] {
        try await request(
            client: client,
            method: "GET",
            path: "/api/buddies/workspaces/\(encodeSegment(workspaceId))/tasks"
        )
    }

    static func fetchInbox(client: BuddiesHTTPClient, workspaceId: String) async throws -> Inbox {
        try await request(
            client: client,
            method: "GET",
            path: "/api/buddies/workspaces/\(encodeSegment(workspaceId))/inbox"
        )
    }

    static func fetchLiveRuns(client: BuddiesHTTPClient, workspaceId: String) async throws -> [Run] {
        try await request(
            client: client,
            method: "GET",
            path: "/api/buddies/runs",
            queryItems: [URLQueryItem(name: "liveInWorkspace", value: workspaceId)]
        )
    }

    static func createWorkspace(
        client: BuddiesHTTPClient,
        rootPath: String,
        name: String?
    ) async throws -> Workspace {
        let cleanedName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let payload = WorkspaceCreatePayload(
            rootPath: rootPath.trimmingCharacters(in: .whitespacesAndNewlines),
            name: (cleanedName?.isEmpty == false) ? cleanedName : nil
        )
        let body = try BuddiesDateCoding.makeEncoder().encode(payload)
        return try await request(
            client: client,
            method: "POST",
            path: "/api/buddies/workspaces",
            body: body
        )
    }

    /// Shortens paths under the current user's home directory with `~` for display.
    static func abbreviatedPath(_ rawPath: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if rawPath == home { return "~" }
        if rawPath.hasPrefix(home + "/") {
            return "~" + rawPath.dropFirst(home.count)
        }
        return rawPath
    }

    /// Filters awaiting owner requests to channels present in `inbox.channels` (matches web `inboxRequests`).
    static func inboxRequests(_ inbox: Inbox) -> [Post] {
        let channelIds = Set(inbox.channels.map(\.channel.id))
        return inbox.requests.filter { channelIds.contains($0.channelId) }
    }

    private static func request<Response: Decodable>(
        client: BuddiesHTTPClient,
        method: String,
        path: String,
        queryItems: [URLQueryItem] = [],
        body: Data? = nil,
        session: URLSession = .shared
    ) async throws -> Response {
        guard var components = URLComponents(url: client.baseURL, resolvingAgainstBaseURL: false) else {
            throw BuddiesHTTPError.invalidURL(path)
        }
        components.percentEncodedPath = path.hasPrefix("/") ? path : "/\(path)"
        if !queryItems.isEmpty {
            components.queryItems = queryItems
        }
        guard let url = components.url else {
            throw BuddiesHTTPError.invalidURL(path)
        }

        let token = await client.authToken
        let cookie = await client.sessionCookie

        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = method
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            urlRequest.httpBody = body
            urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if let token {
            urlRequest.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let cookie {
            let formatted = cookie.contains("=") ? cookie : "\(PairingClient.sessionCookieName)=\(cookie)"
            urlRequest.setValue(formatted, forHTTPHeaderField: "Cookie")
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: urlRequest)
        } catch let error as URLError {
            throw BuddiesHTTPError.networkError(error.localizedDescription)
        } catch {
            throw BuddiesHTTPError.networkError(error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            throw BuddiesHTTPError.invalidResponse
        }
        guard (200...299).contains(http.statusCode) else {
            let (code, message) = parseError(data)
            switch http.statusCode {
            case 400: throw BuddiesHTTPError.badRequest(message)
            case 401: throw BuddiesHTTPError.unauthorized
            case 403: throw BuddiesHTTPError.forbidden(message)
            case 404: throw BuddiesHTTPError.notFound(message)
            case 409: throw BuddiesHTTPError.conflict(code: code, message: message)
            default: throw BuddiesHTTPError.serverError(status: http.statusCode, message: message)
            }
        }

        do {
            return try BuddiesDateCoding.makeDecoder().decode(Response.self, from: data)
        } catch {
            throw BuddiesHTTPError.decodingError(error.localizedDescription)
        }
    }

    private static func parseError(_ data: Data) -> (code: String?, message: String) {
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

    private static func encodeSegment(_ value: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#%;")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}

// MARK: - New Workspace Sheet

struct NewWorkspaceSheet: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.dismiss) private var dismiss

    let connection: AppConnectionStore
    let onCreated: (Workspace) -> Void

    @State private var rootPath = ""
    @State private var displayName = ""
    @State private var isCreating = false
    @State private var errorMessage: String?

    private var trimmedPath: String {
        rootPath.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("FOLDER PATH")
                            .font(BuddiesTheme.sectionLabelFont)
                            .tracking(0.8)
                            .foregroundStyle(theme.textMuted)

                        TextField("~/git/my-project", text: $rootPath)
                            .font(.system(size: 15, design: .monospaced))
                            .foregroundStyle(theme.textPrimary)
                            .textFieldStyle(.plain)
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                            .autocorrectionDisabled()
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                            .background(theme.paneBase, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(theme.borderSubtle, lineWidth: 1)
                            }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("NAME (OPTIONAL)")
                            .font(BuddiesTheme.sectionLabelFont)
                            .tracking(0.8)
                            .foregroundStyle(theme.textMuted)

                        TextField("Defaults to folder name", text: $displayName)
                            .font(.system(size: 15))
                            .foregroundStyle(theme.textPrimary)
                            .textFieldStyle(.plain)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                            .background(theme.paneBase, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(theme.borderSubtle, lineWidth: 1)
                            }
                    }

                    if let errorMessage {
                        InlineErrorCard(message: errorMessage)
                    }

                    Text("Provide an existing directory path on the server host. Git repositories are matched by repository history.")
                        .font(.caption)
                        .foregroundStyle(theme.textSecondary)
                }
                .padding(20)
            }
            .buddiesPane(.raised)
            .navigationTitle("New Workspace")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .foregroundStyle(theme.textSecondary)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        submit()
                    } label: {
                        if isCreating {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("Create").fontWeight(.semibold)
                        }
                    }
                    .disabled(trimmedPath.isEmpty || isCreating)
                }
            }
            #if os(macOS)
            .frame(minWidth: 420, minHeight: 300)
            #endif
        }
        .environment(\.buddiesTheme, theme)
        .preferredColorScheme(theme.colorScheme)
        .tint(theme.primary)
    }

    private func submit() {
        guard let client = connection.httpClient, !trimmedPath.isEmpty, !isCreating else { return }
        isCreating = true
        errorMessage = nil
        Task {
            defer { isCreating = false }
            do {
                let workspace = try await WorkspaceWave2API.createWorkspace(
                    client: client,
                    rootPath: trimmedPath,
                    name: displayName
                )
                await connection.refreshOverview()
                connection.selectWorkspace(workspace.id)
                Haptics.notification(.success)
                onCreated(workspace)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
                Haptics.notification(.error)
            }
        }
    }
}

// MARK: - Workspace Activity View

/// Native parity view for `BuddyWorkspaceActivity.tsx`:
/// displays workspace root path, live runs per Buddy, task counts, active expeditions,
/// and quick links to Buddies, Expeditions, and creating a new workspace.
public struct WorkspaceActivityView: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.openDestination) private var openDestination

    private let workspaceId: String
    private let connection: AppConnectionStore
    private let voice: VoiceCoordinator

    @State private var liveRuns: [Run] = []
    @State private var tasks: [TaskSummary] = []
    @State private var isLoading = false
    @State private var loadError: String?
    @State private var showNewWorkspaceSheet = false

    public init(
        workspaceId: String,
        connection: AppConnectionStore,
        voice: VoiceCoordinator
    ) {
        self.workspaceId = workspaceId
        self.connection = connection
        self.voice = voice
    }

    private var workspace: WorkspaceRoster? {
        connection.workspace(for: workspaceId)
    }

    private var activeBuddies: [Buddy] {
        guard let workspace else { return [] }
        return workspace.buddies.filter { !$0.isArchived && !connection.archivedBuddyIds.contains($0.id) }
    }

    private var workspaceExpeditions: [ExpeditionRow] {
        connection.expeditionsStore
            .expeditions(for: workspaceId, workspaces: connection.workspaces)
            .filter { row in
                switch row.status {
                case .met, .stopped, .declined: return false
                default: return true
                }
            }
    }

    private var totalOpenTasks: Int {
        if !tasks.isEmpty {
            return tasks.count(where: { $0.status != .done && $0.status != .cancelled })
        }
        return workspace?.taskCounts.reduce(0) { $0 + $1.open } ?? 0
    }

    private var totalBlockedTasks: Int {
        if !tasks.isEmpty {
            return tasks.count(where: { $0.status == .blocked })
        }
        return workspace?.taskCounts.reduce(0) { $0 + $1.blocked } ?? 0
    }

    private var totalDoneTasks: Int {
        tasks.count(where: { $0.status == .done })
    }

    private var conversationIDSet: Set<String> {
        Set(connection.conversationsStore.rows.map(\.id))
    }

    public var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 20) {
                headerCard

                if let loadError {
                    InlineErrorCard(message: loadError) {
                        Task { await refresh() }
                    }
                }

                quickLinksSection
                taskSummarySection

                if !workspaceExpeditions.isEmpty {
                    expeditionsSection
                }

                buddiesActivitySection
            }
            .frame(maxWidth: 760, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 20)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .buddiesPane(.center)
        .navigationTitle(workspace?.name ?? "Workspace Activity")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showNewWorkspaceSheet = true
                } label: {
                    Image(systemName: "folder.badge.plus")
                }
                .accessibilityLabel("New workspace")
            }
        }
        .refreshable {
            await refresh()
        }
        .task(id: workspaceId) {
            await refresh()
        }
        .sheet(isPresented: $showNewWorkspaceSheet) {
            NewWorkspaceSheet(connection: connection) { _ in }
        }
    }

    // MARK: - Sections

    private var headerCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                WorkspaceEmblemView(name: workspace?.name ?? "Workspace", size: 40)

                VStack(alignment: .leading, spacing: 4) {
                    Text("WORKSPACE")
                        .font(BuddiesTheme.sectionLabelFont)
                        .tracking(0.8)
                        .foregroundStyle(theme.textMuted)

                    Text(workspace?.name ?? workspaceId)
                        .font(.title3.bold())
                        .foregroundStyle(theme.textBright)
                        .lineLimit(1)

                    if let rootPath = workspace?.rootPath {
                        Text(WorkspaceWave2API.abbreviatedPath(rootPath))
                            .font(.caption.monospaced())
                            .foregroundStyle(theme.textSecondary)
                            .lineLimit(2)
                            .textSelection(.enabled)
                    }
                }

                Spacer(minLength: 8)

                liveSummaryPill
            }
        }
        .padding(16)
        .buddiesGlassCard(cornerRadius: BuddiesTheme.Radius.lg)
    }

    private var liveSummaryPill: some View {
        let count = liveRuns.count
        return HStack(spacing: 6) {
            Circle()
                .fill(count > 0 ? theme.success : theme.textMuted.opacity(0.5))
                .frame(width: 7, height: 7)
                .shadow(color: count > 0 ? theme.success.opacity(0.6) : .clear, radius: 3)
            Text(count > 0 ? "\(count) running" : "Idle")
                .font(.caption.weight(.semibold))
                .foregroundStyle(count > 0 ? theme.success : theme.textSecondary)
                .monospacedDigit()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(count > 0 ? theme.successSoft : theme.rawTextBright.withAlpha(0.06).color, in: Capsule())
    }

    private var quickLinksSection: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                quickLinkButton(title: "Buddies", icon: "person.2") {
                    openDestination(.buddyDirectory)
                }

                quickLinkButton(
                    title: workspaceExpeditions.isEmpty ? "Expeditions" : "Expeditions (\(workspaceExpeditions.count))",
                    icon: "safari"
                ) {
                    if let first = workspaceExpeditions.first {
                        openDestination(.expedition(id: first.id))
                    } else {
                        openDestination(.chats(done: false))
                    }
                }

                quickLinkButton(title: "New workspace", icon: "plus") {
                    showNewWorkspaceSheet = true
                }
            }
        }
        .scrollClipDisabled()
    }

    private func quickLinkButton(title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button {
            Haptics.selection()
            action()
        } label: {
            Label(title, systemImage: icon)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(theme.textPrimary)
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(theme.landingCard, in: Capsule())
                .overlay {
                    Capsule().strokeBorder(theme.landingLine, lineWidth: 1)
                }
        }
        .buttonStyle(.plain)
    }

    private var taskSummarySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("TASKS")
                .font(BuddiesTheme.sectionLabelFont)
                .tracking(0.8)
                .foregroundStyle(theme.textMuted)

            HStack(spacing: 10) {
                metricCard(label: "Open", value: totalOpenTasks, tint: theme.primary)
                metricCard(label: "Blocked", value: totalBlockedTasks, tint: totalBlockedTasks > 0 ? theme.danger : theme.textMuted)
                metricCard(label: "Done", value: totalDoneTasks, tint: totalDoneTasks > 0 ? theme.success : theme.textMuted)
            }
        }
    }

    private func metricCard(label: String, value: Int, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("\(value)")
                .font(.title2.bold())
                .foregroundStyle(tint)
                .monospacedDigit()
            Text(label)
                .font(.caption.weight(.medium))
                .foregroundStyle(theme.textSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .buddiesGlassCard(cornerRadius: BuddiesTheme.Radius.md)
    }

    private var expeditionsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("ACTIVE EXPEDITIONS")
                .font(BuddiesTheme.sectionLabelFont)
                .tracking(0.8)
                .foregroundStyle(theme.textMuted)

            VStack(spacing: 0) {
                ForEach(Array(workspaceExpeditions.enumerated()), id: \.element.id) { index, row in
                    if index > 0 {
                        Rectangle().fill(theme.landingLine).frame(height: 1)
                    }
                    Button {
                        Haptics.selection()
                        openDestination(.expedition(id: row.id))
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "safari")
                                .foregroundStyle(theme.primary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(row.goal)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(theme.textPrimary)
                                    .lineLimit(2)
                                Text(row.status.rawValue.capitalized)
                                    .font(.caption)
                                    .foregroundStyle(theme.textSecondary)
                            }
                            Spacer(minLength: 8)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(theme.textMuted)
                        }
                        .padding(14)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .buddiesGlassCard(cornerRadius: BuddiesTheme.Radius.lg)
        }
    }

    private var buddiesActivitySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("BUDDIES & LIVE RUNS")
                .font(BuddiesTheme.sectionLabelFont)
                .tracking(0.8)
                .foregroundStyle(theme.textMuted)

            if isLoading && activeBuddies.isEmpty {
                SkeletonRowView(showsAvatar: true, lineCount: 2)
                    .padding(14)
                    .buddiesGlassCard(cornerRadius: BuddiesTheme.Radius.lg)
            } else if activeBuddies.isEmpty {
                Text("No active Buddies in this workspace yet.")
                    .font(.subheadline)
                    .foregroundStyle(theme.textMuted)
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .buddiesGlassCard(cornerRadius: BuddiesTheme.Radius.lg)
            } else {
                ForEach(activeBuddies) { buddy in
                    buddyActivityCard(buddy)
                }
            }
        }
    }

    private func buddyActivityCard(_ buddy: Buddy) -> some View {
        let ownRuns = liveRuns.filter { $0.buddyId == buddy.id }

        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Button {
                    Haptics.selection()
                    openDestination(.buddy(id: buddy.id))
                } label: {
                    HStack(spacing: 10) {
                        AvatarView(
                            buddy: buddy,
                            size: 34,
                            status: ownRuns.isEmpty ? nil : .running,
                            isActive: !ownRuns.isEmpty
                        )
                        VStack(alignment: .leading, spacing: 2) {
                            Text(buddy.name)
                                .font(.subheadline.weight(.bold))
                                .foregroundStyle(theme.textBright)
                                .lineLimit(1)
                            Text(buddy.role.isEmpty ? buddy.slug : buddy.role)
                                .font(.caption)
                                .foregroundStyle(theme.textSecondary)
                                .lineLimit(1)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Spacer(minLength: 8)

                Button {
                    Haptics.selection()
                    openDestination(.buddyWorkers(id: buddy.id))
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "cpu")
                            .font(.caption2.weight(.semibold))
                        Text(ownRuns.isEmpty ? "Workers" : "\(ownRuns.count) active")
                            .font(.caption.weight(.semibold))
                            .monospacedDigit()
                    }
                    .foregroundStyle(ownRuns.isEmpty ? theme.textSecondary : theme.success)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(
                        ownRuns.isEmpty ? theme.rawTextBright.withAlpha(0.06).color : theme.successSoft,
                        in: Capsule()
                    )
                }
                .buttonStyle(.plain)
            }

            if ownRuns.isEmpty {
                Text("Nothing running.")
                    .font(.caption)
                    .foregroundStyle(theme.textMuted)
            } else {
                VStack(spacing: 6) {
                    ForEach(ownRuns) { run in
                        runRow(run)
                    }
                }
            }
        }
        .padding(14)
        .buddiesGlassCard(cornerRadius: BuddiesTheme.Radius.lg)
    }

    @ViewBuilder
    private func runRow(_ run: Run) -> some View {
        let canOpen = run.conversationId.map { conversationIDSet.contains($0) } ?? false
        let content = HStack(spacing: 8) {
            Circle()
                .fill(run.status == .queued ? theme.warning : theme.success)
                .frame(width: 6, height: 6)

            Text(Self.runKindLabel(run.input))
                .font(.caption2.weight(.semibold))
                .foregroundStyle(theme.textSecondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(theme.rawTextBright.withAlpha(0.06).color, in: RoundedRectangle(cornerRadius: 4, style: .continuous))

            Text(runTitle(for: run))
                .font(.caption.weight(.medium))
                .foregroundStyle(theme.textPrimary)
                .lineLimit(1)

            Spacer(minLength: 6)

            Text(Self.runStatusLabel(run.status))
                .font(.caption2)
                .foregroundStyle(theme.textMuted)

            if let started = run.startedAt.flatMap(BuddiesDateCoding.parseISO8601) {
                RelativeTimestampText(date: started, style: .compact)
                    .font(.caption2)
                    .foregroundStyle(theme.textMuted)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(theme.paneBase.opacity(0.65), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

        if canOpen, let conversationId = run.conversationId {
            Button {
                Haptics.selection()
                openDestination(.conversation(id: conversationId))
            } label: {
                content
            }
            .buttonStyle(.plain)
        } else {
            content
        }
    }

    // MARK: - Loading & Helpers

    private func runTitle(for run: Run) -> String {
        if let conversationId = run.conversationId,
           let row = connection.conversationsStore.rows.first(where: { $0.id == conversationId }) {
            let label = row.label.trimmingCharacters(in: .whitespacesAndNewlines)
            if !label.isEmpty { return label }
        }
        return "Run \(run.id.prefix(8))"
    }

    private func refresh() async {
        isLoading = true
        loadError = nil
        defer { isLoading = false }

        async let overview: Void = connection.refreshOverview()
        async let expeditions: Void = connection.expeditionsStore.refreshWorkspace(
            workspaceId,
            workspaces: connection.workspaces
        )
        _ = await (overview, expeditions)

        guard let client = connection.httpClient else { return }
        do {
            async let fetchedRuns = WorkspaceWave2API.fetchLiveRuns(client: client, workspaceId: workspaceId)
            async let fetchedTasks = WorkspaceWave2API.fetchTasks(client: client, workspaceId: workspaceId)
            let (runsResult, tasksResult) = try await (fetchedRuns, fetchedTasks)
            liveRuns = runsResult
            tasks = tasksResult
        } catch is CancellationError {
            return
        } catch {
            loadError = error.localizedDescription
        }
    }

    private static func runKindLabel(_ input: RunInput) -> String {
        switch input {
        case .chat: "chat"
        case .post: "post"
        case .deliver: "delivery"
        case .message: "message"
        case .unknown(let raw): raw
        }
    }

    private static func runStatusLabel(_ status: RunStatus) -> String {
        switch status {
        case .queued: "Queued"
        case .running: "Running"
        case .cancelRequested: "Stopping"
        case .complete: "Complete"
        case .failed: "Failed"
        case .cancelled: "Cancelled"
        case .unknown(let raw): raw.capitalized
        }
    }
}
