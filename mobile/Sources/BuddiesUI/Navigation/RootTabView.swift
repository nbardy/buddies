import BuddiesCore
import BuddiesVoice
import BuddiesWire
import SwiftUI

/// Primary top-level tabs in the native Buddies app.
public enum AppTab: String, CaseIterable, Hashable, Sendable, Identifiable {
    case home
    case channels
    case chats
    case search

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .home: "Home"
        case .channels: "Channels"
        case .chats: "Chats"
        case .search: "Search"
        }
    }

    public var systemImage: String {
        switch self {
        case .home: "house"
        case .channels: "number"
        case .chats: "bubble.left.and.bubble.right"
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
}

/// Parsed deep-link target produced by ``DeepLinkRouter``.
public enum DeepLinkDestination: Equatable, Sendable {
    case pair(urlString: String)
    case conversation(id: String)
    case channel(workspaceId: String, channelId: String, threadId: String?)
}

/// Pure parser for incoming `buddies://` and server-relative web deep links.
public enum DeepLinkRouter {
    /// Parses supported pairing, chat, channel, and thread URLs.
    ///
    /// Supported forms:
    /// - `buddies://pair?...` or `/__auth/pair?code=...` → `.pair(urlString:)`
    /// - `buddies://chat/<id>` or `/chat/<id>` → `.conversation(id:)`
    /// - `buddies://channels/<workspaceId>/<channelId>` or
    ///   `/buddies/workspaces/<ws>/channels?channel=<ch>&thread=<root>` → `.channel(workspaceId:channelId:threadId:)`
    public static func parse(_ url: URL) -> DeepLinkDestination? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }

        let scheme = components.scheme?.lowercased()
        let host = components.host?.lowercased()
        let segments = components.path
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
        let queryItems = components.queryItems ?? []

        // 1. Pairing deep links: buddies://pair?... or buddies:///pair?...
        if scheme == "buddies" {
            if host == "pair" || (host.isEmptyOrNil && segments.first?.lowercased() == "pair") {
                return .pair(urlString: url.absoluteString)
            }

            if host == "chat", let id = nonEmpty(segments.first) {
                return .conversation(id: id)
            }

            if host == "channels",
               segments.count >= 2,
               let workspaceId = nonEmpty(segments[0]),
               let channelId = nonEmpty(segments[1]) {
                let threadId = nonEmptyQueryValue("thread", in: queryItems)
                return .channel(workspaceId: workspaceId, channelId: channelId, threadId: threadId)
            }
        }

        // 2. HTTP(S) or path-only pairing link: /__auth/pair?code=...
        let normalizedPath = components.path.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if normalizedPath == "__auth/pair" || normalizedPath.hasSuffix("/__auth/pair") {
            if nonEmptyQueryValue("code", in: queryItems) != nil {
                return .pair(urlString: url.absoluteString)
            }
            return nil
        }

        // 3. Path-based chat link: /chat/<id> (also matches buddies:///chat/<id>)
        if segments.count >= 2,
           segments[0].lowercased() == "chat",
           let conversationId = nonEmpty(segments[1]) {
            return .conversation(id: conversationId)
        }

        // 4. Path-based channel/thread link: /buddies/workspaces/<ws>/channels?channel=<ch>&thread=<root>
        if segments.count >= 4,
           segments[0].lowercased() == "buddies",
           segments[1].lowercased() == "workspaces",
           segments[3].lowercased() == "channels",
           let workspaceId = nonEmpty(segments[2]),
           let channelId = nonEmptyQueryValue("channel", in: queryItems) {
            let threadId = nonEmptyQueryValue("thread", in: queryItems)
            return .channel(workspaceId: workspaceId, channelId: channelId, threadId: threadId)
        }

        return nil
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func nonEmptyQueryValue(_ name: String, in items: [URLQueryItem]) -> String? {
        guard let raw = items.first(where: { $0.name == name })?.value else {
            return nil
        }
        return nonEmpty(raw)
    }
}

