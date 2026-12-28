import BuddiesCore
import BuddiesVoice
import BuddiesWire
import SwiftUI

/// Desktop-unified Workspace Home (`ChannelLanding.css` / `landing@phone.png`):
/// drifting aurora hero, bold display headline, elevated Material 3 quick-start composer,
/// translucent glass cards for Waiting on you / followed threads, channels, glowing Buddy
/// sigils, and recent conversations.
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

    @Environment(\.buddiesTheme) private var theme

    private let connection: AppConnectionStore
    private let voice: VoiceCoordinator
    private let onOpenChannel: (Channel) -> Void
    private let onOpenThread: (_ channelId: String, _ rootPostId: String) -> Void
    private let onOpenConversation: (String) -> Void
    private let onOpenSettings: () -> Void

    @State private var heroDraftText = ""
    @State private var heroFocused = false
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

    /// Preferred channel for the Home hero composer (`#general`, or first public channel).
    private var defaultPostChannel: Channel? {
        publicChannels.first { channel in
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
                    // Desktop signature drifting aurora behind hero
                    AuroraBackgroundView(height: 360)
                        .offset(y: -48)

                    LazyVStack(alignment: .leading, spacing: 26) {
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
                    .padding(.horizontal, 18)
                    .padding(.top, 16)
                    .padding(.bottom, 32)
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

    // MARK: - Hero Section (Aurora + Headline + Elevated Material 3 Composer)

    private var heroSection: some View {
        VStack(spacing: 18) {
            VStack(spacing: 6) {
                Text("What should the team build next?")
                    .font(.system(size: 31, weight: .heavy, design: .default))
                    .tracking(-0.8)
                    .foregroundStyle(theme.textBright)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 12)
            }

            VStack(spacing: 8) {
                if let activeMention {
                    MentionAutocompleteBar(
                        query: activeMention.query,
                        buddies: activeBuddies,
                        onSelect: { buddy in
                            heroDraftText = MentionParser.insertMention(buddy: buddy, into: heroDraftText)
                        }
                    )
                }

                VoiceInputBar(voice: voice) { dictated in
                    let trimmed = dictated.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return }
                    heroDraftText = heroDraftText.isEmpty ? trimmed : "\(heroDraftText) \(trimmed)"
                }

                heroComposerCard
            }

            // Quiet "Working now" live chip strip (matches desktop .landing-working)
            let runningChats = connection.conversationsStore.rows.filter {
                $0.run == .running || $0.run == .streaming
            }
            if !runningChats.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(theme.success)
                                .frame(width: 7, height: 7)
                            Text("Working now")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(theme.textMuted)
                        }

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
                                .background(theme.landingCard, in: Capsule())
                                .overlay {
                                    Capsule().strokeBorder(theme.landingLine, lineWidth: 1)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 2)
                }
            }
        }
    }

    private var heroComposerCard: some View {
        let hasText = !heroDraftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let canSend = hasText && !isSendingHero && defaultPostChannel != nil

        return VStack(alignment: .leading, spacing: 6) {
            ExpandingTextView(
                text: $heroDraftText,
                placeholder: "Describe the work — @mention a Buddy to start it",
                minHeight: 54,
                maxHeight: 140,
                isFocused: $heroFocused,
                onSubmit: sendFromHero
            )
            .padding(.horizontal, 14)
            .padding(.top, 10)

            HStack(spacing: 8) {
                Button {
                    Haptics.selection()
                    if heroDraftText.isEmpty || heroDraftText.last?.isWhitespace == true {
                        heroDraftText += "@"
                    } else {
                        heroDraftText += " @"
                    }
                    heroFocused = true
                } label: {
                    HStack(spacing: 5) {
                        Text("@")
                            .font(.system(size: 12, weight: .bold, design: .monospaced))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(theme.rawTextBright.withAlpha(0.08).color, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                        Text("Mention")
                            .font(.caption.weight(.medium))
                    }
                    .foregroundStyle(theme.textSecondary)
                }
                .buttonStyle(.plain)

                if let targetChannel = defaultPostChannel {
                    let info = Self.publicChannelInfo(targetChannel)
                    Text("· #\(info.name)")
                        .font(.caption)
                        .foregroundStyle(theme.textMuted)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Button {
                    Haptics.impact(.light)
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
                } label: {
                    Image(systemName: voice.dictationState == .listening ? "waveform" : "mic")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(voice.dictationState == .listening ? theme.danger : theme.textSecondary)
                        .frame(width: 30, height: 30)
                        .background(
                            voice.dictationState == .listening
                                ? theme.dangerSoft
                                : theme.rawTextBright.withAlpha(0.07).color,
                            in: Circle()
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dictate prompt")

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
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 10)
        }
        .buddiesElevation(
            heroFocused ? .level3 : .level2,
            cornerRadius: BuddiesTheme.Radius.lg,
            showBorder: true,
            borderColor: heroFocused ? theme.borderEmphasis : theme.landingLine,
            specularTop: true
        )
        .animation(.easeOut(duration: 0.16), value: heroFocused)
    }

    // MARK: - Waiting On You / Followed Threads (Matches desktop .landing-requests)

    private var waitingSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            landingSectionHeader(
                title: "Waiting on you",
                count: waitingCount > 0 ? waitingCount : nil,
                trailingTitle: followedThreads.count > 4 ? "All (\(followedThreads.count))" : nil
            ) {
                if let first = followedThreads.first {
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
                .buddiesGlassCard()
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
                .buddiesGlassCard()
            }
        }
    }

    private func waitingRow(_ thread: FollowedThread) -> some View {
        let unreadInfo = Self.unreadState(for: thread.tail)
        let channelLabel = Self.channelDisplayName(thread.channel)
        let authorName = ChannelFeedHelpers.authorName(for: thread.root.author, connection: connection)
        let snippet = ChannelFeedHelpers.plainSnippet(from: thread.root.body, maxLength: 130)

        return Button {
            Haptics.selection()
            onOpenThread(thread.channel.id, thread.root.id)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 7) {
                    Circle()
                        .fill(unreadInfo.isUnread ? theme.primary : theme.textMuted.opacity(0.45))
                        .frame(width: 7, height: 7)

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
                        Text("\(unreadInfo.newCount) new")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(theme.textOnAccent)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(theme.primary, in: Capsule())
                    }

                    RelativeTimestampText(isoString: thread.root.createdAt)
                }

                Text(snippet.isEmpty ? "Thread" : snippet)
                    .font(.system(size: 14, weight: .regular))
                    .foregroundStyle(theme.textPrimary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 13)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Buddies Team Cards (Horizontal glass cards with glowing sigils)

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
                    .padding(.vertical, 2)
                }
            }
        }
    }

    private func buddyTile(_ buddy: Buddy) -> some View {
        let counts = taskCountByBuddyId[buddy.id]
        let isOpening = openingBuddyId == buddy.id

        return Button {
            openBuddyDirect(buddy)
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top) {
                    AvatarView(buddy: buddy, size: 38)

                    Spacer(minLength: 8)

                    if isOpening {
                        ProgressView()
                            .controlSize(.small)
                            .tint(theme.primary)
                    } else if let counts, counts.blocked > 0 {
                        Text("\(counts.blocked) blocked")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(theme.danger)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(theme.dangerSoft, in: Capsule())
                    } else if let counts, counts.open > 0 {
                        Text("\(counts.open) open")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(theme.textSecondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(theme.rawTextBright.withAlpha(0.07).color, in: Capsule())
                    }
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(buddy.name)
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(theme.textBright)
                        .lineLimit(1)

                    Text(buddy.role.isEmpty ? buddy.slug : buddy.role)
                        .font(.system(size: 12))
                        .foregroundStyle(theme.textSecondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
            }
            .padding(14)
            .frame(width: 196, alignment: .leading)
            .buddiesGlassCard(cornerRadius: BuddiesTheme.Radius.lg)
        }
        .buttonStyle(.plain)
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
        VStack(alignment: .leading, spacing: 12) {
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
                .buddiesGlassCard()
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
                .buddiesGlassCard()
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
            HStack(spacing: 10) {
                Text("#")
                    .font(.system(size: 16, weight: .semibold, design: .monospaced))
                    .foregroundStyle(hasUnread ? theme.primary : theme.textMuted)
                    .frame(width: 18)

                VStack(alignment: .leading, spacing: 2) {
                    Text(info.name)
                        .font(.system(size: 15, weight: hasUnread ? .bold : .medium))
                        .foregroundStyle(hasUnread ? theme.textBright : theme.textPrimary)
                        .lineLimit(1)

                    if !info.purpose.isEmpty {
                        Text(info.purpose)
                            .font(.caption)
                            .foregroundStyle(theme.textSecondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 4)

                if hasUnread {
                    Circle()
                        .fill(theme.primary)
                        .frame(width: 7, height: 7)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Recent Conversations Section

    private var recentConversationsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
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
                .buddiesGlassCard()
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

                    HStack(spacing: 6) {
                        Text(row.provider.uppercased())
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(providerTint)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(providerTint.opacity(0.18), in: RoundedRectangle(cornerRadius: 4, style: .continuous))

                        if isLive {
                            Text(row.run == .streaming ? "Streaming" : "Running")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(row.run == .streaming ? theme.success : theme.primary)
                        } else {
                            Text("\(row.messageCount) msgs")
                                .font(.caption2)
                                .foregroundStyle(theme.textMuted)
                                .monospacedDigit()
                        }
                    }
                }

                Spacer(minLength: 4)

                RelativeTimestampText(epochMillis: row.activityAt)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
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
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .font(.system(size: 17, weight: .bold))
                .tracking(-0.2)
                .foregroundStyle(theme.textBright)

            if let count {
                Text("\(count)")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(theme.textBright)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(theme.primary.opacity(0.26), in: Capsule())
                    .monospacedDigit()
            }

            Spacer(minLength: 0)

            if let trailingTitle, let trailingAction {
                Button(action: trailingAction) {
                    Text(trailingTitle)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(theme.textSecondary)
                }
                .buttonStyle(.plain)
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
            .buddiesGlassCard()
    }

    // MARK: - Actions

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

    private static func unreadState(for tail: FollowedThreadTail) -> (isUnread: Bool, newCount: Int) {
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
