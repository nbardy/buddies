import BuddiesCore
import BuddiesVoice
import BuddiesWire
import SwiftUI

#if os(iOS)
private struct ShowThreadsKey: EnvironmentKey {
    static let defaultValue: @MainActor @Sendable () -> Void = {}
}

extension EnvironmentValues {
    var showThreads: @MainActor @Sendable () -> Void {
        get { self[ShowThreadsKey.self] }
        set { self[ShowThreadsKey.self] = newValue }
    }
}
#endif

/// Primary top-level tabs in the native Buddies app.
public enum AppTab: String, CaseIterable, Hashable, Sendable, Identifiable {
    case home
    case channels
    case threads
    case expeditions
    case search

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .home: "Home"
        case .channels: "Channels"
        case .threads: "Threads"
        case .expeditions: "Expeditions"
        case .search: "Search"
        }
    }

    public var systemImage: String {
        switch self {
        case .home: "house"
        case .channels: "number"
        case .threads: "bubble.left.and.bubble.right"
        case .expeditions: "flag.2.crossed"
        case .search: "magnifyingglass"
        }
    }
}

/// Typed navigation routes pushed onto per-tab `NavigationStack`s.
public enum AppRoute: Hashable, Sendable {
    case channel(Channel, workspaceId: String)
    case thread(channelId: String, rootPostId: String, workspaceId: String)
    case threadsInbox(workspaceId: String)
    case conversation(id: String)
    case expeditions(workspaceId: String?)
    case expedition(id: String)
}

/// Parsed deep-link target produced by ``DeepLinkRouter``.
public enum DeepLinkDestination: Equatable, Sendable {
    case pair(urlString: String)
    case conversation(id: String)
    case channel(workspaceId: String, channelId: String, threadId: String?)
}

/// Pure parser for incoming `buddies://` and server-relative web deep links.
///
/// Wraps ``DeepLinkRoute/parse(_:)`` to preserve the narrower ``DeepLinkDestination`` contract
/// for pairing, chat, channel, and thread links.
public enum DeepLinkRouter {
    /// Parses supported pairing, chat, channel, and thread URLs.
    public static func parse(_ url: URL) -> DeepLinkDestination? {
        guard let route = DeepLinkRoute.parse(url) else {
            return nil
        }

        switch route {
        case .pair(let urlString):
            return .pair(urlString: urlString)
        case .chat(let id):
            return .conversation(id: id)
        case .channel(let workspaceId, let channelId):
            return .channel(workspaceId: workspaceId, channelId: channelId, threadId: nil)
        case .thread(let workspaceId, let channelId, let rootId, _):
            return .channel(workspaceId: workspaceId, channelId: channelId, threadId: rootId)
        case .chats,
             .channelsIndex,
             .workspaceChannels,
             .workspaceHome,
             .workspaceThreads,
             .workspaceExpeditions,
             .task,
             .dm,
             .workers,
             .workspaceActivity,
             .buddyDirectory,
             .buddy,
             .expeditions,
             .expedition:
            return nil
        }
    }
}

/// Root view managing authentication gating, 4-tab navigation, settings, voice sync,
/// scene lifecycle reconnection, and deep links.
public struct RootTabView: View {
    private let connection: AppConnectionStore
    private let preferences: PreferencesStore
    private let voice: VoiceCoordinator

    @Environment(\.scenePhase) private var scenePhase

    @State private var selectedTab: AppTab = .home
    @State private var homePath = NavigationPath()
    @State private var channelsPath = NavigationPath()
    @State private var threadsPath = NavigationPath()
    @State private var expeditionsPath = NavigationPath()
    @State private var searchPath = NavigationPath()
    @State private var showSettings = false
    @State private var channelNavGeneration: UInt64 = 0

    public init(
        connection: AppConnectionStore,
        preferences: PreferencesStore,
        voice: VoiceCoordinator
    ) {
        self.connection = connection
        self.preferences = preferences
        self.voice = voice
        #if DEBUG
        // Exercise the production shell, badges and navigation in the simulator gallery.
        if let screen = DebugGalleryLaunchConfig.parse()?.screen {
            switch screen {
            case .threads: _selectedTab = State(initialValue: .threads)
            case .projectThreads:
                var path = NavigationPath()
                path.append(AppRoute.threadsInbox(workspaceId: PreviewFixtures.workspaceId))
                _channelsPath = State(initialValue: path)
                _selectedTab = State(initialValue: .channels)
            case .channels: _selectedTab = State(initialValue: .channels)
            default: break
            }
        }
        #endif
    }

