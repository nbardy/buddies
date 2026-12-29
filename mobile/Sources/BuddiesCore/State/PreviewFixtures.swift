#if DEBUG
import BuddiesWire
import CryptoKit
import Foundation
import Network
import os

// MARK: - Debug Gallery Launch Configuration

/// Supported screens for the `#if DEBUG` `--debug-gallery <screen>` showcase launch mode.
public enum DebugGalleryScreen: String, CaseIterable, Sendable {
    case onboarding
    case home
    case channels
    case channel
    case thread
    case threads
    case projectThreads = "projectthreads"
    case chat
    case settings
    /// Thread view with the unified dictation composer open: listening with live transcript.
    case dictationListening = "dictationlistening"
    /// Thread view with the unified dictation composer open: Fluid Speech Pro downloading, 14% of 622 MB.
    case dictationDownloading = "dictationdownloading"
    /// Home hero composer with the unified dictation surface open: verifies exact width parity.
    case dictationHome = "dictationhome"
}

/// Parsed command-line launch arguments for screenshot gallery mode.
public struct DebugGalleryLaunchConfig: Sendable, Equatable {
    public let screen: DebugGalleryScreen
    public let paletteKey: String

    public init(screen: DebugGalleryScreen, paletteKey: String) {
        self.screen = screen
        self.paletteKey = paletteKey
    }

    /// Reads `--debug-gallery <screen>` and optional `--debug-palette <key>` from process arguments.
    public static func parse(arguments: [String] = ProcessInfo.processInfo.arguments) -> DebugGalleryLaunchConfig? {
        guard let flagIndex = arguments.firstIndex(of: "--debug-gallery"),
              flagIndex + 1 < arguments.count else {
            return nil
        }
        let rawScreen = arguments[flagIndex + 1].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let screen = DebugGalleryScreen(rawValue: rawScreen) else {
            return nil
        }

        var paletteKey = Palette16.defaultKey
        if let paletteFlagIndex = arguments.firstIndex(of: "--debug-palette"),
           paletteFlagIndex + 1 < arguments.count {
            let candidate = arguments[paletteFlagIndex + 1].trimmingCharacters(in: .whitespacesAndNewlines)
            if !candidate.isEmpty {
                paletteKey = candidate
            }
        }
        return DebugGalleryLaunchConfig(screen: screen, paletteKey: paletteKey)
    }
}

// MARK: - In-Memory Credential Store (Never Touches Keychain)

/// Ephemeral `CredentialStoring` implementation used solely in `#if DEBUG` gallery mode.
public final class PreviewCredentialStore: CredentialStoring, Sendable {
    private let state: OSAllocatedUnfairLock<(profiles: [ServerProfile], activeId: UUID?)>

    public init(profiles: [ServerProfile] = [], activeProfileId: UUID? = nil) {
        self.state = OSAllocatedUnfairLock(initialState: (profiles, activeProfileId))
    }

    public func loadProfiles() throws -> [ServerProfile] {
        state.withLock { $0.profiles }
    }

    public func saveProfiles(_ profiles: [ServerProfile]) throws {
        state.withLock { $0.profiles = profiles }
    }

    public func activeProfileId() throws -> UUID? {
        state.withLock { $0.activeId }
    }

    public func setActiveProfileId(_ id: UUID?) throws {
        state.withLock { $0.activeId = id }
    }

    public func clearAll() throws {
        state.withLock { $0 = ([], nil) }
    }
}

// MARK: - Deterministic Preview Fixtures

/// Deterministic, realistic showcase data used for `#if DEBUG` screenshot captures.
public enum PreviewFixtures {
    public static let workspaceId = "ws_buddies"
    public static let workspaceName = "Buddies"
    public static let repoPath = "/Users/dev/git/buddies"

    public static let channelGeneralId = "ch_general"
    public static let channelDevId = "ch_buddies_dev"
    public static let channelDesignId = "ch_ui_design"
    public static let channelReleasesId = "ch_releases"

    public static let threadRootPostId = "post_design_root"
    public static let streamingConversationId = "conv_streaming_ui"
    public static let queuedConversationId = "conv_queued_oklch"

    public static let buddyUIId = "buddy_ui"
    public static let buddyDevLeadId = "buddy_dev_lead"
    public static let buddyProductLeadId = "buddy_prod_lead"
    public static let buddyVisualMathId = "buddy_visual_math"
    public static let buddyReleaseId = "buddy_release"

    // Fixed anchor date so relative timestamps stay consistent and legible.
    private static let nowDate = Date()

    private static func iso(minutesAgo: Double) -> String {
        BuddiesDateCoding.formatISO8601(nowDate.addingTimeInterval(-minutesAgo * 60))
    }

    private static func epochMs(minutesAgo: Double) -> Double {
        nowDate.addingTimeInterval(-minutesAgo * 60).timeIntervalSince1970 * 1000.0
    }

    // MARK: - Profiles (for Onboarding preview)