private extension Optional where Wrapped == String {
    var isEmptyOrNil: Bool {
        self?.isEmpty ?? true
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
    @State private var chatsPath = NavigationPath()
    @State private var searchPath = NavigationPath()
    @State private var showSettings = false

    public init(
        connection: AppConnectionStore,
        preferences: PreferencesStore,
        voice: VoiceCoordinator
    ) {
        self.connection = connection
        self.preferences = preferences
        self.voice = voice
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
            } else {
                NavigationStack {
                    PairingOnboardingView(connection: connection)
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
        .onChange(of: scenePhase) { _, newPhase in
            handleScenePhaseChange(newPhase)
        }
        .onOpenURL { url in
            handleOpenURL(url)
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
                .badge(totalUnreadCount)
                .tabItem {
                    Label(AppTab.channels.title, systemImage: AppTab.channels.systemImage)
                }

            chatsTab(theme: theme)
                .tag(AppTab.chats)
                .tabItem {
                    Label(AppTab.chats.title, systemImage: AppTab.chats.systemImage)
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
                onOpenThread: { channelId, rootPostId in
                    push(
                        .thread(
                            channelId: channelId,
                            rootPostId: rootPostId,
                            workspaceId: activeWorkspaceId
                        ),
                        on: .home
                    )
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

    private func chatsTab(theme: ResolvedTheme) -> some View {
        tabNavigationStack(path: $chatsPath, tab: .chats, theme: theme) {
            ConversationListView(
                connection: connection,
                voice: voice,
                onSelectConversation: { conversationId in
                    push(.conversation(id: conversationId), on: .chats)
                }
            )
            .toolbar {
                settingsToolbarItem
            }
        }
    }

    private func searchTab(theme: ResolvedTheme) -> some View {
        tabNavigationStack(path: $searchPath, tab: .search, theme: theme) {
            SearchScreenView(
                connection: connection,
                voice: voice,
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
                },
                onOpenConversation: { conversationId in
                    push(.conversation(id: conversationId), on: .search)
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
        case .thread(let channelId, let rootPostId, let workspaceId):
            ThreadView(
                channelId: channelId,
                rootPostId: rootPostId,
                workspaceId: workspaceId,
                connection: connection,
                voice: voice
            )
        case .threadsInbox(let workspaceId):
            ThreadsInboxView(
                workspaceId: workspaceId,
                connection: connection,
                voice: voice,
                onOpenThread: { channelId, rootPostId in
                    push(
                        .thread(
                            channelId: channelId,
                            rootPostId: rootPostId,
                            workspaceId: workspaceId
                        ),
                        on: tab
                    )
                }
            )
        case .conversation(let conversationId):
            ConversationDetailView(
                conversationId: conversationId,
                connection: connection,
                voice: voice
            )
        }
    }

    @ToolbarContentBuilder
    private var settingsToolbarItem: some ToolbarContent {
        #if os(iOS)
        ToolbarItem(placement: .topBarTrailing) {
            settingsButton
        }
        #else
        ToolbarItem(placement: .automatic) {
            settingsButton
        }
        #endif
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

    private var totalUnreadCount: Int {
        guard let unread = connection.unread else { return 0 }
        return max(0, unread.requests + unread.unreadChannels + unread.unreadThreads)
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
        case .chats:
            chatsPath.append(route)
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

    private func handleOpenURL(_ url: URL) {
        guard let destination = DeepLinkRouter.parse(url) else { return }

        switch destination {
        case .pair(let urlString):
            Task {
                do {
                    _ = try await connection.pair(rawInput: urlString)
                } catch {
                    connection.lastError = error.localizedDescription
                }
            }

        case .conversation(let conversationId):
            guard connection.isAuthenticated else { return }
            selectedTab = .chats
            var nextPath = NavigationPath()
            nextPath.append(AppRoute.conversation(id: conversationId))
            chatsPath = nextPath

        case .channel(let workspaceId, let channelId, let threadId):
            guard connection.isAuthenticated else { return }
            selectedTab = .channels
            connection.selectWorkspace(workspaceId)

            if let existing = connection.channelsStore.channels(for: workspaceId).first(where: { $0.id == channelId }) {
                var nextPath = NavigationPath()
                nextPath.append(AppRoute.channel(existing, workspaceId: workspaceId))
                if let threadId {
                    nextPath.append(AppRoute.thread(channelId: channelId, rootPostId: threadId, workspaceId: workspaceId))
                }
                channelsPath = nextPath
                return
            }

            if let threadId {
                var nextPath = NavigationPath()
                nextPath.append(AppRoute.thread(channelId: channelId, rootPostId: threadId, workspaceId: workspaceId))
                channelsPath = nextPath
                return
            }

            Task {
                await connection.channelsStore.loadChannels(workspaceId: workspaceId)
                guard let loaded = connection.channelsStore.channels(for: workspaceId).first(where: { $0.id == channelId }) else {
                    return
                }
                var nextPath = NavigationPath()
                nextPath.append(AppRoute.channel(loaded, workspaceId: workspaceId))
                channelsPath = nextPath
            }
        }
    }

    // MARK: - Sync & Lifecycle

    private func syncPreferencesToVoice() {
        voice.selectedVoiceId = preferences.kokoroVoiceId
        voice.playbackSpeed = preferences.kokoroSpeed
        if let choice = ParakeetModelChoice(rawValue: preferences.parakeetModelVersion) {
            voice.parakeetVersion = choice
        }
    }

    private func handleScenePhaseChange(_ newPhase: ScenePhase) {
        guard newPhase == .active, connection.isAuthenticated else { return }
        switch connection.connectionState {
        case .disconnected, .reconnecting:
            Task {
                await connection.reconnectNow()
            }
        case .connected, .connecting, .authFailed, .protocolOutdated:
            break
        }
    }
}
