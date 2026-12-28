import BuddiesCore
import BuddiesVoice
import BuddiesWire
import SwiftUI

/// Desktop-unified Workspace Home (`ChannelLanding.css` / `landing@phone.png` / `channels@desktop.png`):
/// drifting aurora hero, bold balanced headline, elevated Material 3 quick-start composer,
/// translucent glass cards for Waiting on you / followed threads, glowing Buddy sigils,
/// channels, and recent conversations inside a centered editorial column.
public struct WorkspaceHomeView: View {
    private enum BuddyWebTab: String, Identifiable {
        case overview
        case memory
        case schedules

        var id: String { rawValue }

        var titleSuffix: String {
            switch self {
            case .overview: return "Details"
            case .memory: return "Memory"
            case .schedules: return "Schedules"
            }
        }

        func path(for buddyId: String) -> String {
            let encoded = buddyId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? buddyId
            switch self {
            case .overview: return "/buddies/\(encoded)"
            case .memory: return "/buddies/\(encoded)/memory"
            case .schedules: return "/buddies/\(encoded)/schedules"
            }
        }
    }

    private struct BuddyWebSheet: Identifiable {
        let id = UUID()
        let buddyName: String
        let tab: BuddyWebTab
        let url: URL
    }

    private static let contentMaxWidth: CGFloat = 760

    @Environment(\.buddiesTheme) private var theme
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    private let connection: AppConnectionStore
    private let voice: VoiceCoordinator
    private let onOpenChannel: (Channel) -> Void
    private let onOpenThread: (_ channelId: String, _ rootPostId: String) -> Void
    private let onOpenConversation: (String) -> Void
    private let onOpenSettings: () -> Void

    @State private var heroDraftText = ""
    @State private var heroFocused = false
    @State private var isHeroHovered = false
    @State private var selectedHeroChannelId: String?
    @State private var isSendingHero = false
    @State private var isInitialLoading = false
    @State private var openingBuddyId: String?
    @State private var actionError: String?
    @State private var activeWebSheet: BuddyWebSheet?

    public init(
        connection: AppConnectionStore,
        voice: VoiceCoordinator,
        onOpenChannel: @escaping (Channel) -> Void,
        onOpenThread: @escaping (_ channelId: String, _ rootPostId: String) -> Void,
        onOpenConversation: @escaping (String) -> Void,
        onOpenSettings: @escaping () -> Void
    ) {
        self.connection = connection
        self.voice = voice
        self.onOpenChannel = onOpenChannel
        self.onOpenThread = onOpenThread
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
        return connection.channelsStore.channels(for: workspaceId).filter { channel in
            guard channel.archivedAt == nil else { return false }
            if case .public = channel.kind { return true }
            return false
        }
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
        return connection.channelsStore.followedThreads(for: workspaceId)
    }

    private var unreadThreadChannelIds: Set<String> {
        Set(followedThreads.compactMap { thread in
            if case .unread = thread.tail {
                return thread.channel.id
            }
            return nil
        })
    }

    private var activeBuddies: [Buddy] {
        guard let workspace = activeWorkspace else { return [] }
        return workspace.buddies.filter { buddy in
            !buddy.isArchived && !connection.archivedBuddyIds.contains(buddy.id)
        }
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
        guard let workspace = activeWorkspace else { return [:] }
        var map: [String: TaskCount] = [:]
        map.reserveCapacity(workspace.taskCounts.count)
        for count in workspace.taskCounts {
            map[count.buddyId] = count
        }
        return map
    }

    private var recentConversations: [ConversationRow] {
        Array(connection.conversationsStore.rows.prefix(5))
    }

    private var activeMention: (query: String, range: Range<String.Index>)? {
        guard !activeBuddies.isEmpty else { return nil }
        return MentionParser.activeMentionQuery(in: heroDraftText)
    }

    private var unreadThreadsCount: Int {
        if let unread = connection.unread,
           let workspaceId = activeWorkspaceId,
           unread.workspaceId == workspaceId {
            return unread.unreadThreads
        }
        return followedThreads.reduce(0) { count, thread in
            if case .unread = thread.tail {
                return count + 1
            }
            return count
        }
    }

