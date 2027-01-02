import BuddiesWire
import Foundation
import Observation

/// Root connection and server-state store. Owns the active `ServerProfile`, HTTP/WebSocket
/// clients, workspace roster, unread counts, and routes incoming WebSocket frames to child stores.
@MainActor
@Observable
public final class AppConnectionStore {
    public private(set) var profiles: [ServerProfile] = []
    public private(set) var activeProfile: ServerProfile?
    public private(set) var httpClient: BuddiesHTTPClient?
    public private(set) var wsClient: BuddiesWebSocketClient?
    public private(set) var connectionState: WebSocketConnectionState = .disconnected
    public private(set) var workspaces: [WorkspaceRoster] = []
    public var selectedWorkspaceId: String?
    // The owner endpoint returns one row per project. Decoding a singleton left every badge at
    // zero on a real server. Guard: bearerHeaderAndETag304Cache.
    public internal(set) var unreadByWorkspace: [String: OwnerUnread] = [:]
    @ObservationIgnored private var unreadRequest = 0

    public func unreadThreadCount(for workspaceId: String) -> Int {
        if let serverCount = unreadByWorkspace[workspaceId]?.unreadThreads {
            return max(0, serverCount - channelsStore.hiddenUnreadThreadCount(for: workspaceId))
        }
        return channelsStore.followedThreads(for: workspaceId).count(where: \.isUnread)
    }

    public var unreadThreadCount: Int {
        unreadByWorkspace.keys.reduce(0) { $0 + unreadThreadCount(for: $1) }
    }

    public var unreadChannelCount: Int {
        unreadByWorkspace.values.reduce(0) { $0 + $1.requests + $1.unreadChannels }
    }

    public private(set) var providerCatalog: ProviderCatalog?
    public private(set) var serverColorPaletteKey: String?
    public private(set) var customPalettes: [String: Palette16] = [:]
    public private(set) var archivedBuddyIds: Set<String> = []
    public private(set) var defaultCwd: String = ""
    public var lastError: String?
    public private(set) var isConnecting: Bool = false

    public var isAuthenticated: Bool {
        activeProfile != nil
    }

    public var selectedWorkspace: WorkspaceRoster? {
        if let selectedWorkspaceId,
           let match = workspaces.first(where: { $0.id == selectedWorkspaceId }) {
            return match
        }
        return workspaces.first
    }