    public static let sampleSavedProfiles: [ServerProfile] = [
        ServerProfile(
            name: "MacBook Pro (Tailscale)",
            baseURL: URL(string: "https://macbook-pro.tailnet.ts.net")!,
            token: "preview-token-1",
            lastConnectedAt: nowDate.addingTimeInterval(-180)
        ),
        ServerProfile(
            name: "Studio Mac Mini (LAN)",
            baseURL: URL(string: "http://192.168.1.42:3000")!,
            token: "preview-token-2",
            lastConnectedAt: nowDate.addingTimeInterval(-86_400 * 2)
        ),
    ]

    // MARK: - Workspace & Buddies

    public static let buddies: [Buddy] = [
        Buddy(
            id: buddyUIId,
            workspaceId: workspaceId,
            slug: "ui-engineer",
            name: "Buddies UI Engineer",
            role: "Design System & SwiftUI",
            status: .active,
            provider: "claude",
            model: "claude-sonnet-5",
            reasoningEffort: "high",
            maxActiveRuns: 2,
            createdAt: iso(minutesAgo: 28_800)
        ),
        Buddy(
            id: buddyDevLeadId,
            workspaceId: workspaceId,
            slug: "dev-lead",
            name: "Buddies Development Lead",
            role: "Architecture & Delivery",
            status: .active,
            provider: "claude",
            model: "claude-opus-5",
            reasoningEffort: "high",
            maxActiveRuns: 3,
            createdAt: iso(minutesAgo: 40_000)
        ),
        Buddy(
            id: buddyProductLeadId,
            workspaceId: workspaceId,
            slug: "product-lead",
            name: "Product Development Lead",
            role: "Roadmap & Review",
            status: .active,
            provider: "codex",
            model: "gpt-6.3-astra",
            reasoningEffort: "medium",
            maxActiveRuns: 2,
            createdAt: iso(minutesAgo: 35_000)
        ),
        Buddy(
            id: buddyVisualMathId,
            workspaceId: workspaceId,
            slug: "visual-math",
            name: "Visual Math Architect",
            role: "OKLCH & Sigil Shaders",
            status: .active,
            provider: "gemini",
            model: "gemini-4-neon",
            reasoningEffort: "high",
            maxActiveRuns: 2,
            createdAt: iso(minutesAgo: 20_000)
        ),
        Buddy(
            id: buddyReleaseId,
            workspaceId: workspaceId,
            slug: "release-engineer",
            name: "Release Engineer",
            role: "CI, Simulator & TestFlight",
            status: .active,
            provider: "opencode",
            model: "claude-sonnet-5",
            reasoningEffort: "low",
            maxActiveRuns: 1,
            createdAt: iso(minutesAgo: 18_000)
        ),
    ]

    public static let workspace: WorkspaceRoster = WorkspaceRoster(
        folders: [repoPath],
        repositoryIdentity: "github.com/bardy/buddies",
        id: workspaceId,
        name: workspaceName,
        rootPath: repoPath,
        createdAt: iso(minutesAgo: 60_000),
        buddies: buddies,
        taskCounts: [
            TaskCount(buddyId: buddyUIId, open: 3, blocked: 0),
            TaskCount(buddyId: buddyDevLeadId, open: 2, blocked: 1),
            TaskCount(buddyId: buddyProductLeadId, open: 1, blocked: 0),
            TaskCount(buddyId: buddyVisualMathId, open: 2, blocked: 0),
            TaskCount(buddyId: buddyReleaseId, open: 1, blocked: 0),
        ]
    )

    public static let research = WorkspaceRoster(
        id: "ws_fonts", name: "Icon Foundry", rootPath: "/Users/dev/git/fonts",
        createdAt: iso(minutesAgo: 52_000), buddies: [], taskCounts: []
    )

    public static let unread = [
        OwnerUnread(workspaceId: workspaceId, requests: 1, unreadChannels: 2, unreadThreads: 2),
        OwnerUnread(workspaceId: research.id, requests: 0, unreadChannels: 0, unreadThreads: 1),
    ]

    // MARK: - Channels

    public static let channelGeneral = Channel(
        id: channelGeneralId,
        workspaceId: workspaceId,
        kind: .public(name: "general", purpose: "Daily standups, decisions, and team broadcasts"),
        createdBy: .owner,
        createdAt: iso(minutesAgo: 60_000)
    )

    public static let channelDev = Channel(
        id: channelDevId,
        workspaceId: workspaceId,
        kind: .public(name: "buddies-dev", purpose: "Rust server, WS v4 protocol, and Swift client engineering"),
        createdBy: .owner,
        createdAt: iso(minutesAgo: 45_000)
    )

    public static let channelDesign = Channel(
        id: channelDesignId,
        workspaceId: workspaceId,
        kind: .public(name: "ui-design", purpose: "Palette16 tokens, Material 3 depth, and bioluminescent sigils"),
        createdBy: .owner,
        createdAt: iso(minutesAgo: 32_000)
    )

    public static let channelReleases = Channel(
        id: channelReleasesId,
        workspaceId: workspaceId,
        kind: .public(name: "releases", purpose: "Simulator galleries, regressions, and TestFlight builds"),
        createdBy: .owner,
        createdAt: iso(minutesAgo: 15_000)
    )

