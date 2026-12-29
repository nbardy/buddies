import BuddiesCore
import BuddiesVoice
import BuddiesWire
import SwiftUI

/// Project home with a quick-start composer, followed threads, Buddies and channels.
public struct WorkspaceHomeView: View {
    private static let contentMaxWidth: CGFloat = 760

    @Environment(\.buddiesTheme) private var theme
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    private let connection: AppConnectionStore
    private let voice: VoiceCoordinator
    private let onOpenChannel: (Channel) -> Void
    private let onOpenConversation: (String) -> Void
    private let onOpenSettings: () -> Void

    @State private var heroDraftText = ""
    @State private var heroAttachments: [MediaAttachmentUpload] = []
    @State private var heroMentionPicks: [String: ConversationConfig] = [:]
    @State private var selectedHeroChannelId: String?
    @State private var isSendingHero = false
    @State private var isInitialLoading = false
    @State private var openingBuddyId: String?
    @State private var actionError: String?
    @State private var activeWebSheet: BuddyWebSheetItem?

    public init(
        connection: AppConnectionStore,
        voice: VoiceCoordinator,
        onOpenChannel: @escaping (Channel) -> Void,
        onOpenConversation: @escaping (String) -> Void,
        onOpenSettings: @escaping () -> Void
    ) {
        self.connection = connection
        self.voice = voice
        self.onOpenChannel = onOpenChannel
        self.onOpenConversation = onOpenConversation
        self.onOpenSettings = onOpenSettings
    }

    private var isCompactLayout: Bool {
        #if os(iOS)
        return horizontalSizeClass == .compact
        #else
        return false
        #endif
    }

    private var horizontalPadding: CGFloat {
        isCompactLayout ? 16 : 28
    }

    private var sectionSpacing: CGFloat {
        isCompactLayout ? 26 : 34
    }

    private var activeWorkspace: WorkspaceRoster? {
        connection.selectedWorkspace
    }

    private var activeWorkspaceId: String? {
        activeWorkspace?.id
    }

    private var publicChannels: [Channel] {
        guard let workspaceId = activeWorkspaceId else { return [] }
        return ChannelFeedHelpers.publicChannels(in: workspaceId, connection: connection)
    }

    /// Preferred channel for the Home hero composer (user pick, `#general`, or first public channel).
    private var defaultPostChannel: Channel? {
        if let selectedHeroChannelId,
           let matched = publicChannels.first(where: { $0.id == selectedHeroChannelId }) {
            return matched
        }
        return publicChannels.first { channel in
            if case let .public(name, _) = channel.kind {
                return name.lowercased() == "general"
            }
            return false
        } ?? publicChannels.first
    }

    private var followedThreads: [FollowedThread] {
        guard let workspaceId = activeWorkspaceId else { return [] }
        return connection.channelsStore.followedThreads(in: [.project(workspaceId)])
    }

    private var hiddenFollowedThreads: [FollowedThread] {
        guard let workspaceId = activeWorkspaceId else { return [] }
        return connection.channelsStore.hiddenFollowedThreads(in: [.project(workspaceId)])
    }

    private var unreadThreadChannelIds: Set<String> {
        guard let workspaceId = activeWorkspaceId else { return [] }
        return ChannelFeedHelpers.unreadThreadChannelIds(in: workspaceId, connection: connection)
    }

    private var activeBuddies: [Buddy] {
        guard let workspaceId = activeWorkspaceId else { return [] }
        return ChannelFeedHelpers.activeBuddies(in: workspaceId, connection: connection)
    }

    private var liveBuddyIds: Set<String> {
        var ids = Set<String>()
        for row in connection.conversationsStore.rows {
            guard row.run == .running || row.run == .streaming else { continue }
            if case let .buddy(buddyId, _, _) = row.kind {
                ids.insert(buddyId)
            }
        }
        return ids
    }

    private var taskCountByBuddyId: [String: TaskCount] {
        ChannelFeedHelpers.taskCountByBuddyId(in: activeWorkspace)
    }