    private var pendingRequestsCount: Int {
        guard let unread = connection.unread,
              let workspaceId = activeWorkspaceId,
              unread.workspaceId == workspaceId else {
            return 0
        }
        return unread.requests
    }

    private var waitingCount: Int {
        max(pendingRequestsCount, unreadThreadsCount)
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
                            waitingSection
                            buddiesCarouselSection
                            channelsSection
                            recentConversationsSection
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
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                workspaceSwitcherMenu
            }
            ToolbarItem(placement: .topBarTrailing) {
                HStack(spacing: 12) {
                    voiceIndicatorButton
                    settingsButton
                }
            }
        }
        #else
        .toolbar {
            ToolbarItem(placement: .navigation) {
                workspaceSwitcherMenu
            }
            ToolbarItem(placement: .primaryAction) {
                HStack(spacing: 10) {
                    voiceIndicatorButton
                    settingsButton
                }
            }
        }
        #endif
        .task(id: activeWorkspaceId) {
            selectedHeroChannelId = nil
            await loadWorkspaceContent()
        }
        .sheet(item: $activeWebSheet) { item in
            WebFallbackSheet(
                title: "\(item.buddyName) · \(item.tab.titleSuffix)",
                url: item.url,
                authToken: connection.activeProfile?.token,
                sessionCookie: connection.activeProfile?.cookieHeader
            )
        }
    }

    // MARK: - Toolbar Chrome (Matches desktop rail workspace header)

    private var workspaceSwitcherMenu: some View {
        Menu {
            if connection.workspaces.isEmpty {
                Text("No workspaces available")
            } else {
                ForEach(connection.workspaces) { workspace in
                    Button {
                        switchWorkspace(to: workspace.id)
                    } label: {
                        HStack {
                            Text(workspace.name)
                            if workspace.id == activeWorkspaceId {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 8) {
                WorkspaceEmblemView(name: activeWorkspace?.name ?? "Buddies", size: 24)

                Text(activeWorkspace?.name ?? "Workspace")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(theme.textBright)
                    .lineLimit(1)

                Image(systemName: "arrow.up.arrow.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(theme.textMuted)
            }
        }
        .accessibilityLabel("Switch workspace")
    }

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

    // MARK: - Hero Section (Aurora + Balanced Headline + Elevated Material 3 Composer)

    private var heroSection: some View {
        VStack(spacing: isCompactLayout ? 20 : 24) {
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

            VStack(spacing: 10) {
                if let activeMention {
                    MentionAutocompleteBar(
                        query: activeMention.query,
                        buddies: activeBuddies,
                        onSelect: { buddy in
                            heroDraftText = MentionParser.insertMention(buddy: buddy, into: heroDraftText)
                        }
                    )
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                }

                if voice.dictationState != .idle {
                    VoiceInputBar(voice: voice) { dictated in
                        let trimmed = dictated.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { return }
                        heroDraftText = heroDraftText.isEmpty ? trimmed : "\(heroDraftText) \(trimmed)"
                    }
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                }

                heroComposerCard
            }
            .animation(.spring(response: 0.28, dampingFraction: 0.86), value: activeMention != nil)
            .animation(.spring(response: 0.28, dampingFraction: 0.86), value: voice.dictationState != .idle)

            // Quiet "Working now" live chip strip (matches desktop .landing-working)
            let runningChats = connection.conversationsStore.rows.filter {
                $0.run == .running || $0.run == .streaming
            }
            if !runningChats.isEmpty {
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

                        ForEach(runningChats.prefix(4)) { row in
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

    private var heroComposerCard: some View {
        let hasText = !heroDraftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let canSend = hasText && !isSendingHero && defaultPostChannel != nil
        let isListening = voice.dictationState == .listening
        let borderColor: Color = heroFocused
            ? theme.primary.opacity(theme.isLight ? 0.48 : 0.44)
            : (isHeroHovered ? theme.borderEmphasis : theme.landingLine)

        return VStack(alignment: .leading, spacing: 6) {
            ExpandingTextView(
                text: $heroDraftText,
                placeholder: "Describe the work — @mention a Buddy to start it",
                minHeight: isCompactLayout ? 54 : 62,
                maxHeight: 152,
                isFocused: $heroFocused,
                onSubmit: sendFromHero
            )
            .padding(.horizontal, 16)
            .padding(.top, 12)

            HStack(spacing: 8) {
                heroPlusMenu

                Button {
                    Haptics.selection()
                    insertMentionTrigger()
                } label: {
                    HStack(spacing: 5) {
                        Text("@")
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundStyle(theme.textSecondary)
                            .frame(width: 20, height: 20)
                            .background(
                                theme.rawTextBright.withAlpha(0.06).color,
                                in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                            )
                            .overlay {
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .strokeBorder(theme.landingLine, lineWidth: 1)
                            }

                        Text("Mention")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(theme.textSecondary)
                    }
                    .padding(.vertical, 4)
                    .padding(.trailing, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(LandingScaleButtonStyle())
                .accessibilityLabel("Mention a Buddy")

                if let targetChannel = defaultPostChannel {
                    let info = Self.publicChannelInfo(targetChannel)
                    Text("· #\(info.name)")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(theme.textMuted)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Button {
                    Haptics.impact(.light)
                    toggleDictation()
                } label: {
                    Image(systemName: isListening ? "waveform" : "mic")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(isListening ? theme.danger : theme.textSecondary)
                        .frame(width: 30, height: 30)
                        .background(
                            isListening
                                ? theme.dangerSoft
                                : theme.rawTextBright.withAlpha(0.07).color,
                            in: Circle()
                        )
                        .overlay {
                            Circle()
                                .strokeBorder(
                                    isListening ? theme.danger.opacity(0.38) : theme.landingLine,
                                    lineWidth: 1
                                )
                        }
                        .shadow(
                            color: isListening ? theme.danger.opacity(0.35) : .clear,
                            radius: 6
                        )
                }
                .buttonStyle(LandingScaleButtonStyle())
                .accessibilityLabel(isListening ? "Stop dictation" : "Dictate prompt")

                Button {
                    sendFromHero()
                } label: {
                    Group {
                        if isSendingHero {
                            ProgressView()
                                .controlSize(.small)
                                .tint(theme.textOnAccent)
                        } else {
                            Text("Send")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(canSend ? theme.textOnAccent : theme.textMuted)
                        }
                    }
                    .padding(.horizontal, 16)
                    .frame(height: 32)
                    .background(
                        canSend ? theme.primary : theme.rawTextBright.withAlpha(0.08).color,
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
                    .overlay {
                        if !canSend {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(theme.landingLine, lineWidth: 1)
                        }
                    }
                    .shadow(
                        color: canSend ? theme.primary.opacity(theme.isLight ? 0.25 : 0.35) : .clear,
                        radius: 8,
                        x: 0,
                        y: 2
                    )
                }
                .buttonStyle(LandingScaleButtonStyle())
                .disabled(!canSend)
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 12)
        }
        .buddiesElevation(
            heroFocused ? .level3 : .level2,
            cornerRadius: BuddiesTheme.Radius.lg,
            showBorder: true,
            borderColor: borderColor,
            specularTop: true
        )
        .shadow(
            color: heroFocused ? theme.primary.opacity(theme.isLight ? 0.12 : 0.20) : .clear,
            radius: 16,
            x: 0,
            y: 4
        )
        .onHover { hovering in
            isHeroHovered = hovering
        }
        .animation(.spring(response: 0.28, dampingFraction: 0.84), value: heroFocused)
        .animation(.easeOut(duration: 0.16), value: isHeroHovered)
        .animation(.spring(response: 0.24, dampingFraction: 0.85), value: canSend)
        .animation(.easeOut(duration: 0.18), value: isListening)
    }

    private var heroPlusMenu: some View {
        Menu {
            Button {
                Haptics.selection()
                insertMentionTrigger()
            } label: {
                Label("Mention a Buddy", systemImage: "at")
            }

            Button {
                Haptics.impact(.light)
                toggleDictation()
            } label: {
                Label(
                    voice.dictationState == .listening ? "Stop dictation" : "Dictate prompt",
                    systemImage: voice.dictationState == .listening ? "waveform" : "mic"
                )
            }

            if publicChannels.count > 1 {
                Divider()
                Menu {
                    ForEach(publicChannels) { channel in
                        let info = Self.publicChannelInfo(channel)
                        Button {
                            Haptics.selection()
                            selectedHeroChannelId = channel.id
                        } label: {
                            HStack {
                                Text("#\(info.name)")
                                if channel.id == defaultPostChannel?.id {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    Label("Target channel", systemImage: "number")
                }
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(theme.textSecondary)
                .frame(width: 28, height: 28)
                .background(theme.rawTextBright.withAlpha(0.08).color, in: Circle())
                .overlay {
                    Circle().strokeBorder(theme.landingLine, lineWidth: 1)
                }
        }
        #if os(macOS)
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        #endif
        .accessibilityLabel("Quick actions")
    }

    // MARK: - Waiting On You / Followed Threads (Matches desktop .landing-requests)

    private var waitingSection: some View {
        let cardShape = RoundedRectangle(cornerRadius: BuddiesTheme.Radius.lg, style: .continuous)

        return VStack(alignment: .leading, spacing: 12) {
            landingSectionHeader(
                title: "Waiting on you",
                count: waitingCount > 0 ? waitingCount : nil,
                trailingTitle: followedThreads.count > 4 ? "Show all (\(followedThreads.count))" : nil
            ) {
                if let first = followedThreads.first {
                    Haptics.selection()
                    onOpenThread(first.channel.id, first.root.id)
                }
            }

            if isInitialLoading && followedThreads.isEmpty {
                VStack(spacing: 0) {
                    SkeletonRowView(showsAvatar: false, lineCount: 2)
                        .padding(.horizontal, 16)
                    Rectangle().fill(theme.landingLine).frame(height: 1)
                    SkeletonRowView(showsAvatar: false, lineCount: 2)
                        .padding(.horizontal, 16)
                }
                .clipShape(cardShape)
                .buddiesGlassCard(cornerRadius: BuddiesTheme.Radius.lg)
            } else if followedThreads.isEmpty {
                quietEmptyCard("You’re caught up — followed threads and Buddy requests show up here.")
            } else {
                VStack(spacing: 0) {
                    let preview = Array(followedThreads.prefix(4))
                    ForEach(Array(preview.enumerated()), id: \.element.root.id) { index, thread in
                        if index > 0 {
                            Rectangle()
                                .fill(theme.landingLine)
                                .frame(height: 1)
                        }
                        waitingRow(thread)
                    }
                }
                .clipShape(cardShape)
                .buddiesGlassCard(cornerRadius: BuddiesTheme.Radius.lg)
            }
        }
    }

    private func waitingRow(_ thread: FollowedThread) -> some View {
        let unreadInfo = Self.unreadState(for: thread.tail)
        let channelLabel = Self.channelDisplayName(thread.channel)
        let authorName = ChannelFeedHelpers.authorName(for: thread.root.author, connection: connection)
        let snippet = ChannelFeedHelpers.plainSnippet(from: thread.root.body, maxLength: 140)

        return Button {
            Haptics.selection()
            onOpenThread(thread.channel.id, thread.root.id)
        } label: {
            Group {
                if isCompactLayout {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 7) {
                            unreadAccentDot(isUnread: unreadInfo.isUnread)

                            Text(authorName)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(unreadInfo.isUnread ? theme.primary : theme.textEmphasis)
                                .lineLimit(1)

                            Text(channelLabel)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(theme.textMuted)
                                .lineLimit(1)

                            Spacer(minLength: 4)

                            if unreadInfo.newCount > 0 {
                                newCountPill(unreadInfo.newCount)
                            }

                            RelativeTimestampText(isoString: thread.root.createdAt)
                        }

                        Text(snippet.isEmpty ? "Thread" : snippet)
                            .font(.system(size: 14, weight: .regular))
                            .foregroundStyle(theme.textPrimary)
                            .lineLimit(2)
                            .truncationMode(.tail)
                            .multilineTextAlignment(.leading)
                    }
                } else {
                    HStack(alignment: .center, spacing: 14) {
                        HStack(spacing: 8) {
                            unreadAccentDot(isUnread: unreadInfo.isUnread)

                            Text(authorName)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(unreadInfo.isUnread ? theme.primary : theme.textEmphasis)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        .frame(width: 168, alignment: .leading)

                        Text(snippet.isEmpty ? "Thread" : snippet)
                            .font(.system(size: 14, weight: .regular))
                            .foregroundStyle(theme.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        HStack(spacing: 8) {
                            if unreadInfo.newCount > 0 {
                                newCountPill(unreadInfo.newCount)
                            }
                            Text(channelLabel)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(theme.textMuted)
                                .lineLimit(1)
                            RelativeTimestampText(isoString: thread.root.createdAt)
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 13)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(LandingRowButtonStyle())
    }

    private func unreadAccentDot(isUnread: Bool) -> some View {
        Circle()
            .fill(isUnread ? theme.primary : theme.textMuted.opacity(0.42))
            .frame(width: 7, height: 7)
            .shadow(
                color: isUnread ? theme.primary.opacity(theme.isLight ? 0.35 : 0.62) : .clear,
                radius: 4
            )
    }

    private func newCountPill(_ count: Int) -> some View {
        Text("\(count) new")
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(theme.textOnAccent)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(theme.primary, in: Capsule())
            .monospacedDigit()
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
        let info = Self.publicChannelInfo(channel)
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
        .buttonStyle(LandingRowButtonStyle())
    }

    // MARK: - Recent Conversations Section

    private var recentConversationsSection: some View {
        let cardShape = RoundedRectangle(cornerRadius: BuddiesTheme.Radius.lg, style: .continuous)

        return VStack(alignment: .leading, spacing: 12) {
            landingSectionHeader(title: "Recent Chats")

            if recentConversations.isEmpty {
                quietEmptyCard("No recent conversations yet.")
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(recentConversations.enumerated()), id: \.element.id) { index, row in
                        if index > 0 {
                            Rectangle()
                                .fill(theme.landingLine)
                                .frame(height: 1)
                        }
                        conversationRow(row)
                    }
                }
                .clipShape(cardShape)
                .buddiesGlassCard(cornerRadius: BuddiesTheme.Radius.lg)
            }
        }
    }

    private func conversationRow(_ row: ConversationRow) -> some View {
        let title = Self.conversationTitle(for: row, connection: connection)
        let providerTint = theme.providerColor(for: row.provider)
        let isLive = row.run == .running || row.run == .streaming

        return Button {
            Haptics.selection()
            onOpenConversation(row.id)
        } label: {
            HStack(spacing: 12) {
                AvatarView(
                    id: row.id,
                    name: title,
                    size: 32,
                    status: isLive ? AvatarStatus.from(row.run) : nil,
                    isActive: isLive
                )

                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(theme.textBright)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    HStack(spacing: 6) {
                        Text(row.provider.uppercased())
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(providerTint)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                providerTint.opacity(0.15),
                                in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                            )
                            .overlay {
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .strokeBorder(providerTint.opacity(0.26), lineWidth: 0.75)
                            }

                        if isLive {
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(row.run == .streaming ? theme.success : theme.primary)
                                    .frame(width: 5, height: 5)
                                Text(row.run == .streaming ? "Streaming" : "Running")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(row.run == .streaming ? theme.success : theme.primary)
                            }
                        } else {
                            Text("\(row.messageCount) msgs")
                                .font(.caption2)
                                .foregroundStyle(theme.textMuted)
                                .monospacedDigit()
                        }
                    }
                }

                Spacer(minLength: 6)

                RelativeTimestampText(epochMillis: row.activityAt)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
            .contentShape(Rectangle())
        }
        .buttonStyle(LandingRowButtonStyle())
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

    private func insertMentionTrigger() {
        if heroDraftText.isEmpty || heroDraftText.last?.isWhitespace == true {
            heroDraftText += "@"
        } else {
            heroDraftText += " @"
        }
        heroFocused = true
    }

    private func toggleDictation() {
        Task {
            if voice.dictationState == .listening {
                let spoken = await voice.stopDictation()
                let trimmed = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    heroDraftText = heroDraftText.isEmpty ? trimmed : "\(heroDraftText) \(trimmed)"
                }
            } else {
                await voice.startDictation()
            }
        }
    }

    private func sendFromHero() {
        let body = heroDraftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty, !isSendingHero, let targetChannel = defaultPostChannel else { return }

        isSendingHero = true
        actionError = nil
        Haptics.impact(.light)

        Task {
            defer { isSendingHero = false }
            do {
                _ = try await connection.channelsStore.sendPost(
                    channelId: targetChannel.id,
                    body: body,
                    replyToId: nil,
                    kind: .inform
                )
                heroDraftText = ""
                heroFocused = false
                Haptics.notification(.success)
                onOpenChannel(targetChannel)
            } catch {
                actionError = error.localizedDescription
                Haptics.notification(.error)
            }
        }
    }

    private func switchWorkspace(to workspaceId: String) {
        guard workspaceId != activeWorkspaceId else { return }
        Haptics.selection()
        selectedHeroChannelId = nil
        connection.selectWorkspace(workspaceId)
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
        guard let url = connection.authenticatedWebURL(forPath: tab.path(for: buddy.id)) else {
            actionError = "Could not build web URL for \(buddy.name)."
            return
        }
        activeWebSheet = BuddyWebSheet(buddyName: buddy.name, tab: tab, url: url)
    }

    private func loadWorkspaceContent() async {
        guard let workspaceId = activeWorkspaceId else { return }
        isInitialLoading = true
        defer { isInitialLoading = false }
        async let channels: Void = connection.channelsStore.loadChannels(workspaceId: workspaceId)
        async let threads: Void = connection.channelsStore.loadFollowedThreads(workspaceId: workspaceId)
        _ = await (channels, threads)
    }

    private func refreshAll() async {
        async let overview: Void = connection.refreshOverview()
        async let unread: Void = connection.refreshUnread()
        async let themeSync: Void = connection.refreshThemeSettings()
        _ = await (overview, unread, themeSync)
        if let workspaceId = activeWorkspaceId {
            async let channels: Void = connection.channelsStore.loadChannels(workspaceId: workspaceId)
            async let threads: Void = connection.channelsStore.loadFollowedThreads(workspaceId: workspaceId)
            _ = await (channels, threads)
        }
    }

    // MARK: - Formatting Helpers

    private static func publicChannelInfo(_ channel: Channel) -> (name: String, purpose: String) {
        if case let .public(name, purpose) = channel.kind {
            return (name, purpose)
        }
        return (channel.id, "")
    }

    private static func channelDisplayName(_ channel: Channel) -> String {
        switch channel.kind {
        case let .public(name, _):
            return "#\(name)"
        case .direct:
            return "Direct Message"
        case let .task(taskId):
            return "Task \(taskId.prefix(6))"
        case let .unknown(raw):
            return "#\(raw)"
        }
    }

    private static func unreadState(for tail: ThreadTail) -> (isUnread: Bool, newCount: Int) {
        switch tail {
        case let .unread(hidden, posts):
            return (true, hidden + posts.count)
        case .caughtUp, .unknown:
            return (false, 0)
        }
    }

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

// MARK: - Landing Interaction Styles

/// Subtle press and hover wash for grouped rows inside glass cards.
private struct LandingRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        LandingRowBody(configuration: configuration)
    }

    private struct LandingRowBody: View {
        @Environment(\.buddiesTheme) private var theme
        @State private var isHovered = false
        let configuration: ButtonStyle.Configuration

        var body: some View {
            configuration.label
                .background(
                    (configuration.isPressed || isHovered)
                        ? theme.landingCardHover
                        : Color.clear
                )
                .onHover { hovering in
                    isHovered = hovering
                }
                .animation(.easeOut(duration: 0.14), value: configuration.isPressed)
                .animation(.easeOut(duration: 0.14), value: isHovered)
        }
    }
}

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

/// Crisp micro-scale spring feedback for compact composer controls.
private struct LandingScaleButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.93 : 1.0)
            .opacity(configuration.isPressed ? 0.88 : 1.0)
            .animation(.spring(response: 0.18, dampingFraction: 0.78), value: configuration.isPressed)
    }
}