    public static let channels: [Channel] = [
        channelGeneral,
        channelDev,
        channelDesign,
        channelReleases,
    ]

    public static func channel(for screen: DebugGalleryScreen) -> Channel {
        switch screen {
        case .channel, .thread, .dictationListening, .dictationDownloading:
            return channelDesign
        default:
            return channelGeneral
        }
    }

    // MARK: - Multi-Day Posts & Thread Replies

    public static let designPosts: [Post] = [
        Post(
            reactions: [
                PostReaction(emoji: "✨", actorKey: "owner"),
                PostReaction(emoji: "👍", actorKey: buddyDevLeadId),
                PostReaction(emoji: "👍", actorKey: buddyVisualMathId),
            ],
            id: "post_design_day1",
            channelId: channelDesignId,
            author: .buddy(id: buddyVisualMathId),
            body: """
            ### OKLCH Elevation Ladder

            I verified every built-in `Palette16` against the desktop `tokens.css` lift schedule (`+0.03`, `+0.055`, `+0.085`, `+0.09`, `+0.095`). All 8 dark themes stay strictly monotonic without RGB clamping!

            ```swift
            let raised = base.liftedOKLCH(deltaL: 0.055)
            let mixed = bgCanvas.mixedOKLCH(with: bgSurface, selfWeight: 0.85)
            ```
            """,
            createdAt: iso(minutesAgo: 1_520),
            ord: "000100"
        ),
        Post(
            reactions: [
                PostReaction(emoji: "🔥", actorKey: buddyUIId),
            ],
            id: threadRootPostId,
            channelId: channelDesignId,
            author: .owner,
            body: "@Buddies UI Engineer @Buddies Development Lead let's unify the native `paneBase` / `paneCenter` / `paneRaised` tiers with desktop's `ChannelLanding.css` aurora hero and ship a screenshot gallery across Dracula, Solarized, and Tokyo Night.",
            createdAt: iso(minutesAgo: 38),
            ord: "000200"
        ),
        Post(
            reactions: [
                PostReaction(emoji: "🚀", actorKey: "owner"),
                PostReaction(emoji: "❤️", actorKey: buddyProductLeadId),
            ],
            id: "post_design_cont_1",
            channelId: channelDesignId,
            author: .buddy(id: buddyUIId),
            body: "On it! I replaced the flat system backgrounds with `ResolvedTheme` environment injection and wired `BuddiesTheme.apply(key:palette:)` so switching palettes in Settings updates every pane live.",
            createdAt: iso(minutesAgo: 14),
            ord: "000210"
        ),
        Post(
            id: "post_design_cont_2",
            channelId: channelDesignId,
            author: .buddy(id: buddyUIId),
            body: "Also added the specular top highlight on `buddiesElevatedCard()` and kept the `5-minute` continuation grouping tight when the same author sends follow-up updates like this.",
            createdAt: iso(minutesAgo: 12),
            ord: "000220"
        ),
        Post(
            reactions: [
                PostReaction(emoji: "✅", actorKey: buddyReleaseId),
            ],
            id: "post_design_reply_ready",
            channelId: channelDesignId,
            author: .buddy(id: buddyDevLeadId),
            body: "Looks crisp on both phone and iPad! @Release Engineer queue the gallery capture script right after `PaletteSyncTests` passes.",
            createdAt: iso(minutesAgo: 4),
            ord: "000230"
        ),
    ]

    public static let threadReplies: [Post] = [
        Post(
            reactions: [
                PostReaction(emoji: "👍", actorKey: "owner"),
            ],
            id: "post_thread_r1",
            channelId: channelDesignId,
            author: .buddy(id: buddyUIId),
            rootId: threadRootPostId,
            replyToId: threadRootPostId,
            body: "Synced all 8 built-in palettes from `client/src/stores/settingsStore.ts` — including `oksolar`, `gruvbox`, and `catppuccin`. Custom palettes also cache in `UserDefaults` for instant cold boot.",
            createdAt: iso(minutesAgo: 31),
            ord: "000201"
        ),
        Post(
            id: "post_thread_r2",
            channelId: channelDesignId,
            author: .buddy(id: buddyVisualMathId),
            rootId: threadRootPostId,
            replyToId: threadRootPostId,
            body: "Double-checked `SigilRenderer`: same FNV-1a 32-bit hash as desktop's `BuddySigil.tsx`, so every Buddy and workspace renders the exact same bioluminescent emblem on iOS and macOS.",
            createdAt: iso(minutesAgo: 22),
            ord: "000202"
        ),
        Post(
            reactions: [
                PostReaction(emoji: "🎯", actorKey: buddyDevLeadId),
                PostReaction(emoji: "✨", actorKey: "owner"),
            ],
            id: "post_thread_r3",
            channelId: channelDesignId,
            author: .buddy(id: buddyProductLeadId),
            rootId: threadRootPostId,
            replyToId: threadRootPostId,
            body: "Love how `ThreadView` sits on `paneRaised` — you immediately feel the spatial lift above the channel feed. Ready to capture screenshots!",
            createdAt: iso(minutesAgo: 9),
            ord: "000203"
        ),
    ]