    public var body: some View {
        VStack(spacing: 0) {
            ConnectionBannerView(state: connection.connectionState) {
                Task { await connection.reconnectNow() }
            }

            ScrollView {
                ZStack(alignment: .top) {
                    // Full-bleed desktop signature drifting aurora behind hero
                    AuroraBackgroundView(height: isCompactLayout ? 360 : 440)
                        .offset(y: isCompactLayout ? -44 : -56)

                    // Centered editorial column matching desktop proportions
                    LazyVStack(alignment: .leading, spacing: sectionSpacing) {
                        if let errorText = actionError ?? connection.lastError {
                            InlineErrorCard(message: errorText) {
                                actionError = nil
                                Task { await refreshAll() }
                            }
                        }

                        if activeWorkspace == nil {
                            missingWorkspaceContent
                        } else {
                            heroSection
                            threadsSection
                            buddiesCarouselSection
                            channelsSection
                        }
                    }
                    .frame(maxWidth: Self.contentMaxWidth, alignment: .leading)
                    .padding(.horizontal, horizontalPadding)
                    .padding(.top, isCompactLayout ? 18 : 36)
                    .padding(.bottom, 40)
                    .frame(maxWidth: .infinity, alignment: .center)
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .refreshable {
                await refreshAll()
            }
        }
        .buddiesPane(.center)
        .navigationTitle("")
        .toolbar {
            ToolbarItem(placement: .buddiesLeading) {
                WorkspaceSwitcherMenu(connection: connection) { workspaceId in
                    selectedHeroChannelId = nil
                    connection.selectWorkspace(workspaceId)
                }
            }
            ToolbarItem(placement: .buddiesTrailing) {
                HStack(spacing: 12) {
                    voiceIndicatorButton
                    settingsButton
                }
            }
        }
        .task(id: activeWorkspaceId) {
            selectedHeroChannelId = nil
            await loadWorkspaceContent()
        }
        .buddyWebSheet(item: $activeWebSheet, connection: connection)
    }

    // MARK: - Toolbar Chrome (Matches desktop rail workspace header)

    private var voiceIndicatorButton: some View {
        Button {
            Haptics.impact(.light)
            onOpenSettings()
        } label: {
            ZStack(alignment: .topTrailing) {
                Image(systemName: voice.isSpeaking ? "waveform" : "waveform.circle")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(voiceReadyDotColor)
                    .symbolEffect(.variableColor, isActive: voice.isSpeaking)

                if voice.ttsStatus.isReady || voice.sttStatus.isReady {
                    Circle()
                        .fill(theme.success)
                        .frame(width: 6, height: 6)
                        .shadow(color: theme.success.opacity(0.6), radius: 3)
                        .offset(x: 2, y: -1)
                }
            }
        }
        .accessibilityLabel("Voice engines status")
    }

    private var voiceReadyDotColor: Color {
        if voice.isSpeaking { return theme.primary }
        if voice.ttsStatus.isReady || voice.sttStatus.isReady { return theme.textEmphasis }
        return theme.textSecondary
    }

    private var settingsButton: some View {
        Button {
            Haptics.impact(.light)
            onOpenSettings()
        } label: {
            Image(systemName: "gearshape")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(theme.textSecondary)
        }
        .accessibilityLabel("Settings")
    }

    // MARK: - Hero Section (Aurora + Balanced Headline + Unified NativeComposerBar)

    private var heroSection: some View {
        let targetName = defaultPostChannel.map { ChannelFeedHelpers.publicChannelInfo($0).name } ?? ""

        return VStack(spacing: isCompactLayout ? 20 : 24) {
            VStack(spacing: 8) {
                Text("What should the team build next?")
                    .font(.system(size: isCompactLayout ? 30 : 38, weight: .heavy, design: .default))
                    .tracking(isCompactLayout ? -0.8 : -1.1)
                    .lineSpacing(isCompactLayout ? 1 : 2)
                    .foregroundStyle(theme.textBright)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: isCompactLayout ? 320 : 640)
            }
            .padding(.top, isCompactLayout ? 16 : 36)

            NativeComposerBar(
                text: $heroDraftText,
                mode: .workspaceHome(channelName: targetName),
                buddies: activeBuddies,
                voice: voice,
                attachments: $heroAttachments,
                isSending: isSendingHero,
                onSend: sendFromHero,
                onAttachmentError: { actionError = $0 },
                mentionPicks: $heroMentionPicks,
                catalog: connection.providerCatalog,
                targetChannels: publicChannels,
                selectedTargetChannelId: defaultPostChannel?.id,
                onSelectTargetChannel: { selectedHeroChannelId = $0 }
            )

            // Quiet "Working now" live chip strip (matches desktop .landing-working)
            let runningBuddies = connection.conversationsStore.rows.filter { row in
                guard case let .buddy(_, projectId, _) = row.kind, projectId == activeWorkspaceId else { return false }
                return row.run == .running || row.run == .streaming
            }
            if !runningBuddies.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(theme.success)
                                .frame(width: 7, height: 7)
                                .shadow(color: theme.success.opacity(0.6), radius: 4)
                            Text("Working now")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(theme.textMuted)
                        }
                        .padding(.trailing, 2)

                        ForEach(runningBuddies.prefix(4)) { row in
                            Button {
                                Haptics.selection()
                                onOpenConversation(row.id)
                            } label: {
                                HStack(spacing: 6) {
                                    AvatarView(
                                        id: row.id,
                                        name: Self.conversationTitle(for: row, connection: connection),
                                        size: 18
                                    )
                                    Text(Self.conversationTitle(for: row, connection: connection))
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(theme.textPrimary)
                                        .lineLimit(1)
                                }
                                .padding(.leading, 4)
                                .padding(.trailing, 10)
                                .padding(.vertical, 4)
                            }
                            .buttonStyle(LandingCardButtonStyle(cornerRadius: 999))
                        }
                    }
                    .padding(.horizontal, 2)
                }
                .scrollClipDisabled()
            }
        }
    }

    @ViewBuilder
    private var threadsSection: some View {
        if let workspaceId = activeWorkspaceId {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("Threads").font(.headline).foregroundStyle(theme.textBright)
                    Spacer()
                    NavigationLink("Show all", value: AppRoute.threadsInbox(workspaceId: workspaceId))
                        .font(.subheadline)
                        .frame(minHeight: 44)
                }
                if isInitialLoading && followedThreads.isEmpty {
                    SkeletonRowView(showsAvatar: false, lineCount: 2)
                } else if connection.channelsStore.followedErrors[.project(workspaceId)] != nil {
                    Text("Couldn’t refresh threads. Open Show all to retry.")
                        .font(.subheadline).foregroundStyle(theme.textSecondary)
                } else if followedThreads.isEmpty {
                    Text(
                        hiddenFollowedThreads.isEmpty
                            ? "Threads you start or reply to will appear here."
                            : "All threads hidden. Open Show all to manage."
                    )
                    .font(.subheadline).foregroundStyle(theme.textSecondary)
                }
                VStack(spacing: 0) {
                    ForEach(followedThreads.prefix(4), id: \.root.id) { thread in
                        FollowedThreadRow(thread: thread, connection: connection, projectName: nil)
                    }
                }
                .padding(.horizontal, -horizontalPadding)
            }
        }
    }

    // MARK: - Buddies Team Cards (Sleek glass tiles with glowing sigils)

    private var buddiesCarouselSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            landingSectionHeader(
                title: "Team",
                count: activeBuddies.isEmpty ? nil : activeBuddies.count
            )

            if activeBuddies.isEmpty {
                quietEmptyCard("No active Buddies in this workspace yet.")
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 12) {
                        ForEach(activeBuddies) { buddy in
                            buddyTile(buddy)
                        }
                    }
                    .padding(.vertical, 4)
                }
                .scrollClipDisabled()
            }
        }
    }

    private func buddyTile(_ buddy: Buddy) -> some View {
        let counts = taskCountByBuddyId[buddy.id]
        let isOpening = openingBuddyId == buddy.id
        let isLive = liveBuddyIds.contains(buddy.id)
        let sigilGlow = AvatarView.color(for: buddy.name)

        return Button {
            openBuddyDirect(buddy)
        } label: {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top) {
                    ZStack {
                        Circle()
                            .fill(sigilGlow.opacity(theme.isLight ? 0.14 : 0.24))
                            .frame(width: 46, height: 46)
                            .blur(radius: 10)
                            .allowsHitTesting(false)

                        AvatarView(
                            buddy: buddy,
                            size: 40,
                            status: isLive ? .running : nil,
                            isActive: isLive
                        )
                    }

                    Spacer(minLength: 8)

                    if isOpening {
                        ProgressView()
                            .controlSize(.small)
                            .tint(theme.primary)
                    } else if isLive {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(theme.success)
                                .frame(width: 6, height: 6)
                                .shadow(color: theme.success.opacity(0.65), radius: 3)
                            Text("Live")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(theme.success)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(theme.successSoft, in: Capsule())
                        .overlay {
                            Capsule().strokeBorder(theme.success.opacity(0.28), lineWidth: 1)
                        }
                    } else if let counts, counts.blocked > 0 {
                        Text("\(counts.blocked) blocked")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(theme.danger)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(theme.dangerSoft, in: Capsule())
                            .overlay {
                                Capsule().strokeBorder(theme.danger.opacity(0.26), lineWidth: 1)
                            }
                            .monospacedDigit()
                    } else if let counts, counts.open > 0 {
                        Text("\(counts.open) open")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(theme.textSecondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(theme.rawTextBright.withAlpha(0.07).color, in: Capsule())
                            .overlay {
                                Capsule().strokeBorder(theme.landingLine, lineWidth: 1)
                            }
                            .monospacedDigit()
                    }
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(buddy.name)
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(theme.textBright)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Text(buddy.role.isEmpty ? buddy.slug : buddy.role)
                        .font(.system(size: 12))
                        .foregroundStyle(theme.textSecondary)
                        .lineLimit(2)
                        .truncationMode(.tail)
                        .multilineTextAlignment(.leading)
                }

                Spacer(minLength: 0)
            }
            .padding(14)
            .frame(width: isCompactLayout ? 188 : 210, height: 124, alignment: .leading)
            .contentShape(RoundedRectangle(cornerRadius: BuddiesTheme.Radius.lg, style: .continuous))
        }
        .buttonStyle(LandingCardButtonStyle(cornerRadius: BuddiesTheme.Radius.lg))
        .disabled(isOpening)
        .contextMenu {
            Button {
                openBuddyDirect(buddy)
            } label: {
                Label("Direct Message", systemImage: "bubble.left")
            }
            Button {
                openWebSheet(for: buddy, tab: .memory)
            } label: {
                Label("Memory", systemImage: "brain")
            }
            Button {
                openWebSheet(for: buddy, tab: .schedules)
            } label: {
                Label("Schedules", systemImage: "calendar.badge.clock")
            }
            Button {
                openWebSheet(for: buddy, tab: .overview)
            } label: {
                Label("Buddy Details", systemImage: "info.circle")
            }
        }
    }

    // MARK: - Channels Section

    private var channelsSection: some View {
        let cardShape = RoundedRectangle(cornerRadius: BuddiesTheme.Radius.lg, style: .continuous)

        return VStack(alignment: .leading, spacing: 12) {
            landingSectionHeader(
                title: "Channels",
                count: publicChannels.isEmpty ? nil : publicChannels.count
            )

            if isInitialLoading && publicChannels.isEmpty {
                VStack(spacing: 0) {
                    SkeletonRowView(showsAvatar: false, lineCount: 1)
                        .padding(.horizontal, 16)
                    Rectangle().fill(theme.landingLine).frame(height: 1)
                    SkeletonRowView(showsAvatar: false, lineCount: 1)
                        .padding(.horizontal, 16)
                }
                .clipShape(cardShape)
                .buddiesGlassCard(cornerRadius: BuddiesTheme.Radius.lg)
            } else if publicChannels.isEmpty {
                quietEmptyCard("No channels in this workspace yet.")
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(publicChannels.prefix(6).enumerated()), id: \.element.id) { index, channel in
                        if index > 0 {
                            Rectangle()
                                .fill(theme.landingLine)
                                .frame(height: 1)
                        }
                        channelRow(channel)
                    }
                }
                .clipShape(cardShape)
                .buddiesGlassCard(cornerRadius: BuddiesTheme.Radius.lg)
            }
        }
    }

    private func channelRow(_ channel: Channel) -> some View {
        let info = ChannelFeedHelpers.publicChannelInfo(channel)
        let hasUnread = unreadThreadChannelIds.contains(channel.id)

        return Button {
            Haptics.selection()
            onOpenChannel(channel)
        } label: {
            HStack(spacing: 11) {
                Text("#")
                    .font(.system(size: 15, weight: .semibold, design: .monospaced))
                    .foregroundStyle(hasUnread ? theme.primary : theme.textMuted)
                    .frame(width: 24, height: 24)
                    .background(
                        hasUnread
                            ? theme.primarySoft
                            : theme.rawTextBright.withAlpha(0.04).color,
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )

                VStack(alignment: .leading, spacing: 2) {
                    Text(info.name)
                        .font(.system(size: 14.5, weight: hasUnread ? .bold : .medium))
                        .foregroundStyle(hasUnread ? theme.textBright : theme.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if !info.purpose.isEmpty {
                        Text(info.purpose)
                            .font(.caption)
                            .foregroundStyle(theme.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }

                Spacer(minLength: 6)

                if hasUnread {
                    Circle()
                        .fill(theme.primary)
                        .frame(width: 7, height: 7)
                        .shadow(
                            color: theme.primary.opacity(theme.isLight ? 0.35 : 0.62),
                            radius: 4
                        )
                }

                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(theme.textMuted.opacity(0.45))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
            .contentShape(Rectangle())
        }
        .buttonStyle(InteractiveRowButtonStyle(hoverColor: theme.landingCardHover, pressColor: theme.landingCardHover))
    }

    // MARK: - Missing Workspace

    private var missingWorkspaceContent: some View {
        EmptyStateView(
            icon: "square.stack.3d.up",
            title: connection.isConnecting ? "Loading Workspaces…" : "No Workspace Selected",
            message: connection.isConnecting
                ? "Connecting to your Buddies server."
                : "Pull to refresh or check your server connection in Settings.",
            actionTitle: connection.isConnecting ? nil : "Refresh"
        ) {
            Task { await refreshAll() }
        }
        .padding(.top, 24)
    }

    // MARK: - Section Primitives

    private func landingSectionHeader(
        title: String,
        count: Int? = nil,
        trailingTitle: String? = nil,
        trailingAction: (() -> Void)? = nil
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            Text(title)
                .font(.system(size: isCompactLayout ? 17 : 18, weight: .bold))
                .tracking(-0.25)
                .foregroundStyle(theme.textBright)

            if let count {
                Text("\(count)")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(theme.textBright)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 2)
                    .background(theme.primary.opacity(theme.isLight ? 0.22 : 0.28), in: Capsule())
                    .overlay {
                        Capsule()
                            .strokeBorder(theme.primary.opacity(theme.isLight ? 0.28 : 0.22), lineWidth: 0.75)
                    }
                    .monospacedDigit()
            }

            Spacer(minLength: 0)

            if let trailingTitle, let trailingAction {
                Button(action: trailingAction) {
                    Text(trailingTitle)
                        .font(.system(size: 12.5, weight: .medium))
                }
                .buttonStyle(LandingLinkButtonStyle())
            }
        }
    }

    private func quietEmptyCard(_ message: String) -> some View {
        Text(message)
            .font(.system(size: 13))
            .foregroundStyle(theme.textMuted)
            .padding(.horizontal, 16)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .buddiesGlassCard(cornerRadius: BuddiesTheme.Radius.lg)
    }

    // MARK: - Actions

    private func sendFromHero() {
        let staged = heroAttachments
        guard !isSendingHero, let targetChannel = defaultPostChannel else { return }
        let prepared: PostSubmission.Prepared
        switch PostSubmission.prepare(
            rawText: heroDraftText,
            hasAttachments: !staged.isEmpty,
            buddies: activeBuddies,
            mentionPicks: heroMentionPicks
        ) {
        case .empty:
            return
        case .foreignMention(let message):
            actionError = message
            return
        case .ready(let ready):
            prepared = ready
        }

        isSendingHero = true
        actionError = nil
        Haptics.impact(.light)

        Task {
            defer { isSendingHero = false }
            do {
                _ = try await connection.channelsStore.sendPost(
                    channelId: targetChannel.id,
                    body: prepared.body,
                    replyToId: nil,
                    kind: .inform,
                    attachments: staged,
                    mentionConfigs: prepared.mentionConfigs
                )
                heroDraftText = ""
                let sent = Set(staged.map(\.id))
                heroAttachments.removeAll { sent.contains($0.id) }
                heroMentionPicks = [:]
                Haptics.notification(.success)
                onOpenChannel(targetChannel)
            } catch {
                actionError = error.localizedDescription
                Haptics.notification(.error)
            }
        }
    }

    private func openBuddyDirect(_ buddy: Buddy) {
        guard openingBuddyId == nil else { return }
        openingBuddyId = buddy.id
        actionError = nil
        Haptics.impact(.light)

        Task {
            defer { openingBuddyId = nil }
            do {
                let opened = try await connection.channelsStore.openBuddyDirect(buddyId: buddy.id)
                onOpenConversation(opened.conversationId)
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    private func openWebSheet(for buddy: Buddy, tab: BuddyWebTab) {
        guard let item = BuddyWebSheetItem.make(buddy: buddy, tab: tab, connection: connection) else {
            actionError = "Could not build web URL for \(buddy.name)."
            return
        }
        activeWebSheet = item
    }

    private func loadWorkspaceContent() async {
        guard let workspaceId = activeWorkspaceId else { return }
        isInitialLoading = true
        defer { isInitialLoading = false }
        async let channels: Void = connection.channelsStore.loadChannels(workspaceId: workspaceId)
        async let threads: Void = connection.channelsStore.loadFollowedThreads(.project(workspaceId))
        _ = await (channels, threads)
    }

    private func refreshAll() async {
        async let overview: Void = connection.refreshOverview()
        async let unread: Void = connection.refreshUnread()
        async let themeSync: Void = connection.refreshThemeSettings()
        _ = await (overview, unread, themeSync)
        if let workspaceId = activeWorkspaceId {
            async let channels: Void = connection.channelsStore.loadChannels(workspaceId: workspaceId)
            async let threads: Void = connection.channelsStore.loadFollowedThreads(.project(workspaceId))
            _ = await (channels, threads)
        }
    }

    // MARK: - Formatting Helpers

    private static func conversationTitle(for row: ConversationRow, connection: AppConnectionStore) -> String {
        let trimmed = row.label.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        if case let .buddy(buddyId, _, _) = row.kind,
           let buddy = connection.buddy(for: buddyId) {
            return buddy.name
        }
        let lastPath = URL(fileURLWithPath: row.cwd).lastPathComponent
        return lastPath.isEmpty ? "Conversation" : lastPath
    }
}

// MARK: - Landing Card Style

/// Sleek glass card with hover/press highlight, specular top edge, and subtle tactile scale.
private struct LandingCardButtonStyle: ButtonStyle {
    let cornerRadius: CGFloat

    func makeBody(configuration: Configuration) -> some View {
        LandingCardBody(configuration: configuration, cornerRadius: cornerRadius)
    }

    private struct LandingCardBody: View {
        @Environment(\.buddiesTheme) private var theme
        @State private var isHovered = false
        let configuration: ButtonStyle.Configuration
        let cornerRadius: CGFloat

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            let highlighted = configuration.isPressed || isHovered

            configuration.label
                .background(
                    highlighted ? theme.landingCardHover : theme.landingCard,
                    in: shape
                )
                .overlay {
                    shape
                        .strokeBorder(
                            LinearGradient(
                                stops: [
                                    .init(color: highlighted ? theme.borderEmphasis : theme.specularTop, location: 0.0),
                                    .init(color: highlighted ? theme.borderDefault : theme.landingLine, location: 0.4),
                                    .init(color: highlighted ? theme.borderDefault : theme.landingLine, location: 1.0),
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 1
                        )
                        .allowsHitTesting(false)
                }
                .shadow(
                    color: theme.rawCanvas.withAlpha(theme.isLight ? 0.08 : 0.36).color,
                    radius: highlighted ? 10 : 7,
                    x: 0,
                    y: highlighted ? 4 : 3
                )
                .scaleEffect(configuration.isPressed ? 0.975 : 1.0)
                .onHover { hovering in
                    isHovered = hovering
                }
                .animation(.spring(response: 0.22, dampingFraction: 0.8), value: configuration.isPressed)
                .animation(.easeOut(duration: 0.15), value: isHovered)
        }
    }
}

/// Quiet section trailing link that tints toward `theme.primary` on hover/press.
private struct LandingLinkButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        LandingLinkBody(configuration: configuration)
    }

    private struct LandingLinkBody: View {
        @Environment(\.buddiesTheme) private var theme
        @State private var isHovered = false
        let configuration: ButtonStyle.Configuration

        var body: some View {
            configuration.label
                .foregroundStyle(
                    (configuration.isPressed || isHovered)
                        ? theme.primary
                        : theme.textSecondary
                )
                .onHover { hovering in
                    isHovered = hovering
                }
                .animation(.easeOut(duration: 0.14), value: configuration.isPressed)
                .animation(.easeOut(duration: 0.14), value: isHovered)
        }
    }
}