    /// The roster, most recently active first (by its Buddies' latest conversation), then by name.
    /// Drives the workspace switcher and Threads project picker, and the Channels tab's landing
    /// workspace. Mirrors `overviewWorkspaces` in `client/src/components/buddies/workspace-order.ts`.
    public var workspacesByRecency: [WorkspaceRoster] {
        var lastActive: [String: Double] = [:]
        for row in conversationsStore.rows {
            if case .buddy(_, let workspaceId, _) = row.kind {
                lastActive[workspaceId] = max(lastActive[workspaceId] ?? 0, row.activityAt)
            }
        }
        return workspaces.sorted { lhs, rhs in
            let lhsActivity = lastActive[lhs.id] ?? 0
            let rhsActivity = lastActive[rhs.id] ?? 0
            if lhsActivity != rhsActivity { return lhsActivity > rhsActivity }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    public let channelsStore: ChannelsStore
    public let conversationsStore: ConversationsStore
    public let searchStore: SearchStore
    public let expeditionsStore: ExpeditionsStore

    @ObservationIgnored private let credentials: any CredentialStoring
    @ObservationIgnored private var stateTask: Task<Void, Never>?
    @ObservationIgnored private var frameTask: Task<Void, Never>?
    @ObservationIgnored private var overviewRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var unreadRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var connectionGeneration: UInt64 = 0

    public init(
        credentials: any CredentialStoring = KeychainStore(),
        channelsStore: ChannelsStore = ChannelsStore(),
        conversationsStore: ConversationsStore = ConversationsStore(),
        searchStore: SearchStore = SearchStore(),
        expeditionsStore: ExpeditionsStore = ExpeditionsStore()
    ) {
        self.credentials = credentials
        self.channelsStore = channelsStore
        self.conversationsStore = conversationsStore
        self.searchStore = searchStore
        self.expeditionsStore = expeditionsStore
    }

    // MARK: - Lifecycle & Profile Management

    public func bootstrap() async {
        do {
            let loaded = try credentials.loadProfiles()
            let activeId = try credentials.activeProfileId()
            profiles = loaded

            if let target = activeId.flatMap({ id in loaded.first(where: { $0.id == id }) }) ?? loaded.first {
                await connect(profile: target)
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    public func connect(profile: ServerProfile) async {
        connectionGeneration &+= 1
        let generation = connectionGeneration

        let isSwitchingProfile = activeProfile?.id != profile.id
            || activeProfile?.baseURL != profile.baseURL

        cancelManagedTasks()
        let previousWS = wsClient
        wsClient = nil
        if let previousWS {
            await previousWS.disconnect()
        }

        // Guard against a concurrent connect/disconnect superseding us while awaiting disconnect.
        guard connectionGeneration == generation else { return }

        isConnecting = true
        lastError = nil

        var updated = profile
        updated.lastConnectedAt = Date()
        upsertProfile(updated)
        activeProfile = updated
        persistCredentials()

        if isSwitchingProfile {
            resetServerData()
        }

        let http = BuddiesHTTPClient(profile: updated)
        let ws = BuddiesWebSocketClient(
            baseURL: updated.baseURL,
            authToken: updated.token,
            sessionCookie: updated.cookieHeader
        )
        httpClient = http
        wsClient = ws

        channelsStore.attach(httpClient: http)
        conversationsStore.attach(httpClient: http, wsClient: ws)
        searchStore.attach(httpClient: http)
        expeditionsStore.attach(httpClient: http)

        // Subscribe before calling connect() so the initial state transitions and .hello are never missed.
        let stateStream = await ws.states
        let frameStream = await ws.frames
        guard connectionGeneration == generation else { return }

        stateTask = Task { [weak self] in
            for await state in stateStream {
                guard !Task.isCancelled, let self, self.connectionGeneration == generation else {
                    return
                }
                self.handleConnectionState(state)
            }
        }

        frameTask = Task { [weak self] in
            for await frame in frameStream {
                guard !Task.isCancelled, let self, self.connectionGeneration == generation else {
                    return
                }
                await self.handleServerFrame(frame)
            }
        }

        await ws.connect()

        async let overview: Void = refreshOverview()
        async let unreadFetch: Void = refreshUnread()
        async let catalog: Void = refreshCatalog()
        async let themeSettings: Void = refreshThemeSettings()
        _ = await (overview, unreadFetch, catalog, themeSettings)

        if connectionGeneration == generation {
            isConnecting = false
        }
    }

    public func pair(rawInput: String, name: String? = nil) async throws -> ServerProfile {
        guard let parsed = PairingClient.parse(rawInput) else {
            throw PairingError.invalidURL
        }

        let profile: ServerProfile
        switch parsed {
        case .pairingCode(let baseURL, let code):
            let result = try await PairingClient.exchangePairingCode(baseURL: baseURL, code: code)
            profile = makeProfile(
                baseURL: result.baseURL,
                token: result.token,
                cookieHeader: result.cookieHeader,
                name: name
            )
        case .directToken(let baseURL, let token):
            profile = makeProfile(
                baseURL: baseURL,
                token: token,
                cookieHeader: nil,
                name: name
            )
        case .baseURLOnly(let baseURL):
            profile = makeProfile(
                baseURL: baseURL,
                token: nil,
                cookieHeader: nil,
                name: name
            )
        }

        try await PairingClient.probeConnection(profile: profile)
        await connect(profile: profile)
        return activeProfile ?? profile
    }

    public func connectManual(baseURL: URL, token: String?, name: String? = nil) async throws -> ServerProfile {
        guard let normalized = Self.normalizedOrigin(from: baseURL) else {
            throw PairingError.invalidURL
        }
        let cleanedToken = token?.trimmingCharacters(in: .whitespacesAndNewlines)
        let profile = makeProfile(
            baseURL: normalized,
            token: (cleanedToken?.isEmpty == false) ? cleanedToken : nil,
            cookieHeader: nil,
            name: name
        )

        try await PairingClient.probeConnection(profile: profile)
        await connect(profile: profile)
        return activeProfile ?? profile
    }

    public func selectProfile(_ profile: ServerProfile) async {
        await connect(profile: profile)
    }

    public func removeProfile(_ id: UUID) async {
        profiles.removeAll { $0.id == id }
        let removedActive = activeProfile?.id == id

        if removedActive {
            if let fallback = profiles.first {
                await connect(profile: fallback)
            } else {
                await disconnect()
            }
        } else {
            persistCredentials()
        }
    }

    public func disconnect() async {
        connectionGeneration &+= 1
        cancelManagedTasks()

        let previousWS = wsClient
        wsClient = nil
        httpClient = nil
        activeProfile = nil
        connectionState = .disconnected
        isConnecting = false
        lastError = nil

        channelsStore.attach(httpClient: nil)
        conversationsStore.attach(httpClient: nil, wsClient: nil)
        searchStore.attach(httpClient: nil)
        expeditionsStore.attach(httpClient: nil)
        resetServerData()

        if let previousWS {
            await previousWS.disconnect()
        }

        persistCredentials()
    }

    public func reconnectNow() async {
        guard let wsClient else {
            if let activeProfile {
                await connect(profile: activeProfile)
            }
            return
        }
        await wsClient.reconnectNow()
        await refreshOverview()
        await refreshUnread()
    }

    // MARK: - Data Refresh

    public func refreshOverview() async {
        guard let httpClient else { return }
        let generation = connectionGeneration
        do {
            let roster = try await httpClient.fetchOverview()
            guard connectionGeneration == generation else { return }
            workspaces = roster
            if let currentId = selectedWorkspaceId,
               roster.contains(where: { $0.id == currentId }) {
                // Keep existing selection.
            } else {
                selectedWorkspaceId = roster.first?.id
            }
        } catch {
            guard connectionGeneration == generation else { return }
            if case BuddiesHTTPError.unauthorized = error {
                connectionState = .authFailed
            }
            lastError = error.localizedDescription
        }
    }

    public func refreshUnread() async {
        guard let httpClient else { return }
        unreadRequest &+= 1
        let request = unreadRequest
        do {
            let rows = try await httpClient.fetchUnread()
            guard request == unreadRequest, self.httpClient === httpClient, !Task.isCancelled else { return }
            unreadByWorkspace = Dictionary(uniqueKeysWithValues: rows.map { ($0.workspaceId, $0) })
            // Reconcile even after a missed socket event. A truncated unread-only page cannot
            // contain more than its loaded limit, regardless of the server badge.
            let changed = rows.compactMap { row -> ThreadScope? in
                let scope = ThreadScope.project(row.workspaceId)
                guard let page = channelsStore.followedPages[scope] else { return nil }
                let expected = page.more ? min(row.unreadThreads, page.threads.count) : row.unreadThreads
                return page.threads.count(where: \.isUnread) == expected ? nil : scope
            }
            await channelsStore.loadFollowedThreads(scopes: changed)
        } catch {
            guard request == unreadRequest, self.httpClient === httpClient, !Task.isCancelled else { return }
            if case BuddiesHTTPError.unauthorized = error {
                connectionState = .authFailed
            }
            lastError = error.localizedDescription
        }
    }

    public func refreshCatalog() async {
        guard let httpClient else { return }
        let generation = connectionGeneration
        do {
            let catalog = try await httpClient.fetchProviderCatalog()
            guard connectionGeneration == generation else { return }
            providerCatalog = catalog
        } catch {
            guard connectionGeneration == generation else { return }
            if case BuddiesHTTPError.unauthorized = error {
                lastError = error.localizedDescription
            }
        }
    }

    /// Loads active `colorPalette` from `/api/settings` and custom palettes from `/api/custom-palettes`.
    public func refreshThemeSettings() async {
        guard let httpClient else { return }
        let generation = connectionGeneration
        async let settingsResult: ServerSettings? = try? httpClient.fetchSettings()
        async let palettesResult: [String: Palette16]? = try? httpClient.fetchCustomPalettes()
        let (settings, palettes) = await (settingsResult, palettesResult)
        guard connectionGeneration == generation else { return }
        if let palettes {
            customPalettes = palettes
        }
        if let key = settings?.colorPalette?.trimmingCharacters(in: .whitespacesAndNewlines),
           !key.isEmpty {
            serverColorPaletteKey = key
        }
    }

    /// Persists a selected desktop palette key back to `/api/settings` so desktop and native stay unified.
    public func setColorPalette(_ key: String) async {
        serverColorPaletteKey = key
        guard let httpClient else { return }
        _ = try? await httpClient.saveSettings(ServerSettings(colorPalette: key))
    }

    /// All available palettes (desktop built-ins merged with server custom palettes).
    public var allPalettes: [String: Palette16] {
        Palette16.builtIn.merging(customPalettes) { _, custom in custom }
    }

    public func selectWorkspace(_ id: String) {
        selectedWorkspaceId = id
    }

    // MARK: - URL & Lookup Helpers

    public func authenticatedWebURL(forPath path: String) -> URL? {
        httpClient?.authenticatedURL(forPath: path)
    }

    public func mediaURL(for serverPath: String) -> URL? {
        httpClient?.mediaURL(for: serverPath)
    }

    public func buddy(for id: String) -> Buddy? {
        for workspace in workspaces {
            if let match = workspace.buddies.first(where: { $0.id == id }) {
                return match
            }
        }
        return nil
    }

    public func workspace(for id: String) -> WorkspaceRoster? {
        workspaces.first(where: { $0.id == id })
    }

    // MARK: - WebSocket Routing

    private func handleConnectionState(_ state: WebSocketConnectionState) {
        let previous = connectionState
        connectionState = state

        switch state {
        case .connected:
            isConnecting = false
            if previous != .connected && previous != .connecting && previous != .disconnected {
                scheduleOverviewAndUnreadRefresh()
            }
        case .authFailed:
            isConnecting = false
            lastError = "Authentication failed. Please re-pair or update your access key."
        case .protocolOutdated(let serverVersion):
            isConnecting = false
            lastError = "Server protocol v\(serverVersion) requires an app update."
        case .disconnected:
            isConnecting = false
        case .connecting, .reconnecting:
            break
        }
    }

    private func handleServerFrame(_ frame: ServerFrame) async {
        switch frame {
        case .hello(let payload):
            defaultCwd = payload.defaultCwd
            archivedBuddyIds = Set(payload.archivedBuddyIds)
            await conversationsStore.handleServerFrame(frame)
        case .buddy(let buddyFrame):
            await channelsStore.handleBuddyFrame(buddyFrame)
            switch buddyFrame {
            case .buddyArchived(let buddyId):
                archivedBuddyIds.insert(buddyId)
                scheduleOverviewAndUnreadRefresh()
            case .buddiesChanged:
                scheduleOverviewAndUnreadRefresh()
            case .channelChanged:
                scheduleUnreadRefresh()
            }
        case .error(let message):
            lastError = message
            await conversationsStore.handleServerFrame(frame)
        default:
            await conversationsStore.handleServerFrame(frame)
        }
    }

    private func scheduleOverviewAndUnreadRefresh() {
        overviewRefreshTask?.cancel()
        let generation = connectionGeneration
        overviewRefreshTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(150))
            } catch {
                return
            }
            guard !Task.isCancelled, let self, self.connectionGeneration == generation else { return }
            async let overview: Void = self.refreshOverview()
            async let unreadFetch: Void = self.refreshUnread()
            _ = await (overview, unreadFetch)
        }
    }

    private func scheduleUnreadRefresh() {
        unreadRefreshTask?.cancel()
        let generation = connectionGeneration
        unreadRefreshTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(200))
            } catch {
                return
            }
            guard !Task.isCancelled, let self, self.connectionGeneration == generation else { return }
            await self.refreshUnread()
        }
    }

    private func cancelManagedTasks() {
        stateTask?.cancel()
        stateTask = nil
        frameTask?.cancel()
        frameTask = nil
        overviewRefreshTask?.cancel()
        overviewRefreshTask = nil
        unreadRefreshTask?.cancel()
        unreadRefreshTask = nil
    }

    private func resetServerData() {
        workspaces = []
        selectedWorkspaceId = nil
        unreadByWorkspace = [:]
        providerCatalog = nil
        serverColorPaletteKey = nil
        customPalettes = [:]
        archivedBuddyIds = []
        defaultCwd = ""
        channelsStore.clearAll()
        conversationsStore.clearAll()
        searchStore.clear()
        expeditionsStore.clearAll()
    }

    // MARK: - Profile Persistence Helpers

    private func makeProfile(
        baseURL: URL,
        token: String?,
        cookieHeader: String?,
        name: String?
    ) -> ServerProfile {
        let normalized = Self.normalizedOrigin(from: baseURL) ?? baseURL
        let existing = profiles.first { Self.normalizedOrigin(from: $0.baseURL) == normalized }
        let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let defaultName = existing?.name ?? Self.defaultDisplayName(for: normalized)
        let resolvedName = (trimmedName?.isEmpty == false) ? trimmedName! : defaultName

        return ServerProfile(
            id: existing?.id ?? UUID(),
            name: resolvedName,
            baseURL: normalized,
            token: token,
            cookieHeader: cookieHeader,
            lastConnectedAt: Date()
        )
    }

    private func upsertProfile(_ profile: ServerProfile) {
        if let index = profiles.firstIndex(where: { $0.id == profile.id }) {
            profiles[index] = profile
        } else {
            profiles.append(profile)
        }
    }

    private func persistCredentials() {
        do {
            try credentials.saveProfiles(profiles)
            try credentials.setActiveProfileId(activeProfile?.id)
        } catch {
            lastError = error.localizedDescription
        }
    }

    private static func normalizedOrigin(from url: URL) -> URL? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty else {
            return nil
        }
        var origin = URLComponents()
        origin.scheme = scheme
        origin.host = host
        origin.port = components.port
        return origin.url
    }

    private static func defaultDisplayName(for baseURL: URL) -> String {
        guard let host = baseURL.host else { return baseURL.absoluteString }
        if let port = baseURL.port {
            return "\(host):\(port)"
        }
        return host
    }
}