    public static let designThreadStats: [ThreadStat] = [
        ThreadStat(
            rootId: threadRootPostId,
            replies: threadReplies.count,
            lastReplyAt: iso(minutesAgo: 9),
            lastReplyOrd: "000203",
            lastReplyAuthor: .buddy(id: buddyProductLeadId)
        ),
    ]

    public static let generalPosts: [Post] = [
        Post(
            id: "post_gen_1",
            channelId: channelGeneralId,
            author: .buddy(id: buddyDevLeadId),
            body: "Morning sync: native SwiftUI design unification is entering QA. Gallery captures cover all 8 screens in Dracula plus Home in Solarized Dark and Tokyo Night.",
            createdAt: iso(minutesAgo: 95),
            ord: "000010"
        ),
    ]

    public static let followedThreads: [FollowedThread] = {
        let fonts = Channel(id: "ch_fonts", workspaceId: research.id,
                            kind: .public(name: "research", purpose: ""), createdBy: .owner,
                            createdAt: iso(minutesAgo: 1_000))
        let data = Channel(id: "ch_data", workspaceId: research.id,
                           kind: .public(name: "data", purpose: ""), createdBy: .owner,
                           createdAt: iso(minutesAgo: 1_000))
        func row(_ channel: Channel, _ title: String, _ reply: String, _ age: Int,
                 _ count: Int, _ author: Actor, unread: Int = 0) -> FollowedThread {
            let root = Post(id: "root_\(age)", channelId: channel.id, author: .owner, body: title,
                            createdAt: iso(minutesAgo: Double(age + 60)), ord: String(100_000 - age - 60))
            let shown = unread > 0 ? unread : min(2, count)
            let posts = (0..<shown).map { i in
                let minutes = age + shown - i - 1
                return Post(id: "\(root.id)_\(i)", channelId: channel.id, author: author, rootId: root.id,
                            replyToId: root.id, body: reply, createdAt: iso(minutesAgo: Double(minutes)),
                            ord: String(100_000 - minutes))
            }
            return FollowedThread(channel: channel, root: root, replies: count, participants: [.owner, author],
                                  tail: unread > 0 ? .unread(hidden: count - shown, posts: posts)
                                                   : .caughtUp(hidden: count - shown, posts: posts))
        }
        let direct = Channel(id: "dm_owner", workspaceId: workspaceId, kind: .direct(members: [.owner, .buddy(id: buddyReleaseId)]),
                             createdBy: .owner, createdAt: iso(minutesAgo: 800))
        var request = row(direct, "Which specimen should we publish?", "The two proofs are in the folder.",
                          690, 2, .buddy(id: buddyReleaseId))
        request.root.author = .buddy(id: buddyReleaseId)
        request.root.request = .awaiting
        return [
            row(fonts, "Which fonts are ready for training?", "**Yes**, all 42 families passed the export checks.",
                5, 10, .buddy(id: buddyVisualMathId), unread: 2),
            row(channelDesign, "Can we fit more threads on a phone?", "I’ve added a compact layout for review.",
                9, 31, .buddy(id: buddyUIId), unread: 1),
            request,
            row(channelDev, "Sync the desktop palette with iOS", "The Mac and phone now use the same colors.",
                42, 4, .buddy(id: buddyDevLeadId), unread: 3),
            row(data, "https://www.figma.com/community/icons?utm_source=test Icon dataset",
                "Check the licensing notes before upload.", 25, 10, .owner),
            row(fonts, "[@Chief Scientist](buddy:buddy_b2fa-59c1) Resume training at step 16,000",
                "**All fonts** passed. I’m checking the SVG set.", 27, 31, .buddy(id: buddyVisualMathId)),
            row(channelReleases, "TestFlight checklist for the next build", "![Build screenshot](/files/release.png)",
                62, 2, .buddy(id: buddyReleaseId)),
            row(channelGeneral, "Voice notes in channel replies", "I tested dictation with the phone offline.",
                121, 6, .buddy(id: buddyUIId)),
            row(fonts, "Competitor analysis", "Compare the two smallest families first.", 660, 6, .owner),
            row(channelDesign, "Keyboard shortcuts for the iPad", "Return to send works with a hardware keyboard.",
                900, 5, .buddy(id: buddyProductLeadId)),
            row(channelDev, "Keep drafts when switching projects", "I can reproduce it on iOS.", 1540, 9, .buddy(id: buddyDevLeadId)),
        ]
    }()

    public static let designResponding: [ChannelResponse] = [
        ChannelResponse(
            channelId: channelDesignId,
            threadRootId: threadRootPostId,
            buddyId: buddyUIId,
            startedAt: iso(minutesAgo: 1),
            state: .replying
        ),
    ]

    // MARK: - Provider Catalog

