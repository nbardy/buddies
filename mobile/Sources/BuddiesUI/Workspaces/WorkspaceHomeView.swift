import BuddiesCore
import BuddiesVoice
import BuddiesWire
import SwiftUI

/// Project home with a quick-start `NativeComposerBar`, live workers, pinned/recent Tasks,
/// "Waiting on you" requests, followed threads, starred Buddies and channels.
public struct WorkspaceHomeView: View {
    private struct WorkingChip: Identifiable {
        let id: String
        let name: String
        let subtitle: String?
        let buddyId: String?
        let conversationId: String?
    }

    private struct TaskProgressSummary {
        let done: Int
        let total: Int
        let blocked: Int
        let hasChildren: Bool
    }
    private static let contentMaxWidth: CGFloat = 760
    private static let defaultTasksShown = 6
    private static let defaultRequestsShown = 3

    @Environment(\.buddiesTheme) private var theme
    @Environment(\.openDestination) private var openDestination
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    private let connection: AppConnectionStore
    private let voice: VoiceCoordinator
    private let preferences: PreferencesStore = .shared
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
    @State private var showNewWorkspaceSheet = false

    @State private var workspaceTasks: [TaskSummary] = []
    @State private var workspaceInbox: Inbox?
    @State private var liveRuns: [Run] = []
    @State private var taskQuery = ""
    @State private var showAllTasks = false
    @State private var showAllRequests = false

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
        isCompactLayout ? 24 : 32
    }

    private var activeWorkspace: WorkspaceRoster? {
        connection.selectedWorkspace
    }

    private var activeWorkspaceId: String? {
        activeWorkspace?.id
    }

    private var publicChannels: [Channel] {
        guard let workspaceId = activeWorkspaceId else { return [] }
        let raw = ChannelFeedHelpers.publicChannels(in: workspaceId, connection: connection)
        return PreferencesStore.sortedChannels(raw, starred: preferences.starredChannelIDs)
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

    private var defaultPostChannelName: String {
        guard let defaultPostChannel else { return "" }
        return ChannelFeedHelpers.publicChannelInfo(defaultPostChannel).name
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
        let raw = ChannelFeedHelpers.activeBuddies(in: workspaceId, connection: connection)
        return PreferencesStore.sortedBuddies(raw, starred: preferences.starredBuddyIDs)
    }

    private var liveBuddyIds: Set<String> {
        var ids = Set(liveRuns.map(\.buddyId))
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

    private var pendingRequests: [Post] {
        guard let workspaceInbox else { return [] }
        return WorkspaceWave2API.inboxRequests(workspaceInbox)
    }

    private var workingNowChips: [WorkingChip] {
        var chips: [WorkingChip] = []
        var seenBuddyIds = Set<String>()

        // Prefer live runs grouped per Buddy (matching web ChannelLanding.tsx WorkingNow).
        var allQueuedByBuddy: [String: Bool] = [:]
        var buddyOrder: [String] = []
        for run in liveRuns {
            if allQueuedByBuddy[run.buddyId] == nil {
                buddyOrder.append(run.buddyId)
                allQueuedByBuddy[run.buddyId] = run.status == .queued
            } else {
                allQueuedByBuddy[run.buddyId] = (allQueuedByBuddy[run.buddyId] ?? false) && (run.status == .queued)
            }
        }
        for buddyId in buddyOrder {
            seenBuddyIds.insert(buddyId)
            let name = connection.buddy(for: buddyId)?.name ?? "Buddy"
            let queued = allQueuedByBuddy[buddyId] == true
            chips.append(
                WorkingChip(
                    id: "buddy:\(buddyId)",
                    name: name,
                    subtitle: queued ? "queued" : nil,
                    buddyId: buddyId,
                    conversationId: nil
                )
            )
        }

        // Include running conversation rows not already represented by liveRuns.
        for row in connection.conversationsStore.rows {
            guard row.run == .running || row.run == .streaming else { continue }
            switch row.kind {
            case let .buddy(buddyId, projectId, _):
                guard projectId == activeWorkspaceId, !seenBuddyIds.contains(buddyId) else { continue }
                seenBuddyIds.insert(buddyId)
                chips.append(
                    WorkingChip(
                        id: "conv:\(row.id)",
                        name: Self.conversationTitle(for: row, connection: connection),
                        subtitle: nil,
                        buddyId: buddyId,
                        conversationId: row.id
                    )
                )
            default:
                continue
            }
        }
        return chips
    }

    private var pinnedTaskIDs: [String] {
        guard let workspaceId = activeWorkspaceId else { return [] }
        return preferences.pinnedTaskIDs(in: workspaceId)
    }

    private var childrenByParentId: [String: [TaskSummary]] {
        var map: [String: [TaskSummary]] = [:]
        for task in workspaceTasks {
            guard let parentId = task.parentId else { continue }
            map[parentId, default: []].append(task)
        }
        return map
    }

    private var displayedTasks: [TaskSummary] {
        let topLevel = workspaceTasks.filter { $0.parentId == nil }
        let byId = Dictionary(topLevel.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let children = childrenByParentId
        let pinnedOrder = pinnedTaskIDs
        let pinnedSet = Set(pinnedOrder)

        func activityStamp(for task: TaskSummary) -> String {
            var newest = task.updatedAt
            for child in children[task.id] ?? [] where child.updatedAt > newest {
                newest = child.updatedAt
            }
            return newest
        }

        let words = taskQuery
            .lowercased()
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)

        if !words.isEmpty {
            let matches = topLevel.filter { task in
                let haystack = "\(task.title) \(task.nextAction ?? "") \(task.blockedReason ?? "")".lowercased()
                return words.allSatisfy { haystack.contains($0) }
            }
            let pinnedMatches = pinnedOrder.compactMap { id in
                matches.first(where: { $0.id == id })
            }
            let unpinnedMatches = matches
                .filter { !pinnedSet.contains($0.id) }
                .sorted { activityStamp(for: $0) > activityStamp(for: $1) }
            return pinnedMatches + unpinnedMatches
        }

        let pinnedTasks = pinnedOrder.compactMap { byId[$0] }
        let recentProjects = topLevel
            .filter { task in
                !pinnedSet.contains(task.id)
                    && !(children[task.id]?.isEmpty ?? true)
                    && task.status != .done
                    && task.status != .cancelled
            }
            .sorted { activityStamp(for: $0) > activityStamp(for: $1) }

        return pinnedTasks + Array(recentProjects.prefix(8))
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
                            if !pendingRequests.isEmpty {
                                waitingOnYouSection
                            }
                            tasksSection
                            threadsSection
                            buddiesCarouselSection
                            channelsSection
                        }
                    }
                    .frame(maxWidth: Self.contentMaxWidth, alignment: .leading)
                    .padding(.horizontal, horizontalPadding)
                    .padding(.top, isCompactLayout ? 18 : 32)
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
                WorkspaceSwitcherMenu(
                    connection: connection,
                    onSelect: { workspaceId in
                        selectedHeroChannelId = nil
                        connection.selectWorkspace(workspaceId)
                    },
                    onNewWorkspace: {
                        showNewWorkspaceSheet = true
                    }
                )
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
            taskQuery = ""
            showAllTasks = false
            showAllRequests = false
            await loadWorkspaceContent()
        }
        .buddyWebSheet(item: $activeWebSheet, connection: connection)
        .sheet(isPresented: $showNewWorkspaceSheet) {
            NewWorkspaceSheet(connection: connection) { created in
                selectedHeroChannelId = nil
                connection.selectWorkspace(created.id)
            }
        }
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
        let targetName = defaultPostChannelName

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
            .padding(.top, isCompactLayout ? 14 : 32)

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
                draftKey: defaultPostChannel.map { ComposerDraftStore.channelDraftId(channelId: $0.id) },
                targetChannels: publicChannels,
                selectedTargetChannelId: defaultPostChannel?.id,
                onSelectTargetChannel: { selectedHeroChannelId = $0 }
            )

            if activeBuddies.isEmpty {
                Text("Posting saves a thread\(targetName.isEmpty ? "" : " in #\(targetName)"). Add a Buddy to get replies.")
                    .font(.caption)
                    .foregroundStyle(theme.textMuted)
                    .multilineTextAlignment(.center)
            }

            if !workingNowChips.isEmpty {
                workingNowStrip
            }
        }
    }

    private var workingNowStrip: some View {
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

                ForEach(workingNowChips.prefix(6)) { chip in
                    Button {
                        Haptics.selection()
                        if let buddyId = chip.buddyId {
                            openDestination(.buddyWorkers(id: buddyId))
                        } else if let conversationId = chip.conversationId {
                            onOpenConversation(conversationId)
                        }
                    } label: {
                        HStack(spacing: 6) {
                            AvatarView(
                                id: chip.buddyId ?? chip.id,
                                name: chip.name,
                                size: 18
                            )
                            Text(chip.subtitle.map { "\(chip.name) · \($0)" } ?? chip.name)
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

    // MARK: - Waiting on you

    private var waitingOnYouSection: some View {
        let requests = pendingRequests
        let shown = showAllRequests ? requests : Array(requests.prefix(Self.defaultRequestsShown))
        let cardShape = RoundedRectangle(cornerRadius: BuddiesTheme.Radius.lg, style: .continuous)

        return VStack(alignment: .leading, spacing: 12) {
            landingSectionHeader(
                title: "Waiting on you",
                count: requests.count,
                trailingTitle: requests.count > Self.defaultRequestsShown
                    ? (showAllRequests ? "Show fewer" : "Show all (\(requests.count))")
                    : nil,
                trailingAction: requests.count > Self.defaultRequestsShown
                    ? { showAllRequests.toggle() }
                    : nil
            )

            VStack(spacing: 0) {
                ForEach(Array(shown.enumerated()), id: \.element.id) { index, post in
                    if index > 0 {
                        HairlineDivider(color: theme.landingLine, thickness: 1)
                    }
                    Button {
                        Haptics.selection()
                        openDestination(
                            .thread(
                                channelId: post.channelId,
                                rootId: post.rootId ?? post.id,
                                linkedPostId: post.id
                            )
                        )
                    } label: {
                        HStack(alignment: .top, spacing: 10) {
                            Circle()
                                .fill(theme.warning)
                                .frame(width: 7, height: 7)
                                .padding(.top, 6)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(authorDisplayName(for: post.author))
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(theme.textBright)
                                    .lineLimit(1)

                                Text(Self.excerpt(post.body, limit: 160))
                                    .font(.subheadline)
                                    .foregroundStyle(theme.textSecondary)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                            }

                            Spacer(minLength: 8)

                            Image(systemName: "chevron.right")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(theme.textMuted.opacity(0.5))
                                .padding(.top, 4)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(InteractiveRowButtonStyle(hoverColor: theme.landingCardHover, pressColor: theme.landingCardHover))
                }
            }
            .clipShape(cardShape)
            .buddiesGlassCard(cornerRadius: BuddiesTheme.Radius.lg)
        }
    }

    // MARK: - Tasks Section (Pinned + Recent Projects + Search)

    private var tasksSection: some View {
        let cards = displayedTasks
        let searching = !taskQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let shown = (!showAllTasks && !searching) ? Array(cards.prefix(Self.defaultTasksShown)) : cards
        let cardShape = RoundedRectangle(cornerRadius: BuddiesTheme.Radius.lg, style: .continuous)

        return VStack(alignment: .leading, spacing: 12) {
            landingSectionHeader(
                title: "Tasks",
                count: cards.isEmpty ? nil : cards.count,
                trailingTitle: (!searching && cards.count > Self.defaultTasksShown)
                    ? (showAllTasks ? "Show fewer" : "Show all (\(cards.count))")
                    : nil,
                trailingAction: (!searching && cards.count > Self.defaultTasksShown)
                    ? { showAllTasks.toggle() }
                    : nil
            )

            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(theme.textMuted)
                TextField("Search Tasks", text: $taskQuery)
                    .font(.subheadline)
                    .foregroundStyle(theme.textPrimary)
                    .textFieldStyle(.plain)
                if !taskQuery.isEmpty {
                    Button {
                        taskQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(theme.textMuted)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear task search")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(theme.landingCard, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(theme.landingLine, lineWidth: 1)
            }

            if isInitialLoading && workspaceTasks.isEmpty {
                SkeletonRowView(showsAvatar: false, lineCount: 2)
                    .padding(.horizontal, 16)
                    .buddiesGlassCard(cornerRadius: BuddiesTheme.Radius.lg)
            } else if shown.isEmpty {
                quietEmptyCard(
                    searching
                        ? "No Task matches your search."
                        : "Recent projects and pinned Tasks show here. Search above to pin any Task."
                )
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(shown.enumerated()), id: \.element.id) { index, task in
                        if index > 0 {
                            HairlineDivider(color: theme.landingLine, thickness: 1)
                        }
                        homeTaskRow(task)
                    }
                }
                .clipShape(cardShape)
                .buddiesGlassCard(cornerRadius: BuddiesTheme.Radius.lg)
            }
        }
    }

    private func homeTaskRow(_ task: TaskSummary) -> some View {
        let workspaceId = activeWorkspaceId ?? ""
        let pinned = pinnedTaskIDs
        let pinIndex = pinned.firstIndex(of: task.id)
        let isPinned = pinIndex != nil
        let progress = taskProgress(for: task.id)

        return HStack(spacing: 10) {
            Button {
                Haptics.selection()
                openDestination(.task(id: task.id))
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(task.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(theme.textBright)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)

                        if task.status == .blocked {
                            StatusPill(text: "Blocked", tint: theme.danger, background: theme.dangerSoft)
                        }
                    }

                    if progress.hasChildren {
                        if progress.total == 0 {
                            Text("No active todos")
                                .font(.caption)
                                .foregroundStyle(theme.textMuted)
                        } else {
                            Text("\(progress.done)/\(progress.total) done" + (progress.blocked > 0 ? " · \(progress.blocked) blocked" : ""))
                                .font(.caption)
                                .foregroundStyle(theme.textSecondary)
                                .monospacedDigit()
                        }
                    } else if let nextAction = task.nextAction, !nextAction.isEmpty {
                        Text(nextAction)
                            .font(.caption)
                            .foregroundStyle(theme.textSecondary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isPinned, let pinIndex {
                HStack(spacing: 2) {
                    Button {
                        Haptics.selection()
                        preferences.movePinnedTask(task.id, in: workspaceId, by: -1)
                    } label: {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(pinIndex > 0 ? theme.textSecondary : theme.textMuted.opacity(0.35))
                            .frame(width: 28, height: 28)
                    }
                    .buttonStyle(.plain)
                    .disabled(pinIndex == 0)
                    .accessibilityLabel("Move \(task.title) up")

                    Button {
                        Haptics.selection()
                        preferences.movePinnedTask(task.id, in: workspaceId, by: 1)
                    } label: {
                        Image(systemName: "arrow.down")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(pinIndex < pinned.count - 1 ? theme.textSecondary : theme.textMuted.opacity(0.35))
                            .frame(width: 28, height: 28)
                    }
                    .buttonStyle(.plain)
                    .disabled(pinIndex >= pinned.count - 1)
                    .accessibilityLabel("Move \(task.title) down")
                }
            }

            Button {
                Haptics.selection()
                if isPinned {
                    preferences.unpinTask(task.id, in: workspaceId)
                } else {
                    preferences.pinTask(task.id, in: workspaceId)
                }
            } label: {
                Image(systemName: isPinned ? "pin.fill" : "pin")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(isPinned ? theme.primary : theme.textMuted)
                    .frame(width: 30, height: 30)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isPinned ? "Unpin \(task.title)" : "Pin \(task.title)")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .contentShape(Rectangle())
        .contextMenu {
            Button {
                openDestination(.task(id: task.id))
            } label: {
                Label("Open Task", systemImage: "checklist")
            }
            Button {
                if isPinned {
                    preferences.unpinTask(task.id, in: workspaceId)
                } else {
                    preferences.pinTask(task.id, in: workspaceId)
                }
            } label: {
                Label(isPinned ? "Unpin" : "Pin to Home", systemImage: isPinned ? "pin.slash" : "pin")
            }
            if isPinned, let pinIndex {
                if pinIndex > 0 {
                    Button {
                        preferences.movePinnedTask(task.id, in: workspaceId, by: -1)
                    } label: {
                        Label("Move up", systemImage: "arrow.up")
                    }
                }
                if pinIndex < pinned.count - 1 {
                    Button {
                        preferences.movePinnedTask(task.id, in: workspaceId, by: 1)
                    } label: {
                        Label("Move down", systemImage: "arrow.down")
                    }
                }
            }
        }
    }

    private func taskProgress(for taskId: String) -> TaskProgressSummary {
        let own = childrenByParentId[taskId] ?? []
        guard !own.isEmpty else {
            return TaskProgressSummary(done: 0, total: 0, blocked: 0, hasChildren: false)
        }
        let active = own.filter { $0.status != .cancelled }
        let done = active.count(where: { $0.status == .done })
        let blocked = active.count(where: { $0.status == .blocked })
        return TaskProgressSummary(done: done, total: active.count, blocked: blocked, hasChildren: true)
    }

    // MARK: - Threads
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

    // MARK: - Buddies Team Cards (Tap opens Profile, explicit DM button & context menu)

    private var buddiesCarouselSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            landingSectionHeader(
                title: "Team",
                count: activeBuddies.isEmpty ? nil : activeBuddies.count,
                trailingTitle: "Directory",
                trailingAction: { openDestination(.buddyDirectory) }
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
        let isStarred = preferences.isBuddyStarred(buddy.id)
        let sigilGlow = AvatarView.color(for: buddy.name)

        return VStack(alignment: .leading, spacing: 10) {
            Button {
                Haptics.selection()
                openDestination(.buddy(id: buddy.id))
            } label: {
                VStack(alignment: .leading, spacing: 10) {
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

                        Spacer(minLength: 6)

                        if isStarred {
                            Image(systemName: "star.fill")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(theme.warning)
                                .padding(.top, 2)
                        }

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

                    VStack(alignment: .leading, spacing: 2) {
                        Text(buddy.name)
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(theme.textBright)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        Text(buddy.role.isEmpty ? buddy.slug : buddy.role)
                            .font(.system(size: 12))
                            .foregroundStyle(theme.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .multilineTextAlignment(.leading)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Spacer(minLength: 0)

            HStack(spacing: 6) {
                Button {
                    openBuddyDirect(buddy)
                } label: {
                    Label("DM", systemImage: "bubble.left")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(theme.textPrimary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(theme.rawTextBright.withAlpha(0.08).color, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isOpening)
                .accessibilityLabel("Message \(buddy.name)")

                Spacer(minLength: 0)

                Button {
                    Haptics.selection()
                    openDestination(.buddy(id: buddy.id))
                } label: {
                    Text("Profile")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(theme.textMuted)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(14)
        .frame(width: isCompactLayout ? 196 : 216, height: 136, alignment: .leading)
        .background(theme.landingCard, in: RoundedRectangle(cornerRadius: BuddiesTheme.Radius.lg, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: BuddiesTheme.Radius.lg, style: .continuous)
                .strokeBorder(theme.landingLine, lineWidth: 1)
                .allowsHitTesting(false)
        }
        .contextMenu {
            Button {
                openDestination(.buddy(id: buddy.id))
            } label: {
                Label("Profile", systemImage: "person.crop.circle")
            }
            Button {
                openBuddyDirect(buddy)
            } label: {
                Label("DM", systemImage: "bubble.left")
            }
            Button {
                openDestination(.buddyWorkers(id: buddy.id))
            } label: {
                Label("Workers", systemImage: "cpu")
            }
            Button {
                preferences.toggleStarredBuddy(buddy.id)
            } label: {
                Label(isStarred ? "Unstar" : "Star", systemImage: isStarred ? "star.slash" : "star")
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
        let isStarred = preferences.isChannelStarred(channel.id)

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
                    HStack(spacing: 5) {
                        Text(info.name)
                            .font(.system(size: 14.5, weight: hasUnread ? .bold : .medium))
                            .foregroundStyle(hasUnread ? theme.textBright : theme.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        if isStarred {
                            Image(systemName: "star.fill")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(theme.warning)
                        }
                    }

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
                : "Pull to refresh, check your server connection, or create a workspace.",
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
        let draftKey = ComposerDraftStore.channelDraftId(channelId: targetChannel.id)

        isSendingHero = true
        actionError = nil
        Haptics.impact(.light)

        Task {
            defer { isSendingHero = false }
            do {
                let created = try await connection.channelsStore.sendPost(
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
                ComposerDraftStore.shared.clear(for: draftKey)
                Haptics.notification(.success)

                let marked = await connection.channelsStore.markChannelRead(channelId: targetChannel.id, postId: created.id)
                if marked {
                    await connection.refreshUnread()
                }

                // Mentioning a Buddy auto-opens the thread where its reply lands.
                if !MentionParser.mentionedIds(in: created.body).isEmpty {
                    openDestination(.thread(channelId: created.channelId, rootId: created.id, linkedPostId: nil))
                } else {
                    onOpenChannel(targetChannel)
                }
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
        async let wave2: Void = loadWave2Data(workspaceId: workspaceId)
        _ = await (channels, threads, wave2)
    }

    private func loadWave2Data(workspaceId: String) async {
        guard let client = connection.httpClient else { return }
        async let tasksResult: [TaskSummary]? = try? WorkspaceWave2API.fetchTasks(client: client, workspaceId: workspaceId)
        async let inboxResult: Inbox? = try? WorkspaceWave2API.fetchInbox(client: client, workspaceId: workspaceId)
        async let runsResult: [Run]? = try? WorkspaceWave2API.fetchLiveRuns(client: client, workspaceId: workspaceId)
        let (fetchedTasks, fetchedInbox, fetchedRuns) = await (tasksResult, inboxResult, runsResult)
        guard activeWorkspaceId == workspaceId else { return }
        if let fetchedTasks { workspaceTasks = fetchedTasks }
        if let fetchedInbox { workspaceInbox = fetchedInbox }
        if let fetchedRuns { liveRuns = fetchedRuns }
    }

    private func refreshAll() async {
        async let overview: Void = connection.refreshOverview()
        async let unread: Void = connection.refreshUnread()
        async let themeSync: Void = connection.refreshThemeSettings()
        _ = await (overview, unread, themeSync)
        if let workspaceId = activeWorkspaceId {
            async let channels: Void = connection.channelsStore.loadChannels(workspaceId: workspaceId)
            async let threads: Void = connection.channelsStore.loadFollowedThreads(.project(workspaceId))
            async let wave2: Void = loadWave2Data(workspaceId: workspaceId)
            _ = await (channels, threads, wave2)
        }
    }

    // MARK: - Formatting Helpers

    private func authorDisplayName(for author: Actor) -> String {
        ChannelFeedHelpers.authorName(for: author, connection: connection)
    }

    private static func excerpt(_ text: String, limit: Int) -> String {
        let collapsed = text
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard collapsed.count > limit else { return collapsed }
        return String(collapsed.prefix(limit)).trimmingCharacters(in: .whitespaces) + "…"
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
