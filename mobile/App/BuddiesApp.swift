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
                galleryContent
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
    private var galleryContent: some View {
        switch config.screen {
        case .onboarding:
            NavigationStack {
                PairingOnboardingView(connection: connection)
            }

        case .home, .channels, .threads, .projectThreads, .dictationHome:
            RootTabView(connection: connection, preferences: preferences, voice: voice)
                .onAppear {
                    if config.screen == .dictationHome {
                        voice.debugPreviewDictation(
                            .listening,
                            audioLevel: 0.68,
                            waveformStyle: debugWaveformStyleOverride(),
                            confirmedTranscript: "Unify the voice composer with a full-bleed shader waveform",
                            volatileTranscript: "and send straight from dictation"
                        )
                    } else if config.screen == .threads,
                              ProcessInfo.processInfo.arguments.contains("--debug-dictate")
                    {
                        voice.debugPreviewDictation(
                            .listening,
                            audioLevel: 0.66,
                            waveformStyle: debugWaveformStyleOverride(),
                            confirmedTranscript: "Flush bottom half of the thread card",
                            volatileTranscript: "with zero double-nested box"
                        )
                    }
                }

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

        case .thread, .dictationListening, .dictationDownloading:
            NavigationStack {
                ThreadView(
                    channelId: PreviewFixtures.channelDesignId,
                    rootPostId: PreviewFixtures.threadRootPostId,
                    workspaceId: PreviewFixtures.workspaceId,
                    connection: connection,
                    voice: voice
                )
            }
            .onAppear {
                // Dictation screens: inject the composer's dictation state; the real engines never start.
                switch config.screen {
                case .dictationListening:
                    voice.debugPreviewDictation(
                        .listening,
                        audioLevel: 0.66,
                        waveformStyle: debugWaveformStyleOverride(),
                        confirmedTranscript: "Let's ship the unified voice composer so one tap sends",
                        volatileTranscript: "without needing insert first"
                    )
                case .dictationDownloading:
                    voice.debugPreviewDictation(
                        .preparing,
                        waveformStyle: debugWaveformStyleOverride(),
                        downloadFraction: 0.14,
                        totalBytes: 622_000_000
                    )
                default:
                    break
                }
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
    private func debugWaveformStyleOverride() -> VoiceWaveformStyle? {
        let args = ProcessInfo.processInfo.arguments
        guard let idx = args.firstIndex(of: "--debug-shader"), idx + 1 < args.count else {
            return nil
        }
        return VoiceWaveformStyle(rawValue: args[idx + 1])
    }
}
#endif