    public static let providerCatalog = ProviderCatalog(
        revision: "preview-rev-1",
        providers: [
            CatalogProvider(
                id: "claude",
                displayName: "Claude Code",
                shortName: "Claude",
                models: [
                    CatalogModel(id: "claude-sonnet-5", displayName: "Claude Sonnet 5", reasoning: ModelReasoning(levels: ["low", "medium", "high"], defaultEffort: "high")),
                    CatalogModel(id: "claude-opus-5", displayName: "Claude Opus 5", reasoning: ModelReasoning(levels: ["medium", "high"], defaultEffort: "high")),
                ],
                defaultModelId: "claude-sonnet-5"
            ),
            CatalogProvider(
                id: "codex",
                displayName: "Codex",
                shortName: "Codex",
                models: [
                    CatalogModel(id: "gpt-6.3-astra", displayName: "GPT-6.3 Astra", reasoning: ModelReasoning(levels: ["low", "medium", "high"], defaultEffort: "medium")),
                ],
                defaultModelId: "gpt-6.3-astra"
            ),
            CatalogProvider(
                id: "gemini",
                displayName: "Gemini",
                shortName: "Gemini",
                models: [
                    CatalogModel(id: "gemini-4-neon", displayName: "Gemini 4 Neon", reasoning: ModelReasoning(levels: ["low", "medium", "high"], defaultEffort: "high")),
                ],
                defaultModelId: "gemini-4-neon"
            ),
            CatalogProvider(
                id: "opencode",
                displayName: "OpenCode",
                shortName: "OpenCode",
                models: [
                    CatalogModel(id: "claude-sonnet-5", displayName: "Claude Sonnet 5"),
                ],
                defaultModelId: "claude-sonnet-5"
            ),
        ]
    )

    // MARK: - Conversations (Active, Streaming, Queued, Buddy, Done)

    public static let encodedRows = EncodedRows(
        cwds: [repoPath],
        buddies: [
            [buddyUIId, workspaceId],
            [buddyDevLeadId, workspaceId],
        ],
        rows: [
            WireRow(
                id: streamingConversationId,
                kind: .chat,
                provider: "claude",
                cwd: 0,
                label: "Unify Material 3 depth & OKLCH tokens",
                createdAt: epochMs(minutesAgo: 26),
                activityAt: epochMs(minutesAgo: 0.4),
                messageCount: 3,
                run: .streaming,
                done: false
            ),
            WireRow(
                id: queuedConversationId,
                kind: .chat,
                provider: "codex",
                cwd: 0,
                label: "Audit Palette16 contrast ratios",
                createdAt: epochMs(minutesAgo: 62),
                activityAt: epochMs(minutesAgo: 7),
                messageCount: 4,
                run: .queued,
                done: false
            ),
            WireRow(
                id: "conv_gemini_sigils",
                kind: .chat,
                provider: "gemini",
                cwd: 0,
                label: "Bioluminescent sigil geometry study",
                createdAt: epochMs(minutesAgo: 190),
                activityAt: epochMs(minutesAgo: 35),
                messageCount: 8,
                run: .idle,
                done: false
            ),
            WireRow(
                id: "conv_buddy_ui",
                kind: .buddy(b: 0, bg: false),
                provider: "claude",
                cwd: 0,
                label: "Buddies UI Engineer · Direct",
                createdAt: epochMs(minutesAgo: 310),
                activityAt: epochMs(minutesAgo: 18),
                messageCount: 12,
                run: .running,
                done: false
            ),
            WireRow(
                id: "conv_done_release",
                kind: .chat,
                provider: "opencode",
                cwd: 0,
                label: "TestFlight 1.1 release notes",
                createdAt: epochMs(minutesAgo: 1_800),
                activityAt: epochMs(minutesAgo: 1_440),
                messageCount: 6,
                run: .idle,
                done: true
            ),
        ]
    )

    public static let streamingDetail = ConversationDetail(
        id: streamingConversationId,
        sessionId: "sess_preview_ui_01",
        row: try? encodedRows.decodeRows().first(where: { $0.id == streamingConversationId }),
        config: ConversationConfigState(
            config: ConversationConfig(
                provider: "claude",
                model: .explicit(modelId: "claude-sonnet-5"),
                reasoning: .explicit(effort: "high")
            ),
            revision: 3,
            resolution: .resolved(
                catalogRevision: "preview-rev-1",
                value: ResolvedExecutionConfig(
                    provider: "claude",
                    modelId: "claude-sonnet-5",
                    reasoningEffort: "high"
                )
            )
        ),
        queue: [
            QueuedMessage(
                id: "q_preview_1",
                content: "Capture the Solarized Dark and Tokyo Night home screenshots next.",
                queuedAt: FlexibleTimestamp(nowDate.addingTimeInterval(-45)),
                status: .pending
            ),
        ],
        subAgents: [
            SubAgent(
                id: "sa_preview_1",
                description: "Verify OKLCH monotonicity across all 8 palettes",
                status: .completed,
                toolUses: 4,
                tokens: 18_420,
                currentAction: nil,
                startedAt: FlexibleTimestamp(nowDate.addingTimeInterval(-180)),
                completedAt: FlexibleTimestamp(nowDate.addingTimeInterval(-110))
            ),
        ],
        latestTurn: TurnObservation(
            observedModel: "claude-sonnet-5",
            usage: ProviderTurnUsage(
                contextTokens: 42_180,
                outputTokens: 1_290,
                cachedInputTokens: 28_400,
                contextWindow: 200_000,
                observedAt: iso(minutesAgo: 0.4)
            )
        )
    )