    private var activePaletteKey: String {
        if let serverKey = connection.serverColorPaletteKey, !serverKey.isEmpty {
            return serverKey
        }
        return preferences.paletteKey
    }

    private var activePalette: Palette16 {
        let key = activePaletteKey
        return connection.customPalettes[key]
            ?? preferences.cachedCustomPalettes[key]
            ?? Palette16.builtIn[key]
            ?? .dracula
    }

    private var resolvedTheme: ResolvedTheme {
        ResolvedTheme(key: activePaletteKey, palette: activePalette)
    }

    public var body: some View {
        let theme = resolvedTheme
        Group {
            if connection.isAuthenticated {
                authenticatedTabView(theme: theme)
                    .modifier(DeepLinkURLObserver(handler: handleOpenURL))
                    .presentsBuddiesDestinations(connection: connection, voice: voice)
                    #if os(iOS)
                    // Applied outside `presentsBuddiesDestinations` so ThreadView opened in a
                    // destination sheet (Expedition Chat, Home mention, Activity, deep link)
                    // still switches back to the Threads tab when archived.
                    .environment(\.showThreads, {
                        // A thread opened from another tab can have a different thread behind it in Threads.
                        if !threadsPath.isEmpty { threadsPath = NavigationPath() }
                        selectedTab = .threads
                    })
                    #endif
            } else {
                NavigationStack {
                    PairingOnboardingView(connection: connection)
                }
                .onOpenURL { url in
                    handleOpenURL(url, openDestination: OpenBuddiesDestination { _ in })
                }
            }
        }
        .environment(\.buddiesTheme, theme)
        .preferredColorScheme(effectiveColorScheme(for: theme))
        .tint(theme.primary)
        .animation(.easeInOut(duration: 0.22), value: activePaletteKey)
        .onAppear {
            BuddiesTheme.apply(key: activePaletteKey, palette: activePalette)
            syncPreferencesToVoice()
        }
        .task(priority: .utility) {
            // The first launch of a new build re-specializes the dictation model (minutes on the
            // Neural Engine); do it now rather than on the first mic tap.
            syncPreferencesToVoice()
            if preferences.useOnDeviceSTT {
                await voice.warmDictationAfterInstall()
            }
        }
        .onChange(of: activePaletteKey) { _, newKey in
            BuddiesTheme.apply(key: newKey, palette: activePalette)
        }
        .onChange(of: connection.serverColorPaletteKey) { _, newKey in
            if let newKey, !newKey.isEmpty, preferences.paletteKey != newKey {
                preferences.paletteKey = newKey
            }
            BuddiesTheme.apply(key: activePaletteKey, palette: activePalette)
        }
        .onChange(of: connection.customPalettes) { _, newCustom in
            if !newCustom.isEmpty {
                preferences.cachedCustomPalettes = newCustom
            }
            BuddiesTheme.apply(key: activePaletteKey, palette: activePalette)
        }
        .onChange(of: preferences.paletteKey) { _, _ in
            BuddiesTheme.apply(key: activePaletteKey, palette: activePalette)
        }
        .onChange(of: preferences.kokoroVoiceId) { _, _ in
            syncPreferencesToVoice()
        }
        .onChange(of: preferences.kokoroSpeed) { _, _ in
            syncPreferencesToVoice()
        }
        .onChange(of: preferences.parakeetModelVersion) { _, _ in
            syncPreferencesToVoice()
        }
        .onChange(of: preferences.voiceWaveformStyle) { _, _ in
            syncPreferencesToVoice()
        }
        .onChange(of: scenePhase) { _, newPhase in
            handleScenePhaseChange(newPhase)
        }
        .sheet(isPresented: $showSettings) {
            NavigationStack {
                SettingsView(
                    connection: connection,
                    preferences: preferences,
                    voice: voice
                )
                .toolbar {
                    #if os(iOS)
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Done") {
                            showSettings = false
                        }
                        .fontWeight(.semibold)
                    }
                    #else
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") {
                            showSettings = false
                        }
                    }
                    #endif
                }
            }
            .environment(\.buddiesTheme, theme)
            .preferredColorScheme(effectiveColorScheme(for: theme))
            .tint(theme.primary)
            .animation(.easeInOut(duration: 0.22), value: activePaletteKey)
            #if os(macOS)
            .frame(minWidth: 520, minHeight: 560)
            #endif
        }
    }

    // MARK: - Authenticated Shell

    private func authenticatedTabView(theme: ResolvedTheme) -> some View {
        TabView(selection: $selectedTab) {
            homeTab(theme: theme)
                .tag(AppTab.home)
                .tabItem {
                    Label(AppTab.home.title, systemImage: AppTab.home.systemImage)
                }

            channelsTab(theme: theme)
                .tag(AppTab.channels)
                .badge(connection.unreadChannelCount)
                .tabItem {
                    Label(AppTab.channels.title, systemImage: AppTab.channels.systemImage)
                }

            tabNavigationStack(path: $threadsPath, tab: .threads, theme: theme) {
                ThreadsInboxView(connection: connection, voice: voice)
                    .toolbar { settingsToolbarItem }
            }
            .tag(AppTab.threads)
            .badge(connection.unreadThreadCount)
            .tabItem {
                Label(AppTab.threads.title, systemImage: AppTab.threads.systemImage)
            }

            expeditionsTab(theme: theme)
                .tag(AppTab.expeditions)
                .badge(connection.expeditionsStore.needsAttentionCount)
                .tabItem {
                    Label(AppTab.expeditions.title, systemImage: AppTab.expeditions.systemImage)
                }

            searchTab(theme: theme)
                .tag(AppTab.search)
                .tabItem {
                    Label(AppTab.search.title, systemImage: AppTab.search.systemImage)
                }
        }
        #if os(iOS)
        .toolbarBackground(theme.paneBase, for: .tabBar)
        .toolbarBackground(.visible, for: .tabBar)
        .toolbarColorScheme(theme.colorScheme, for: .tabBar)
        #else
        .background(theme.paneBase)
        #endif
    }

    private func homeTab(theme: ResolvedTheme) -> some View {
        tabNavigationStack(path: $homePath, tab: .home, theme: theme) {
            WorkspaceHomeView(
                connection: connection,
                voice: voice,
                onOpenChannel: { channel in
                    let wsId = resolvedWorkspaceId(for: channel)
                    push(.channel(channel, workspaceId: wsId), on: .home)
                },
                onOpenConversation: { conversationId in
                    push(.conversation(id: conversationId), on: .home)
                },
                onOpenSettings: {
                    showSettings = true
                }
            )
        }
    }

    private func channelsTab(theme: ResolvedTheme) -> some View {
        tabNavigationStack(path: $channelsPath, tab: .channels, theme: theme) {
            ChannelListView(
                connection: connection,
                voice: voice,
                onSelectChannel: { channel in
                    let wsId = resolvedWorkspaceId(for: channel)
                    push(.channel(channel, workspaceId: wsId), on: .channels)
                },
                onSelectThreads: {
                    push(.threadsInbox(workspaceId: activeWorkspaceId), on: .channels)
                },
                onOpenBuddyDM: { buddy in
                    openBuddyDirect(buddy, on: .channels)
                }
            )
            .toolbar {
                settingsToolbarItem
            }
        }
    }

    private func expeditionsTab(theme: ResolvedTheme) -> some View {
        tabNavigationStack(path: $expeditionsPath, tab: .expeditions, theme: theme) {
            ExpeditionsListView(connection: connection)
                .toolbar {
                    settingsToolbarItem
                }
        }
    }
    private func searchTab(theme: ResolvedTheme) -> some View {
        tabNavigationStack(path: $searchPath, tab: .search, theme: theme) {
            SearchScreenView(
                connection: connection,
                onOpenChannel: { channel in
                    let wsId = resolvedWorkspaceId(for: channel)
                    push(.channel(channel, workspaceId: wsId), on: .search)
                },
                onOpenThread: { channelId, rootPostId in
                    push(
                        .thread(
                            channelId: channelId,
                            rootPostId: rootPostId,
                            workspaceId: activeWorkspaceId
                        ),
                        on: .search
                    )
                }
            )
            .toolbar {
                settingsToolbarItem
            }
        }
    }

    private func tabNavigationStack<Content: View>(
        path: Binding<NavigationPath>,
        tab: AppTab,
        theme: ResolvedTheme,
        @ViewBuilder root: () -> Content
    ) -> some View {
        NavigationStack(path: path) {
            root()
                .navigationDestination(for: AppRoute.self) { route in
                    destinationView(for: route, tab: tab)
                }
        }
        #if os(iOS)
        .toolbarBackground(theme.paneBase, for: .tabBar)
        .toolbarBackground(.visible, for: .tabBar)
        .toolbarColorScheme(theme.colorScheme, for: .tabBar)
        #endif
        .safeAreaInset(edge: .bottom, spacing: 0) {
            MiniVoicePlayerBar(voice: voice)
        }
    }

    @ViewBuilder
    private func destinationView(for route: AppRoute, tab: AppTab) -> some View {
        switch route {
        case .channel(let channel, let workspaceId):
            ChannelFeedView(
                channel: channel,
                workspaceId: workspaceId,
                connection: connection,
                voice: voice,
                onOpenThread: { post in
                    push(
                        .thread(
                            channelId: post.channelId,
                            rootPostId: post.rootId ?? post.id,
                            workspaceId: workspaceId
                        ),
                        on: tab
                    )
                }
            )
            .hidesTabBarImmersively()
        case .thread(let channelId, let rootPostId, let workspaceId):
            ThreadView(
                channelId: channelId,
                rootPostId: rootPostId,
                workspaceId: workspaceId,
                connection: connection,
                voice: voice
            )
            .hidesTabBarImmersively()
        case .threadsInbox(let workspaceId):
            ThreadsInboxView(connection: connection, workspaceId: workspaceId, voice: voice)
        case .conversation(let conversationId):
            ConversationDetailView(
                conversationId: conversationId,
                connection: connection,
                voice: voice,
                onOpenConversation: { push(.conversation(id: $0), on: tab) }
            )
            .hidesTabBarImmersively()
        case .expeditions(let workspaceId):
            ExpeditionsListView(
                connection: connection,
                initialScope: workspaceId != nil ? .thisProject : .running
            )
        case .expedition(let id):
            ExpeditionDetailView(expeditionId: id, connection: connection)
        }
    }

    @ToolbarContentBuilder
    private var settingsToolbarItem: some ToolbarContent {
        ToolbarItem(placement: .buddiesTrailing) {
            settingsButton
        }
    }

    private var settingsButton: some View {
        Button {
            showSettings = true
        } label: {
            Image(systemName: "gearshape")
        }
        .accessibilityLabel("Settings")
    }

    // MARK: - Navigation & Deep Links

    private var activeWorkspaceId: String {
        connection.selectedWorkspace?.id ?? connection.workspaces.first?.id ?? ""
    }

    private func resolvedWorkspaceId(for channel: Channel) -> String {
        channel.workspaceId.isEmpty ? activeWorkspaceId : channel.workspaceId
    }

    private func effectiveColorScheme(for theme: ResolvedTheme) -> ColorScheme? {
        switch preferences.colorScheme {
        case .system: theme.colorScheme
        case .light: .light
        case .dark: .dark
        }
    }

    private func push(_ route: AppRoute, on tab: AppTab) {
        switch tab {
        case .home:
            homePath.append(route)
        case .channels:
            channelsPath.append(route)
        case .threads:
            threadsPath.append(route)
        case .expeditions:
            expeditionsPath.append(route)
        case .search:
            searchPath.append(route)
        }
    }

    private func openBuddyDirect(_ buddy: Buddy, on tab: AppTab) {
        Task {
            do {
                let opened = try await connection.channelsStore.openBuddyDirect(buddyId: buddy.id)
                push(.conversation(id: opened.conversationId), on: tab)
            } catch {
                connection.lastError = error.localizedDescription
            }
        }
    }

    private func handleOpenURL(_ url: URL, openDestination: OpenBuddiesDestination) {
        guard let route = DeepLinkRoute.parse(url) else { return }

        switch route {
        case .pair(let urlString):
            Task {
                do {
                    _ = try await connection.pair(rawInput: urlString)
                } catch {
                    connection.lastError = error.localizedDescription
                }
            }

        case .chat(let conversationId):
            guard connection.isAuthenticated else { return }
            push(.conversation(id: conversationId), on: selectedTab)

        case .chats(let done):
            guard connection.isAuthenticated else { return }
            openDestination(.chats(done: done))

        case .channelsIndex:
            guard connection.isAuthenticated else { return }
            channelNavGeneration &+= 1
            selectedTab = .channels
            if let workspaceId = mostRecentlyActiveWorkspaceId() {
                connection.selectWorkspace(workspaceId)
            }
            channelsPath = NavigationPath()

        case .workspaceChannels(let workspaceId):
            guard connection.isAuthenticated else { return }
            channelNavGeneration &+= 1
            selectedTab = .channels
            connection.selectWorkspace(workspaceId)
            channelsPath = NavigationPath()

        case .workspaceHome(let workspaceId):
            guard connection.isAuthenticated else { return }
            connection.selectWorkspace(workspaceId)
            selectedTab = .home
            homePath = NavigationPath()

        case .workspaceThreads(let workspaceId):
            guard connection.isAuthenticated else { return }
            channelNavGeneration &+= 1
            connection.selectWorkspace(workspaceId)
            selectedTab = .channels
            var nextPath = NavigationPath()
            nextPath.append(AppRoute.threadsInbox(workspaceId: workspaceId))
            channelsPath = nextPath

        case .workspaceExpeditions(let workspaceId, let expeditionId):
            guard connection.isAuthenticated else { return }
            connection.selectWorkspace(workspaceId)
            selectedTab = .expeditions
            var nextPath = NavigationPath()
            nextPath.append(AppRoute.expeditions(workspaceId: workspaceId))
            if let expeditionId {
                nextPath.append(AppRoute.expedition(id: expeditionId))
            }
            expeditionsPath = nextPath

        case .channel(let workspaceId, let channelId):
            navigateToChannel(
                workspaceId: workspaceId,
                channelId: channelId,
                threadId: nil,
                linkedPostId: nil,
                openDestination: openDestination
            )

        case .thread(let workspaceId, let channelId, let rootId, let linkedPostId):
            navigateToChannel(
                workspaceId: workspaceId,
                channelId: channelId,
                threadId: rootId,
                linkedPostId: linkedPostId,
                openDestination: openDestination
            )

        case .task(let workspaceId, _, let taskId):
            guard connection.isAuthenticated else { return }
            if let workspaceId {
                connection.selectWorkspace(workspaceId)
            }
            openDestination(.task(id: taskId))

        case .dm(let workspaceId, let conversationId):
            guard connection.isAuthenticated else { return }
            if let workspaceId {
                connection.selectWorkspace(workspaceId)
            }
            push(.conversation(id: conversationId), on: selectedTab)

        case .workers(let workspaceId, let buddyId):
            guard connection.isAuthenticated else { return }
            if let workspaceId {
                connection.selectWorkspace(workspaceId)
            }
            openDestination(.buddyWorkers(id: buddyId))

        case .workspaceActivity(let workspaceId):
            guard connection.isAuthenticated else { return }
            connection.selectWorkspace(workspaceId)
            openDestination(.workspaceActivity(workspaceId: workspaceId))

        case .buddyDirectory:
            guard connection.isAuthenticated else { return }
            openDestination(.buddyDirectory)

        case .buddy(let id, let tab):
            guard connection.isAuthenticated else { return }
            if let tab {
                openDestination(.buddyTab(id: id, tab: tab))
            } else {
                openDestination(.buddy(id: id))
            }

        case .expeditions:
            guard connection.isAuthenticated else { return }
            selectedTab = .expeditions
            expeditionsPath = NavigationPath()

        case .expedition(let id):
            guard connection.isAuthenticated else { return }
            selectedTab = .expeditions
            var nextPath = NavigationPath()
            nextPath.append(AppRoute.expedition(id: id))
            expeditionsPath = nextPath
        }
    }

    private func navigateToChannel(
        workspaceId: String,
        channelId: String,
        threadId: String?,
        linkedPostId: String?,
        openDestination: OpenBuddiesDestination
    ) {
        guard connection.isAuthenticated else { return }
        channelNavGeneration &+= 1
        let generation = channelNavGeneration
        selectedTab = .channels
        connection.selectWorkspace(workspaceId)

        if let existing = connection.channelsStore.channels(for: workspaceId).first(where: { $0.id == channelId }) {
            var nextPath = NavigationPath()
            nextPath.append(AppRoute.channel(existing, workspaceId: workspaceId))
            if let threadId {
                if let linkedPostId {
                    channelsPath = nextPath
                    openDestination(.thread(channelId: channelId, rootId: threadId, linkedPostId: linkedPostId))
                    return
                }
                nextPath.append(AppRoute.thread(channelId: channelId, rootPostId: threadId, workspaceId: workspaceId))
            }
            channelsPath = nextPath
            return
        }

        // Load workspace channels first so ChannelFeedView sits beneath ThreadView on Back.
        Task {
            await connection.channelsStore.loadChannels(workspaceId: workspaceId)
            guard channelNavGeneration == generation else { return }

            var nextPath = NavigationPath()
            if let loaded = connection.channelsStore.channels(for: workspaceId).first(where: { $0.id == channelId }) {
                nextPath.append(AppRoute.channel(loaded, workspaceId: workspaceId))
            }
            if let threadId {
                if let linkedPostId {
                    if !nextPath.isEmpty {
                        channelsPath = nextPath
                    }
                    openDestination(.thread(channelId: channelId, rootId: threadId, linkedPostId: linkedPostId))
                    return
                }
                nextPath.append(AppRoute.thread(channelId: channelId, rootPostId: threadId, workspaceId: workspaceId))
            }
            if !nextPath.isEmpty {
                channelsPath = nextPath
            }
        }
    }

    /// Mirrors `overviewWorkspaces` in `client/src/components/buddies/workspace-order.ts`.
    private func mostRecentlyActiveWorkspaceId() -> String? {
        guard !connection.workspaces.isEmpty else { return nil }
        var lastActiveByWorkspace: [String: Double] = [:]
        for row in connection.conversationsStore.rows {
            if case .buddy(_, let workspaceId, _) = row.kind {
                let previous = lastActiveByWorkspace[workspaceId] ?? 0
                if row.activityAt > previous {
                    lastActiveByWorkspace[workspaceId] = row.activityAt
                }
            }
        }
        return connection.workspaces.min { lhs, rhs in
            let lhsActivity = lastActiveByWorkspace[lhs.id] ?? 0
            let rhsActivity = lastActiveByWorkspace[rhs.id] ?? 0
            if lhsActivity != rhsActivity {
                return lhsActivity > rhsActivity
            }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }?.id
    }

    // MARK: - Sync & Lifecycle

    private func syncPreferencesToVoice() {
        voice.selectedVoiceId = preferences.kokoroVoiceId
        voice.playbackSpeed = preferences.kokoroSpeed
        if let choice = ParakeetModelChoice(rawValue: preferences.parakeetModelVersion) {
            voice.parakeetVersion = choice
        }
        if let style = VoiceWaveformStyle(rawValue: preferences.voiceWaveformStyle) {
            voice.waveformStyle = style
        }
    }

    private func handleScenePhaseChange(_ newPhase: ScenePhase) {
        guard newPhase == .active, connection.isAuthenticated else { return }
        switch connection.connectionState {
        case .disconnected, .reconnecting:
            Task {
                await connection.reconnectNow()
            }
        case .connected:
            Task { await connection.refreshUnread() }
        case .connecting, .authFailed, .protocolOutdated:
            break
        }
    }
}

private struct DeepLinkURLObserver: ViewModifier {
    @Environment(\.openDestination) private var openDestination
    let handler: @MainActor (URL, OpenBuddiesDestination) -> Void

    func body(content: Content) -> some View {
        content.onOpenURL { url in
            handler(url, openDestination)
        }
    }
}

private extension View {
    @ViewBuilder
    func hidesTabBarImmersively() -> some View {
        #if os(iOS)
        toolbar(.hidden, for: .tabBar)
        #else
        self
        #endif
    }
}
