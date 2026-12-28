import BuddiesCore
import BuddiesVoice
import BuddiesWire
import SwiftUI

/// Workspace overview home screen: workspace switcher, connection banner, voice engine
/// readiness pill, unread summary strip, followed threads, channels, active Buddies roster,
/// and recent conversations.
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

    private let connection: AppConnectionStore
    private let voice: VoiceCoordinator
    private let onOpenChannel: (Channel) -> Void
    private let onOpenThread: (_ channelId: String, _ rootPostId: String) -> Void
    private let onOpenConversation: (String) -> Void
    private let onOpenSettings: () -> Void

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

    private var workspaceUnread: OwnerUnread? {
        guard let unread = connection.unread else { return nil }
        if let workspaceId = activeWorkspaceId, unread.workspaceId == workspaceId {
            return unread
        }
        return unread
    }

    private var unreadThreadsCount: Int {
        if let unread = workspaceUnread,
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

    private var unreadChannelsCount: Int {
        if let unread = workspaceUnread,
           let workspaceId = activeWorkspaceId,
           unread.workspaceId == workspaceId {
            return unread.unreadChannels
        }
        return unreadThreadChannelIds.count
    }

    private var pendingRequestsCount: Int {
        guard let unread = workspaceUnread,
              let workspaceId = activeWorkspaceId,
              unread.workspaceId == workspaceId else {
            return 0
        }
        return unread.requests
    }

    public var body: some View {
        VStack(spacing: 0) {
            ConnectionBannerView(state: connection.connectionState) {
                Task { await connection.reconnectNow() }
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: BuddiesTheme.Spacing.lg) {
                    voiceStatusPill

                    if let errorText = actionError ?? connection.lastError {
                        InlineErrorCard(message: errorText) {
                            actionError = nil
                            Task { await refreshAll() }
                        }
                    }

                    if activeWorkspace == nil {
                        missingWorkspaceContent
                    } else {
                        unreadSummaryStrip
                        threadsSection
                        channelsSection
                        buddiesSection
                        recentConversationsSection
                    }
                }
                .padding(.horizontal, BuddiesTheme.Spacing.lg)
                .padding(.top, BuddiesTheme.Spacing.md)
                .padding(.bottom, BuddiesTheme.Spacing.xl)
            }
            .background(BuddiesTheme.canvas)
            .refreshable {
                await refreshAll()
            }
        }
        .background(BuddiesTheme.canvas)
        .navigationTitle(activeWorkspace?.name ?? "Home")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                workspaceSwitcherMenu
            }
            ToolbarItem(placement: .topBarTrailing) {
                settingsButton
            }
        }
        #else
        .toolbar {
            ToolbarItem(placement: .navigation) {
                workspaceSwitcherMenu
            }
            ToolbarItem(placement: .primaryAction) {
                settingsButton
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

    // MARK: - Toolbar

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
            HStack(spacing: 5) {
                Image(systemName: "square.stack.3d.up.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(BuddiesTheme.accent)
                Text(activeWorkspace?.name ?? "Workspace")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(BuddiesTheme.textPrimary)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(BuddiesTheme.textTertiary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(BuddiesTheme.surface, in: Capsule())
            .overlay {
                Capsule().strokeBorder(BuddiesTheme.hairline, lineWidth: 1)
            }
        }
        .accessibilityLabel("Switch workspace")
    }

    private var settingsButton: some View {
        Button {
            Haptics.impact(.light)
            onOpenSettings()
        } label: {
            Image(systemName: "gearshape")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(BuddiesTheme.textPrimary)
        }
        .accessibilityLabel("Settings")
    }

    // MARK: - Voice Engine Status Pill

    private var voiceStatusPill: some View {
        Button {
            Haptics.impact(.light)
            onOpenSettings()
        } label: {
            HStack(spacing: BuddiesTheme.Spacing.sm) {
                Image(systemName: voice.isSpeaking ? "waveform" : "waveform.circle.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(voiceAccentColor)
                    .symbolEffect(.variableColor, isActive: voice.isSpeaking)

                HStack(spacing: 6) {
                    voiceMiniStatus(label: "Kokoro", status: voice.ttsStatus)
                    Text("·")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(BuddiesTheme.textTertiary)
                    voiceMiniStatus(label: "Parakeet", status: voice.sttStatus)
                }

                Spacer(minLength: BuddiesTheme.Spacing.xs)

                Text(voice.ttsStatus.isReady && voice.sttStatus.isReady ? "On-device" : "Configure")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(BuddiesTheme.textSecondary)

                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(BuddiesTheme.textTertiary)
            }
            .padding(.horizontal, BuddiesTheme.Spacing.md)
            .padding(.vertical, 10)
            .buddiesSurface(cornerRadius: BuddiesTheme.Radius.pill)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Voice engines: Kokoro \(voice.ttsStatus.statusLabel), Parakeet \(voice.sttStatus.statusLabel). Open settings.")
    }

    private func voiceMiniStatus(label: String, status: VoiceEngineStatus) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(Self.statusColor(for: status))
                .frame(width: 7, height: 7)
            Text(label)
                .font(.caption.weight(.semibold))
                .foregroundStyle(BuddiesTheme.textPrimary)
            Text(Self.shortStatusText(for: status))
                .font(.caption)
                .foregroundStyle(BuddiesTheme.textSecondary)
                .lineLimit(1)
        }
    }

    private var voiceAccentColor: Color {
        if voice.isSpeaking {
            return BuddiesTheme.accent
        }
        if voice.ttsStatus.isReady || voice.sttStatus.isReady {
            return BuddiesTheme.success
        }
        if case .error = voice.ttsStatus { return BuddiesTheme.danger }
        if case .error = voice.sttStatus { return BuddiesTheme.danger }
        return BuddiesTheme.textSecondary
    }

    private static func statusColor(for status: VoiceEngineStatus) -> Color {
        switch status {
        case .ready: return BuddiesTheme.success
        case .loading, .downloading: return BuddiesTheme.warning
        case .error: return BuddiesTheme.danger
        case .unloaded: return BuddiesTheme.textTertiary
        }
    }

    private static func shortStatusText(for status: VoiceEngineStatus) -> String {
        switch status {
        case .ready: return "Ready"
        case .loading: return "Loading"
        case .downloading(let progress):
            let percent = Int((max(0, min(1, progress)) * 100).rounded())
            return "\(percent)%"
        case .error: return "Error"
        case .unloaded: return "Off"
        }
    }

    // MARK: - Unread Summary Strip

    private var unreadSummaryStrip: some View {
        HStack(spacing: BuddiesTheme.Spacing.sm) {
            summaryMetricTile(
                icon: "bubble.left.and.text.bubble.right.fill",
                title: "Threads",
                count: unreadThreadsCount,
                tint: unreadThreadsCount > 0 ? BuddiesTheme.accent : BuddiesTheme.textTertiary
            ) {
                if let firstUnread = followedThreads.first(where: {
                    if case .unread = $0.tail { return true }
                    return false
                }) ?? followedThreads.first {
                    onOpenThread(firstUnread.channel.id, firstUnread.root.id)
                }
            }

            summaryMetricTile(
                icon: "number",
                title: "Channels",
                count: unreadChannelsCount,
                tint: unreadChannelsCount > 0 ? BuddiesTheme.accent : BuddiesTheme.textTertiary
            ) {
                if let target = publicChannels.first(where: { unreadThreadChannelIds.contains($0.id) })
                    ?? publicChannels.first {
                    onOpenChannel(target)
                }
            }

            summaryMetricTile(
                icon: "bell.badge.fill",
                title: "Requests",
                count: pendingRequestsCount,
                tint: pendingRequestsCount > 0 ? BuddiesTheme.warning : BuddiesTheme.textTertiary
            ) {
                if let firstUnread = followedThreads.first {
                    onOpenThread(firstUnread.channel.id, firstUnread.root.id)
                }
            }
        }
    }

    private func summaryMetricTile(
        icon: String,
        title: String,
        count: Int,
        tint: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            Haptics.selection()
            action()
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 4) {
                    Image(systemName: icon)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(tint)
                    Spacer(minLength: 0)
                    Text("\(count)")
                        .font(.headline.weight(.bold))
                        .foregroundStyle(count > 0 ? BuddiesTheme.textPrimary : BuddiesTheme.textSecondary)
                        .monospacedDigit()
                }
                Text(title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(BuddiesTheme.textSecondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, BuddiesTheme.Spacing.md)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .buddiesSurface(cornerRadius: BuddiesTheme.Radius.md)
        }
        .buttonStyle(.plain)
    }

    // MARK: - Threads Section

    private var threadsSection: some View {
        VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.sm) {
            sectionHeader(
                title: "Threads",
                icon: "bubble.left.and.text.bubble.right",
                badgeCount: unreadThreadsCount
            )

            if isInitialLoading && followedThreads.isEmpty {
                VStack(spacing: 0) {
                    SkeletonRowView(showsAvatar: false, lineCount: 2)
                        .padding(.horizontal, BuddiesTheme.Spacing.md)
                    Divider().padding(.leading, BuddiesTheme.Spacing.md)
                    SkeletonRowView(showsAvatar: false, lineCount: 2)
                        .padding(.horizontal, BuddiesTheme.Spacing.md)
                }
                .buddiesSurface()
            } else if followedThreads.isEmpty {
                compactEmptyRow(icon: "text.bubble", message: "No followed threads yet.")
            } else {
                VStack(spacing: 0) {
                    let preview = Array(followedThreads.prefix(4))
                    ForEach(Array(preview.enumerated()), id: \.element.root.id) { index, thread in
                        if index > 0 {
                            Divider()
                                .overlay(BuddiesTheme.hairline)
                                .padding(.leading, BuddiesTheme.Spacing.md)
                        }
                        followedThreadRow(thread)
                    }
                }
                .buddiesSurface()
            }
        }
    }

    private func followedThreadRow(_ thread: FollowedThread) -> some View {
        let unreadInfo = Self.unreadState(for: thread.tail)
        let channelLabel = Self.channelDisplayName(thread.channel)
        let snippet = thread.root.body
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return Button {
            Haptics.selection()
            onOpenThread(thread.channel.id, thread.root.id)
        } label: {
            HStack(alignment: .top, spacing: BuddiesTheme.Spacing.md) {
                Circle()
                    .fill(unreadInfo.isUnread ? BuddiesTheme.accent : BuddiesTheme.hairline)
                    .frame(width: 8, height: 8)
                    .padding(.top, 6)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(channelLabel)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(unreadInfo.isUnread ? BuddiesTheme.accent : BuddiesTheme.textSecondary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        RelativeTimestampText(isoString: thread.root.createdAt)
                    }

                    Text(snippet.isEmpty ? "Thread" : snippet)
                        .font(.subheadline.weight(unreadInfo.isUnread ? .semibold : .regular))
                        .foregroundStyle(BuddiesTheme.textPrimary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)

                    HStack(spacing: 8) {
                        Text(thread.replies == 1 ? "1 reply" : "\(thread.replies) replies")
                            .font(.caption)
                            .foregroundStyle(BuddiesTheme.textTertiary)
                        if unreadInfo.newCount > 0 {
                            Text("\(unreadInfo.newCount) new")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(BuddiesTheme.accent, in: Capsule())
                        }
                    }
                }
            }
            .padding(.horizontal, BuddiesTheme.Spacing.md)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Channels Section

    private var channelsSection: some View {
        VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.sm) {
            sectionHeader(
                title: "Channels",
                icon: "number",
                badgeCount: unreadChannelsCount
            )

            if isInitialLoading && publicChannels.isEmpty {
                VStack(spacing: 0) {
                    SkeletonRowView(showsAvatar: false, lineCount: 1)
                        .padding(.horizontal, BuddiesTheme.Spacing.md)
                    Divider().padding(.leading, BuddiesTheme.Spacing.md)
                    SkeletonRowView(showsAvatar: false, lineCount: 1)
                        .padding(.horizontal, BuddiesTheme.Spacing.md)
                }
                .buddiesSurface()
            } else if publicChannels.isEmpty {
                compactEmptyRow(icon: "number.square", message: "No channels in this workspace yet.")
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(publicChannels.enumerated()), id: \.element.id) { index, channel in
                        if index > 0 {
                            Divider()
                                .overlay(BuddiesTheme.hairline)
                                .padding(.leading, 44)
                        }
                        channelRow(channel)
                    }
                }
                .buddiesSurface()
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
            HStack(spacing: BuddiesTheme.Spacing.md) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(hasUnread ? BuddiesTheme.accentSoft : BuddiesTheme.codeBackground)
                        .frame(width: 28, height: 28)
                    Image(systemName: "number")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(hasUnread ? BuddiesTheme.accent : BuddiesTheme.textSecondary)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(info.name)
                        .font(.subheadline.weight(hasUnread ? .bold : .medium))
                        .foregroundStyle(BuddiesTheme.textPrimary)
                        .lineLimit(1)

                    if !info.purpose.isEmpty {
                        Text(info.purpose)
                            .font(.caption)
                            .foregroundStyle(BuddiesTheme.textSecondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 4)

                if hasUnread {
                    Circle()
                        .fill(BuddiesTheme.accent)
                        .frame(width: 8, height: 8)
                }

                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(BuddiesTheme.textTertiary)
            }
            .padding(.horizontal, BuddiesTheme.Spacing.md)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Buddies Roster Section

    private var buddiesSection: some View {
        VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.sm) {
            sectionHeader(
                title: "Buddies",
                icon: "person.2.fill",
                badgeCount: 0,
                trailingText: activeBuddies.isEmpty ? nil : "\(activeBuddies.count)"
            )

            if activeBuddies.isEmpty {
                compactEmptyRow(icon: "person.2", message: "No active Buddies in this workspace.")
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(activeBuddies.enumerated()), id: \.element.id) { index, buddy in
                        if index > 0 {
                            Divider()
                                .overlay(BuddiesTheme.hairline)
                                .padding(.leading, 60)
                        }
                        buddyRow(buddy)
                    }
                }
                .buddiesSurface()
            }
        }
    }

    private func buddyRow(_ buddy: Buddy) -> some View {
        let counts = taskCountByBuddyId[buddy.id]
        let isOpening = openingBuddyId == buddy.id

        return HStack(spacing: BuddiesTheme.Spacing.md) {
            Button {
                openBuddyDirect(buddy)
            } label: {
                HStack(spacing: BuddiesTheme.Spacing.md) {
                    AvatarView(buddy: buddy, size: 36)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(buddy.name)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(BuddiesTheme.textPrimary)
                                .lineLimit(1)

                            if let counts, counts.blocked > 0 {
                                Text("\(counts.blocked) blocked")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(BuddiesTheme.danger)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1)
                                    .background(BuddiesTheme.danger.opacity(0.12), in: Capsule())
                            } else if let counts, counts.open > 0 {
                                Text("\(counts.open) open")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(BuddiesTheme.textSecondary)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1)
                                    .background(BuddiesTheme.codeBackground, in: Capsule())
                            }
                        }

                        Text(buddy.role.isEmpty ? buddy.slug : buddy.role)
                            .font(.caption)
                            .foregroundStyle(BuddiesTheme.textSecondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)

                    if isOpening {
                        ProgressView()
                            .controlSize(.small)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isOpening)

            Menu {
                Button {
                    openBuddyDirect(buddy)
                } label: {
                    Label("Open DM", systemImage: "bubble.left")
                }

                Divider()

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
            } label: {
                Image(systemName: "info.circle")
                    .font(.body)
                    .foregroundStyle(BuddiesTheme.textSecondary)
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("\(buddy.name) info, memory and schedules")
        }
        .padding(.horizontal, BuddiesTheme.Spacing.md)
        .padding(.vertical, 9)
        .contextMenu {
            Button {
                openBuddyDirect(buddy)
            } label: {
                Label("Message \(buddy.name)", systemImage: "bubble.left")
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
        }
    }

    // MARK: - Recent Conversations Section

    private var recentConversationsSection: some View {
        VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.sm) {
            sectionHeader(
                title: "Recent Conversations",
                icon: "clock.arrow.circlepath",
                badgeCount: 0
            )

            if recentConversations.isEmpty {
                compactEmptyRow(icon: "bubble.left.and.bubble.right", message: "No recent conversations.")
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(recentConversations.enumerated()), id: \.element.id) { index, row in
                        if index > 0 {
                            Divider()
                                .overlay(BuddiesTheme.hairline)
                                .padding(.leading, BuddiesTheme.Spacing.md)
                        }
                        conversationRow(row)
                    }
                }
                .buddiesSurface()
            }
        }
    }

    private func conversationRow(_ row: ConversationRow) -> some View {
        let status = AvatarStatus.from(row.run)
        let title = row.label.trimmingCharacters(in: .whitespacesAndNewlines)

        return Button {
            Haptics.selection()
            onOpenConversation(row.id)
        } label: {
            HStack(spacing: BuddiesTheme.Spacing.md) {
                Circle()
                    .fill(status.color)
                    .frame(width: 8, height: 8)
                    .accessibilityLabel(status.accessibilityLabel)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title.isEmpty ? "Untitled conversation" : title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(BuddiesTheme.textPrimary)
                        .lineLimit(1)

                    HStack(spacing: 6) {
                        Text(row.provider)
                            .font(.caption)
                            .foregroundStyle(BuddiesTheme.textSecondary)
                        Text("·")
                            .font(.caption)
                            .foregroundStyle(BuddiesTheme.textTertiary)
                        Text(row.messageCount == 1 ? "1 message" : "\(row.messageCount) messages")
                            .font(.caption)
                            .foregroundStyle(BuddiesTheme.textTertiary)
                    }
                }

                Spacer(minLength: 4)

                RelativeTimestampText(epochMillis: row.activityAt)

                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(BuddiesTheme.textTertiary)
            }
            .padding(.horizontal, BuddiesTheme.Spacing.md)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Helpers & Empty States

    private var missingWorkspaceContent: some View {
        Group {
            if connection.isConnecting {
                VStack(spacing: BuddiesTheme.Spacing.md) {
                    SkeletonRowView(showsAvatar: true, lineCount: 2)
                    SkeletonRowView(showsAvatar: true, lineCount: 2)
                    SkeletonRowView(showsAvatar: true, lineCount: 2)
                }
                .padding(BuddiesTheme.Spacing.md)
                .buddiesSurface()
            } else {
                EmptyStateView(
                    icon: "square.stack.3d.up",
                    title: "No Workspace Selected",
                    message: "Connect to a Buddies server or refresh to load your workspaces.",
                    actionTitle: "Refresh"
                ) {
                    Task { await refreshAll() }
                }
            }
        }
    }

    private func sectionHeader(
        title: String,
        icon: String,
        badgeCount: Int,
        trailingText: String? = nil
    ) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.caption.weight(.semibold))
                .foregroundStyle(BuddiesTheme.textTertiary)
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(BuddiesTheme.textSecondary)

            if badgeCount > 0 {
                Text("\(badgeCount)")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(BuddiesTheme.accent, in: Capsule())
                    .monospacedDigit()
            }

            Spacer(minLength: 4)

            if let trailingText {
                Text(trailingText)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(BuddiesTheme.textTertiary)
                    .monospacedDigit()
            }
        }
        .padding(.horizontal, 2)
    }

    private func compactEmptyRow(icon: String, message: String) -> some View {
        HStack(spacing: BuddiesTheme.Spacing.sm) {
            Image(systemName: icon)
                .font(.subheadline)
                .foregroundStyle(BuddiesTheme.textTertiary)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(BuddiesTheme.textSecondary)
            Spacer(minLength: 0)
        }
        .padding(BuddiesTheme.Spacing.md)
        .buddiesSurface()
    }

    // MARK: - Actions

    private func switchWorkspace(to workspaceId: String) {
        guard workspaceId != activeWorkspaceId else { return }
        Haptics.selection()
        connection.selectWorkspace(workspaceId)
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
        actionError = nil
        async let overview: Void = connection.refreshOverview()
        async let unread: Void = connection.refreshUnread()
        _ = await (overview, unread)
        if let workspaceId = activeWorkspaceId {
            async let channels: Void = connection.channelsStore.loadChannels(workspaceId: workspaceId)
            async let threads: Void = connection.channelsStore.loadFollowedThreads(workspaceId: workspaceId)
            _ = await (channels, threads)
        }
    }

    private func openBuddyDirect(_ buddy: Buddy) {
        guard openingBuddyId == nil else { return }
        Haptics.impact(.light)
        openingBuddyId = buddy.id
        actionError = nil
        Task {
            defer { openingBuddyId = nil }
            do {
                let response = try await connection.channelsStore.openBuddyDirect(buddyId: buddy.id)
                onOpenConversation(response.conversationId)
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    private func openWebSheet(for buddy: Buddy, tab: BuddyWebTab) {
        let path = tab.path(for: buddy.id)
        guard let baseURL = connection.activeProfile?.baseURL,
              let url = URL(string: path, relativeTo: baseURL)?.absoluteURL else {
            actionError = "Connect to a server to open \(buddy.name)'s \(tab.titleSuffix.lowercased())."
            return
        }
        activeWebSheet = BuddyWebSheet(buddyName: buddy.name, tab: tab, url: url)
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
        case .public(let name, _):
            return "#\(name)"
        case .direct:
            return "Direct Message"
        case .task(let taskId):
            return "Task \(taskId)"
        case .unknown(let raw):
            return raw
        }
    }

    private static func unreadState(for tail: ThreadTail) -> (isUnread: Bool, newCount: Int) {
        switch tail {
        case let .unread(hidden, posts):
            return (true, max(1, hidden + posts.count))
        case .caughtUp, .unknown:
            return (false, 0)
        }
    }
}