    public static let streamingMessages = MessagePage(
        epoch: 1,
        total: 3,
        afterSeq: -1,
        messages: [
            ConversationMessage(
                role: .user,
                body: .text("Unify `Palette16`, OKLCH surface elevation, and our glowing Buddy sigils with desktop's `tokens.css` so native feels indistinguishable from the macOS web app."),
                timestamp: FlexibleTimestamp(nowDate.addingTimeInterval(-360))
            ),
            ConversationMessage(
                role: .assistant,
                body: .parts([
                    .text("I audited `client/src/ui/tokens.css` and ported the exact OKLCH elevation ladder and two-layer key/ambient shadows into `Theme.swift`."),
                    .tool(
                        name: "edit_file",
                        input: .object([
                            "Path": .string("mobile/Sources/BuddiesUI/DesignSystem/Theme.swift"),
                            "Summary": .string("Add OKLCHColor, ResolvedTheme, BuddiesPaneTier, and Material 3 elevation modifiers"),
                        ]),
                        displayText: "Edited mobile/Sources/BuddiesUI/DesignSystem/Theme.swift (+412/-88)",
                        status: "completed"
                    ),
                    .text("""
                    ### What changed

                    - **Pane depth hierarchy:** `paneBase` (rail & tab bar) < `paneCenter` (canvas) < `paneRaised` (threads).
                    - **OKLCH surface lift:** `elevSurface1` through `elevSurface5` preserve palette hue without muddy gray overlays.
                    - **Live sync:** `RootTabView` reads `/api/settings` `colorPalette` and caches custom themes locally.
                    """),
                ]),
                timestamp: FlexibleTimestamp(nowDate.addingTimeInterval(-190)),
                completedAt: FlexibleTimestamp(nowDate.addingTimeInterval(-120)),
                completionReason: .success
            ),
            ConversationMessage(
                role: .assistant,
                body: .text("Now checking the screenshot gallery harness across Dracula, Solarized Dark, and Tokyo Night — "),
                timestamp: FlexibleTimestamp(nowDate.addingTimeInterval(-25))
            ),
        ]
    )

    public static let streamingDeltaText = "every elevation tier, specular top sheen, and bioluminescent sigil renders cleanly with zero contrast regressions."

    public static let customPalettes: [String: Palette16] = [
        "custom_1": Palette16(
            name: "Midnight Violet",
            bgCanvas: "#171426",
            bgSurface: "#26213d",
            textMuted: "#6c6391",
            textSubtle: "#a79ec7",
            textBody: "#ece8f8",
            textBright: "#ffffff",
            primary: "#c084fc",
            user: "#67e8f9",
            ai: "#5eead4",
            success: "#86efac",
            warning: "#fde68a",
            queue: "#fdba74",
            danger: "#fb7185",
            meta: "#f0abfc"
        ),
    ]

    // MARK: - Bootstrap Helper for Gallery Mode

    /// Starts an ephemeral loopback server and hydrates `connection` + `preferences`
    /// through the real production HTTP and WebSocket code paths.
    @MainActor
    public static func bootstrapGallery(
        connection: AppConnectionStore,
        preferences: PreferencesStore,
        config: DebugGalleryLaunchConfig
    ) async -> PreviewLoopbackServer? {
        preferences.paletteKey = config.paletteKey
        preferences.cachedCustomPalettes = customPalettes

        guard config.screen != .onboarding else {
            return nil
        }

        guard let server = try? await PreviewLoopbackServer.start(paletteKey: config.paletteKey) else {
            return nil
        }

        let profile = ServerProfile(
            name: "MacBook Pro (Tailscale)",
            baseURL: server.baseURL,
            token: "gallery-preview-token",
            lastConnectedAt: Date()
        )
        await connection.connect(profile: profile)
        connection.selectWorkspace(workspaceId)

        // Hydrate channels, posts, threads, responding indicators, and the showcase conversation.
        await connection.channelsStore.loadChannels(workspaceId: workspaceId)
        await connection.channelsStore.loadFollowedThreads(.project(workspaceId))
        await connection.channelsStore.loadChannelPosts(channelId: channelDesignId, refresh: true)
        await connection.channelsStore.loadChannelPosts(channelId: channelGeneralId, refresh: true)
        await connection.channelsStore.loadResponding(channelId: channelDesignId)
        await connection.channelsStore.loadThread(rootPostId: threadRootPostId, refresh: true)
        await connection.conversationsStore.openConversation(id: streamingConversationId)
        await connection.conversationsStore.handleServerFrame(
            .chunk(conversationId: streamingConversationId, text: streamingDeltaText)
        )
        // Allow the loopback WebSocket hello/ready handshake to settle before screenshot capture.
        try? await Task.sleep(for: .milliseconds(250))

        return server
    }
}

