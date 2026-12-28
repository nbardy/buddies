import BuddiesCore
import BuddiesUI
import BuddiesVoice
import BuddiesWire
import SwiftUI

@main
public struct BuddiesApp: App {
    @State private var connection: AppConnectionStore
    @State private var preferences = PreferencesStore()
    @State private var voice = VoiceCoordinator()

    public init() {
        VoiceModelRegistry.configureDefaultMirrorIfNeeded()
        #if DEBUG
        if DebugGalleryLaunchConfig.parse() != nil {
            _connection = State(initialValue: AppConnectionStore(credentials: PreviewCredentialStore()))
            return
        }
        #endif
        _connection = State(initialValue: AppConnectionStore())
    }

    public var body: some Scene {
        WindowGroup {
            #if DEBUG
            if let galleryConfig = DebugGalleryLaunchConfig.parse() {
                DebugGalleryRootView(
                    config: galleryConfig,
                    connection: connection,
                    preferences: preferences,
                    voice: voice
                )
            } else {
                normalRootView
            }
            #else
            normalRootView
            #endif
        }
    }

    private var normalRootView: some View {
        RootTabView(
            connection: connection,
            preferences: preferences,
            voice: voice
        )
        .task {
            await connection.bootstrap()
        }
    }
}

#if DEBUG
/// Screenshot-showcase root view launched only when `--debug-gallery <screen>` is passed.
private struct DebugGalleryRootView: View {
    let config: DebugGalleryLaunchConfig
    let connection: AppConnectionStore
    let preferences: PreferencesStore
    let voice: VoiceCoordinator

    @State private var previewServer: PreviewLoopbackServer?
    @State private var isHydrated = false

    private var activePalette: Palette16 {
        let key = config.paletteKey
        return connection.customPalettes[key]
            ?? preferences.cachedCustomPalettes[key]
            ?? PreviewFixtures.customPalettes[key]
            ?? Palette16.builtIn[key]
            ?? .dracula
    }

    private var resolvedTheme: ResolvedTheme {
        ResolvedTheme(key: config.paletteKey, palette: activePalette)
    }

    var body: some View {
        let theme = resolvedTheme
        Group {
            if config.screen == .onboarding || isHydrated {
                galleryContent(theme: theme)
            } else {
                theme.paneCenter.ignoresSafeArea()
            }
        }
        .environment(\.buddiesTheme, theme)
        .preferredColorScheme(theme.colorScheme)
        .tint(theme.primary)
        .onAppear {
            BuddiesTheme.apply(key: config.paletteKey, palette: activePalette)
        }
        .task {
            BuddiesTheme.apply(key: config.paletteKey, palette: activePalette)
            let server = await PreviewFixtures.bootstrapGallery(
                connection: connection,
                preferences: preferences,
                config: config
            )
            previewServer = server
            isHydrated = true
        }
    }

    @ViewBuilder
    private func galleryContent(theme: ResolvedTheme) -> some View {
        switch config.screen {
        case .onboarding:
            NavigationStack {
                PairingOnboardingView(connection: connection)
            }

        case .home:
            galleryTabShell(selectedTab: .home, theme: theme)

        case .channels:
            galleryTabShell(selectedTab: .channels, theme: theme)

        case .chats:
            galleryTabShell(selectedTab: .chats, theme: theme)

        case .channel:
            NavigationStack {
                ChannelFeedView(
                    channel: PreviewFixtures.channelDesign,
                    workspaceId: PreviewFixtures.workspaceId,
                    connection: connection,
                    voice: voice,
                    onOpenThread: { _ in }
                )
            }

        case .thread:
            NavigationStack {
                ThreadView(
                    channelId: PreviewFixtures.channelDesignId,
                    rootPostId: PreviewFixtures.threadRootPostId,
                    workspaceId: PreviewFixtures.workspaceId,
                    connection: connection,
                    voice: voice
                )
            }

        case .chat:
            NavigationStack {
                ConversationDetailView(
                    conversationId: PreviewFixtures.streamingConversationId,
                    connection: connection,
                    voice: voice
                )
            }

        case .settings:
            NavigationStack {
                SettingsView(
                    connection: connection,
                    preferences: preferences,
                    voice: voice
                )
                .toolbar {
                    #if os(iOS)
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Done") {}
                            .fontWeight(.semibold)
                    }
                    #else
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") {}
                    }
                    #endif
                }
            }
        }
    }

    private func galleryTabShell(selectedTab: AppTab, theme: ResolvedTheme) -> some View {
        TabView(selection: .constant(selectedTab)) {
            NavigationStack {
                WorkspaceHomeView(
                    connection: connection,
                    voice: voice,
                    onOpenChannel: { _ in },
                    onOpenThread: { _, _ in },
                    onOpenConversation: { _ in },
                    onOpenSettings: {}
                )
            }
            .tag(AppTab.home)
            .tabItem { Label(AppTab.home.title, systemImage: AppTab.home.systemImage) }

            NavigationStack {
                ChannelListView(
                    connection: connection,
                    voice: voice,
                    onSelectChannel: { _ in },
                    onSelectThreads: {},
                    onOpenBuddyDM: { _ in }
                )
                .toolbar { settingsGearButton }
            }
            .tag(AppTab.channels)
            .badge(7)
            .tabItem { Label(AppTab.channels.title, systemImage: AppTab.channels.systemImage) }

            NavigationStack {
                ConversationListView(
                    connection: connection,
                    voice: voice,
                    onSelectConversation: { _ in }
                )
                .toolbar { settingsGearButton }
            }
            .tag(AppTab.chats)
            .tabItem { Label(AppTab.chats.title, systemImage: AppTab.chats.systemImage) }

            NavigationStack {
                SearchScreenView(
                    connection: connection,
                    voice: voice,
                    onOpenChannel: { _ in },
                    onOpenThread: { _, _ in },
                    onOpenConversation: { _ in }
                )
                .toolbar { settingsGearButton }
            }
            .tag(AppTab.search)
            .tabItem { Label(AppTab.search.title, systemImage: AppTab.search.systemImage) }
        }
        #if os(iOS)
        .toolbarBackground(theme.paneBase, for: .tabBar)
        .toolbarBackground(.visible, for: .tabBar)
        .toolbarColorScheme(theme.colorScheme, for: .tabBar)
        #endif
    }

    @ToolbarContentBuilder
    private var settingsGearButton: some ToolbarContent {
        #if os(iOS)
        ToolbarItem(placement: .topBarTrailing) {
            Button {} label: {
                Image(systemName: "gearshape")
            }
            .accessibilityLabel("Settings")
        }
        #else
        ToolbarItem(placement: .automatic) {
            Button {} label: {
                Image(systemName: "gearshape")
            }
            .accessibilityLabel("Settings")
        }
        #endif
    }
}
#endif