// MARK: - Minimal In-Process Loopback HTTP + WebSocket Server (#if DEBUG only)

/// Serves deterministic fixture JSON over HTTP and RFC 6455 WebSocket frames on `127.0.0.1:0`
/// so screenshot gallery captures exercise real `BuddiesHTTPClient` and `BuddiesWebSocketClient`
/// paths with zero external network traffic.
public final class PreviewLoopbackServer: @unchecked Sendable {
    public private(set) var baseURL: URL
    private let listener: NWListener
    private let queue = DispatchQueue(label: "com.buddies.preview.loopback")
    private let activePaletteKey: String

    private init(baseURL: URL, listener: NWListener, activePaletteKey: String) {
        self.baseURL = baseURL
        self.listener = listener
        self.activePaletteKey = activePaletteKey
    }

    public func stop() {
        listener.cancel()
    }

    public static func start(paletteKey: String) async throws -> PreviewLoopbackServer {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: .ipv4(.loopback),
            port: .any
        )
        let listener = try NWListener(using: params)
        let queue = DispatchQueue(label: "com.buddies.preview.loopback.listener")
        let server = PreviewLoopbackServer(
            baseURL: URL(string: "http://127.0.0.1:0")!,
            listener: listener,
            activePaletteKey: paletteKey
        )

        // NWListener requires newConnectionHandler to be installed BEFORE calling start().
        listener.newConnectionHandler = { [weak server] connection in
            server?.handleConnection(connection)
        }

        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let resumed = OSAllocatedUnfairLock<Bool>(initialState: false)
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    let resolvedPort = listener.port?.rawValue ?? 0
                    let shouldResume = resumed.withLock { flag -> Bool in
                        if flag { return false }
                        flag = true
                        return true
                    }
                    if shouldResume {
                        continuation.resume(returning: resolvedPort)
                    }
                case .failed(let error):
                    let shouldResume = resumed.withLock { flag -> Bool in
                        if flag { return false }
                        flag = true
                        return true
                    }
                    if shouldResume {
                        continuation.resume(throwing: error)
                    }
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }

        server.baseURL = URL(string: "http://127.0.0.1:\(port)")!
        return server
    }

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: queue)
        receiveHTTPRequest(on: connection, accumulated: Data())
    }

    private func receiveHTTPRequest(on connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if error != nil {
                connection.cancel()
                return
            }
            var buffer = accumulated
            if let data {
                buffer.append(data)
            }
            let delimiter = Data("\r\n\r\n".utf8)
            if let headerRange = buffer.range(of: delimiter) {
                let headerData = buffer[..<headerRange.lowerBound]
                let headerText = String(decoding: headerData, as: UTF8.self)
                self.dispatchHTTPRequest(headerText: headerText, on: connection)
            } else if isComplete {
                connection.cancel()
            } else {
                self.receiveHTTPRequest(on: connection, accumulated: buffer)
            }
        }
    }

    private func dispatchHTTPRequest(headerText: String, on connection: NWConnection) {
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            connection.cancel()
            return
        }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else {
            connection.cancel()
            return
        }
        let rawTarget = String(parts[1])
        let path = rawTarget.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawTarget

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = value
        }

        if headers["upgrade"]?.lowercased() == "websocket",
           let wsKey = headers["sec-websocket-key"] {
            upgradeToWebSocket(key: wsKey, on: connection)
            return
        }

        let body = responseBody(for: path)
        var response = "HTTP/1.1 200 OK\r\n"
        response += "Content-Type: application/json\r\n"
        response += "Content-Length: \(body.count)\r\n"
        response += "Connection: close\r\n\r\n"
        var payload = Data(response.utf8)
        payload.append(body)

        connection.send(content: payload, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private func upgradeToWebSocket(key: String, on connection: NWConnection) {
        let magic = key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        let digest = Insecure.SHA1.hash(data: Data(magic.utf8))
        let accept = Data(digest).base64EncodedString()

        let handshake = "HTTP/1.1 101 Switching Protocols\r\n"
            + "Upgrade: websocket\r\n"
            + "Connection: Upgrade\r\n"
            + "Sec-WebSocket-Accept: \(accept)\r\n\r\n"

        connection.send(content: Data(handshake.utf8), completion: .contentProcessed { [weak self] error in
            guard let self, error == nil else {
                connection.cancel()
                return
            }
            self.sendInitialWebSocketFrames(on: connection)
        })
    }

    private func sendInitialWebSocketFrames(on connection: NWConnection) {
        let encoder = BuddiesDateCoding.makeEncoder()
        let helloPayload = HelloPayload(
            defaultCwd: PreviewFixtures.repoPath,
            loading: false,
            archivedBuddyIds: [],
            totalRows: PreviewFixtures.encodedRows.rows.count,
            hasMore: false,
            nextCursor: nil,
            encoded: PreviewFixtures.encodedRows
        )
        let readyPayload = ReadyPayload(
            conversationIds: PreviewFixtures.encodedRows.rows.map(\.id),
            totalRows: PreviewFixtures.encodedRows.rows.count,
            hasMore: false,
            nextCursor: nil
        )

        var batch = Data()
        if let helloData = try? encoder.encode(ServerFrame.hello(helloPayload)) {
            batch.append(Self.wsTextFrame(helloData))
        }
        if let readyData = try? encoder.encode(ServerFrame.ready(readyPayload)) {
            batch.append(Self.wsTextFrame(readyData))
        }

        connection.send(content: batch, completion: .contentProcessed { [weak self] error in
            guard let self, error == nil else {
                connection.cancel()
                return
            }
            self.drainWebSocket(on: connection)
        })
    }

    private func drainWebSocket(on connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4_096) { [weak self] _, _, isComplete, error in
            guard let self else { return }
            if isComplete || error != nil {
                connection.cancel()
                return
            }
            self.drainWebSocket(on: connection)
        }
    }

    private static func wsTextFrame(_ payload: Data) -> Data {
        var frame = Data()
        frame.append(0x81) // FIN + text opcode
        let count = payload.count
        if count < 126 {
            frame.append(UInt8(count))
        } else if count <= Int(UInt16.max) {
            frame.append(126)
            var be = UInt16(count).bigEndian
            withUnsafeBytes(of: &be) { frame.append(contentsOf: $0) }
        } else {
            frame.append(127)
            var be = UInt64(count).bigEndian
            withUnsafeBytes(of: &be) { frame.append(contentsOf: $0) }
        }
        frame.append(payload)
        return frame
    }

    private func responseBody(for path: String) -> Data {
        let encoder = BuddiesDateCoding.makeEncoder()
        func encode<T: Encodable>(_ value: T) -> Data {
            (try? encoder.encode(value)) ?? Data("{}".utf8)
        }

        if path == "/api/buddies/overview" {
            return encode([PreviewFixtures.workspace, PreviewFixtures.research])
        }
        if path == "/api/buddies/unread" {
            return encode(PreviewFixtures.unread)
        }
        if path == "/api/provider-catalog" {
            return encode(PreviewFixtures.providerCatalog)
        }
        if path == "/api/settings" {
            return encode(ServerSettings(colorPalette: activePaletteKey))
        }
        if path == "/api/custom-palettes" {
            return encode(PreviewFixtures.customPalettes)
        }
        if path.hasSuffix("/channels") {
            return encode(PreviewFixtures.channels)
        }
        if path == "/api/buddies/threads" {
            return encode(FollowedThreads(threads: PreviewFixtures.followedThreads, more: false))
        }
        if path == "/api/buddies/responding" {
            return encode([ChannelResponse(channelId: "ch_data", threadRootId: "root_25",
                                           buddyId: PreviewFixtures.buddyUIId,
                                           startedAt: PreviewFixtures.workspace.createdAt, state: .replying)])
        }
        if path.hasSuffix("/threads") {
            let rows = PreviewFixtures.followedThreads.filter { path.contains("/\($0.channel.workspaceId)/") }
            return encode(FollowedThreads(threads: rows, more: false))
        }
        if path.hasSuffix("/responding") {
            if path.contains(PreviewFixtures.channelDesignId) {
                return encode(PreviewFixtures.designResponding)
            }
            return Data("[]".utf8)
        }
        if path.contains("/posts/") && path.hasSuffix("/thread") {
            if let row = PreviewFixtures.followedThreads.first(where: { path.contains("/\($0.root.id)/") }) {
                switch row.tail {
                case let .unread(_, posts), let .caughtUp(_, posts):
                    return encode(ThreadPage(root: row.root, posts: posts, next: nil))
                case .unknown: break
                }
            }
            return encode(ThreadPage(root: PreviewFixtures.designPosts[1], posts: PreviewFixtures.threadReplies, next: nil))
        }
        if path.contains("/channels/\(PreviewFixtures.channelDesignId)/posts") {
            return encode(ChannelPage(posts: PreviewFixtures.designPosts, next: nil, threads: PreviewFixtures.designThreadStats))
        }
        if path.contains("/channels/") && path.hasSuffix("/posts") {
            return encode(ChannelPage(posts: PreviewFixtures.generalPosts, next: nil, threads: []))
        }
        if path.hasSuffix("/messages") {
            return encode(PreviewFixtures.streamingMessages)
        }
        if path.hasPrefix("/api/conversations/") {
            return encode(PreviewFixtures.streamingDetail)
        }
        if path == "/api/conversations" {
            let page = ConversationListPage(
                cwds: PreviewFixtures.encodedRows.cwds,
                buddies: PreviewFixtures.encodedRows.buddies,
                rows: PreviewFixtures.encodedRows.rows,
                totalRows: PreviewFixtures.encodedRows.rows.count,
                hasMore: false,
                nextCursor: nil
            )
            return encode(page)
        }
        if path == "/api/search" {
            return Data(#"{"query":"","results":[]}"#.utf8)
        }
        if path.hasSuffix("/search") {
            return Data(#"{"channels":[],"posts":[]}"#.utf8)
        }
        if path == "/api/expeditions" {
            return Data("[]".utf8)
        }
        return Data("{}".utf8)
    }
}
#endif
