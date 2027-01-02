import BuddiesCore
import BuddiesVoice
import BuddiesWire
import SwiftUI

/// The tab starts across projects. Channels and Home start inside their own project.
public struct ThreadsInboxView: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var typeSize

    private let connection: AppConnectionStore
    private let injectedVoice: VoiceCoordinator?
    @State private var ownedVoice: VoiceCoordinator?

    @State private var scope: ThreadScope
    @State private var unreadOnly = false
    @State private var isLoading = false
    @State private var showHidden = false
    @State private var undoHiddenThreadId: String?
    @State private var undoDismissTask: Task<Void, Never>?
    @State private var snapshotOrder = ThreadsSnapshotOrder()
    @State private var cards: [ThreadCardSnapshot] = []
    @State private var expandedReplyRoots: Set<String> = []
    @State private var replyingToRootId: String?

    public init(
        connection: AppConnectionStore,
        workspaceId: String? = nil,
        voice: VoiceCoordinator? = nil
    ) {
        self.connection = connection
        self.injectedVoice = voice
        self._ownedVoice = State(initialValue: voice == nil ? VoiceCoordinator() : nil)
        _scope = State(initialValue: workspaceId.map(ThreadScope.project) ?? .all)
    }

    private var resolvedVoice: VoiceCoordinator {
        injectedVoice ?? ownedVoice ?? VoiceCoordinator()
    }

    private var store: ChannelsStore { connection.channelsStore }

    private var scopes: [ThreadScope] {
        if scope == .all && store.needsProjectFanout {
            return connection.workspaces.map { .project($0.id) }
        }
        return [scope]
    }

    private var allBuddyNames: [String: String] {
        var names: [String: String] = [:]
        for workspace in connection.workspaces {
            for buddy in workspace.buddies {
                names[buddy.id] = buddy.name
            }
        }
        return names
    }

    private func name(_ value: ThreadScope) -> String {
        switch value {
        case .all: "All projects"
        case .project(let id): connection.workspace(for: id)?.name ?? "Unavailable project"
        }
    }

    public var body: some View {
        let ids = scopes
        let latestThreads = store.followedThreads(in: ids)
        let displayedCards = cards.filter { !unreadOnly || $0.isStickyUnread || $0.thread.isUnread }
        let hiddenRows = store.hiddenFollowedThreads(in: ids)
        let failures = ids.filter { store.followedErrors[$0] != nil }
        let truncated = ids.filter { id in
            guard let page = store.followedPages[id], page.more else { return false }
            return !unreadOnly || page.threads.allSatisfy(\.isUnread)
        }
        let expandable = truncated.filter { (store.followedPages[$0]?.threads.count ?? 0) < 200 }
        let buddyNames = allBuddyNames

        VStack(spacing: 0) {
            filters
            HairlineDivider()
            ZStack(alignment: .top) {
                List {
                    if snapshotOrder.pendingUpdateCount > 0 {
                        Color.clear
                            .frame(height: 44)
                            .plainThreadListRow()
                    }

                    if !failures.isEmpty {
                        Button {
                            Task { await load(failures) }
                        } label: {
                            let names = failures.map { name($0) }
                            Text("Couldn’t refresh \(names.joined(separator: ", ")). Retry")
                                .font(.subheadline)
                                .foregroundStyle(theme.warning)
                                .padding(12)
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                .background(
                                    theme.warning.opacity(theme.isLight ? 0.08 : 0.12),
                                    in: RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous)
                                )
                        }
                        .buttonStyle(.plain)
                        .padding(.horizontal, 12)
                        .padding(.top, 8)
                        .plainThreadListRow()
                    }

                    if displayedCards.isEmpty && (isLoading || connection.isConnecting) {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                            .padding()
                            .plainThreadListRow()
                    } else if displayedCards.isEmpty && failures.isEmpty {
                        EmptyStateView(
                            icon: "bubble.left.and.bubble.right",
                            title: unreadOnly
                                ? "You’re caught up"
                                : (hiddenRows.isEmpty ? "No followed threads" : "All threads hidden"),
                            message: unreadOnly
                                ? "No unread threads here."
                                : (hiddenRows.isEmpty
                                    ? "Threads you start or reply to will appear here."
                                    : "Expand Hidden below to restore any thread.")
                        )
                        .padding(.vertical, 32)
                        .frame(maxWidth: .infinity)
                        .plainThreadListRow()
                    }

                    ForEach(displayedCards) { card in
                        FollowedThreadCard(
                            card: card,
                            connection: connection,
                            voice: resolvedVoice,
                            buddyNames: buddyNames,
                            projectName: scope == .all ? connection.workspace(for: card.thread.channel.workspaceId)?.name : nil,
                            isExpandedReplies: expandedReplyRoots.contains(card.id),
                            isComposingReply: replyingToRootId == card.id,
                            onToggleExpandReplies: {
                                toggleExpandReplies(for: card.id)
                            },
                            onToggleComposer: {
                                if resolvedVoice.dictationState != .idle {
                                    Task { await resolvedVoice.cancelDictation() }
                                }
                                withAnimation(.easeInOut(duration: 0.18)) {
                                    if replyingToRootId == card.id {
                                        replyingToRootId = nil
                                    } else {
                                        replyingToRootId = card.id
                                    }
                                }
                            },
                            onReplySent: { post in
                                snapshotOrder.recordLocalOwnerReply(post, rootId: card.id)
                                cards = snapshotOrder.update(with: store.followedThreads(in: scopes))
                                replyingToRootId = nil
                                Task {
                                    async let badges: Void = connection.refreshUnread()
                                    async let responding: Void = store.loadResponding(channelId: card.thread.channel.id)
                                    _ = await (badges, responding)
                                }
                            }
                        )
                        #if os(iOS)
                        .navigationLinkIndicatorVisibility(.hidden)
                        #endif
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .plainThreadListRow()
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button {
                                hideThread(card.thread)
                            } label: {
                                Label("Hide", systemImage: "eye.slash")
                            }
                            .tint(theme.textMuted)
                        }
                        .contextMenu {
                            Button {
                                hideThread(card.thread)
                            } label: {
                                Label("Hide thread", systemImage: "eye.slash")
                            }
                        }
                    }

                    if !expandable.isEmpty {
                        Button("Show older threads") {
                            Task { await load(expandable, loadMore: true) }
                        }
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(theme.primaryBright)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .disabled(isLoading)
                        .plainThreadListRow()
                    } else if !truncated.isEmpty {
                        Text("Showing the first 200 threads. Narrow the list by project or search for a post.")
                            .font(.footnote)
                            .foregroundStyle(theme.textSecondary)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            .plainThreadListRow()
                    }

                    if !hiddenRows.isEmpty {
                        hiddenSectionHeader(hiddenRows: hiddenRows)
                            .plainThreadListRow()
                        if showHidden {
                            ForEach(hiddenRows, id: \.root.id) { thread in
                                threadListRow(thread)
                                    .opacity(0.75)
                                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                        Button {
                                            unhideThread(thread)
                                        } label: {
                                            Label("Unhide", systemImage: "eye")
                                        }
                                        .tint(theme.primary)
                                    }
                                    .contextMenu {
                                        Button {
                                            unhideThread(thread)
                                        } label: {
                                            Label("Unhide thread", systemImage: "eye")
                                        }
                                    }
                            }
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .environment(\.defaultMinListRowHeight, 0)
                .refreshable {
                    await connection.refreshOverview()
                    await load(scopes, resort: true)
                }

                if snapshotOrder.pendingUpdateCount > 0 {
                    updatedThreadsPill(count: snapshotOrder.pendingUpdateCount)
                        .padding(.top, 8)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.2), value: snapshotOrder.pendingUpdateCount)
        }
        .overlay(alignment: .bottom) {
            if undoHiddenThreadId != nil {
                undoBanner
                    .padding(.horizontal, 12)
                    .padding(.bottom, 12)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .frame(maxWidth: 760)
        .frame(maxWidth: .infinity)
        .buddiesPane(.center)
        .modifier(OptionalDestinationPresenter(connection: connection, voice: injectedVoice))
        .navigationTitle("Threads")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .onAppear {
            if !snapshotOrder.hasInitialSnapshot && !latestThreads.isEmpty {
                cards = snapshotOrder.update(with: latestThreads)
            }
        }
        .task(id: ids) {
            await load(ids)
        }
        .onChange(of: scope) { _, _ in
            snapshotOrder.reset()
            expandedReplyRoots.removeAll()
            replyingToRootId = nil
            cards = snapshotOrder.update(with: store.followedThreads(in: scopes))
        }
        .onChange(of: latestThreads) { _, updated in
            cards = snapshotOrder.update(with: updated)
        }
        .onChange(of: connection.workspaces.map(\.id)) { _, roster in
            if case .project(let id) = scope, !roster.contains(id) { scope = .all }
        }
        .onChange(of: connection.connectionState) { _, state in
            if state == .connected && scenePhase == .active { Task { await load(scopes) } }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await load(scopes) } }
        }
        .onChange(of: hiddenRows.isEmpty) { _, isEmpty in
            if isEmpty { showHidden = false }
        }
        .onDisappear {
            undoDismissTask?.cancel()
            undoDismissTask = nil
        }
    }

    private func threadListRow(_ thread: FollowedThread) -> some View {
        let projectName = scope == .all ? connection.workspace(for: thread.channel.workspaceId)?.name : nil
        let route = AppRoute.thread(
            channelId: thread.channel.id,
            rootPostId: thread.root.id,
            workspaceId: thread.channel.workspaceId
        )
        return Group {
            #if os(iOS)
            FollowedThreadRowContent(
                thread: thread,
                connection: connection,
                projectName: projectName
            )
            .background {
                // Keep full-row tap navigation without List's default trailing disclosure chevron.
                NavigationLink(value: route) { EmptyView() }
                    .opacity(0)
            }
            .accessibilityElement(children: .combine)
            .accessibilityHint("Opens thread")
            #else
            NavigationLink(value: route) {
                FollowedThreadRowContent(
                    thread: thread,
                    connection: connection,
                    projectName: projectName
                )
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityHint("Opens thread")
            #endif
        }
        .plainThreadListRow()
    }

    private func hiddenSectionHeader(hiddenRows: [FollowedThread]) -> some View {
        HStack(spacing: 8) {
            Button {
                Haptics.selection()
                withAnimation(.snappy(duration: 0.25)) {
                    showHidden.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "eye.slash")
                        .font(.footnote)
                    Text("Hidden (\(hiddenRows.count))")
                        .font(.subheadline.weight(.medium))
                    Image(systemName: showHidden ? "chevron.up" : "chevron.down")
                        .font(.caption.bold())
                }
                .foregroundStyle(theme.textSecondary)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(showHidden ? "Collapses hidden threads" : "Shows hidden threads")

            Spacer(minLength: 0)

            if showHidden && hiddenRows.count > 1 {
                Button("Unhide all") {
                    Haptics.selection()
                    withAnimation(.snappy(duration: 0.25)) {
                        store.unhideThreads(rootIds: hiddenRows.map(\.root.id))
                        cards = snapshotOrder.applyRefresh(with: store.followedThreads(in: scopes))
                        showHidden = false
                        if let undoId = undoHiddenThreadId,
                           hiddenRows.contains(where: { $0.root.id == undoId }) {
                            dismissUndo()
                        }
                    }
                }
                .font(.footnote.weight(.medium))
                .foregroundStyle(theme.primaryBright)
                .buttonStyle(.plain)
                .frame(minHeight: 44)
            }
        }
        .padding(.horizontal, 12)
        .overlay(alignment: .bottom) {
            HairlineDivider()
        }
    }

    private var undoBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "eye.slash")
                .font(.subheadline)
                .foregroundStyle(theme.textSecondary)
            Text("Thread hidden")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(theme.textBright)
            Spacer(minLength: 0)
            Button("Undo") {
                undoHide()
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(theme.primaryBright)
            .buttonStyle(.plain)
            .frame(minHeight: 36)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(theme.elevSurface3, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(theme.borderDefault, lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(theme.ambientShadowOpacity), radius: 8, y: 3)
    }

    private func hideThread(_ thread: FollowedThread) {
        Haptics.impact(.light)
        withAnimation(.snappy(duration: 0.25)) {
            store.hideThread(thread)
            cards = snapshotOrder.update(with: store.followedThreads(in: scopes))
            undoHiddenThreadId = thread.root.id
        }
        scheduleUndoDismiss()
    }

    private func unhideThread(_ thread: FollowedThread) {
        Haptics.selection()
        withAnimation(.snappy(duration: 0.25)) {
            store.unhideThread(rootId: thread.root.id)
            cards = snapshotOrder.applyRefresh(with: store.followedThreads(in: scopes))
            if undoHiddenThreadId == thread.root.id {
                dismissUndo()
            }
        }
    }

    private func undoHide() {
        guard let rootId = undoHiddenThreadId else { return }
        Haptics.selection()
        dismissUndo()
        withAnimation(.snappy(duration: 0.25)) {
            store.unhideThread(rootId: rootId)
            cards = snapshotOrder.applyRefresh(with: store.followedThreads(in: scopes))
        }
    }

    private func scheduleUndoDismiss() {
        undoDismissTask?.cancel()
        undoDismissTask = Task {
            do {
                try await Task.sleep(for: .seconds(4))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            withAnimation(.snappy(duration: 0.2)) {
                undoHiddenThreadId = nil
            }
            undoDismissTask = nil
        }
    }

    private func dismissUndo() {
        undoDismissTask?.cancel()
        undoDismissTask = nil
        undoHiddenThreadId = nil
    }

    private func updatedThreadsPill(count: Int) -> some View {
        let label = "\(count) \(count == 1 ? "thread" : "threads") updated · Show"
        return Button {
            Haptics.selection()
            withAnimation(.easeInOut(duration: 0.22)) {
                cards = snapshotOrder.applyRefresh(with: store.followedThreads(in: scopes))
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.caption.weight(.semibold))
                Text(label)
                    .font(.caption.weight(.semibold))
            }
            .foregroundStyle(theme.textOnAccent)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(theme.primary, in: Capsule())
            .shadow(color: Color.black.opacity(theme.isLight ? 0.14 : 0.35), radius: 8, x: 0, y: 3)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityHint("Re-sorts threads to show the latest updates")
    }

    private var filters: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
            : AnyLayout(HStackLayout(spacing: 8))
        let newReplies = snapshotOrder.newRepliesCount
        return layout {
            HStack(spacing: 8) {
                Menu {
                    Picker("Project", selection: $scope) {
                        Text("All projects").tag(ThreadScope.all)
                        ForEach(connection.workspacesByRecency) { project in
                            Text(project.name).tag(ThreadScope.project(project.id))
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text(name(scope))
                            .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                        Image(systemName: "chevron.down").font(.caption.bold())
                    }
                    .foregroundStyle(theme.textBright)
                    .frame(minHeight: 44)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)

                if newReplies > 0 {
                    Text("\(newReplies) new \(newReplies == 1 ? "reply" : "replies")")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(theme.userBright)
                        .monospacedDigit()
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(theme.user.opacity(theme.isLight ? 0.12 : 0.18), in: Capsule())
                }
            }

            if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
            Button {
                unreadOnly.toggle()
            } label: {
                Label("Unread only", systemImage: unreadOnly ? "checkmark.square.fill" : "square")
                    .foregroundStyle(unreadOnly ? theme.userBright : theme.textSecondary)
                    .frame(minHeight: 44)
            }
            .buttonStyle(.plain)
            .layoutPriority(1)
            .accessibilityAddTraits(unreadOnly ? .isSelected : [])
        }
        .font(.subheadline.weight(.medium))
        .padding(.horizontal, 12)
    }

    private func toggleExpandReplies(for rootId: String) {
        if expandedReplyRoots.contains(rootId) {
            withAnimation(.easeInOut(duration: 0.18)) {
                _ = expandedReplyRoots.remove(rootId)
            }
        } else {
            withAnimation(.easeInOut(duration: 0.18)) {
                _ = expandedReplyRoots.insert(rootId)
            }
            Task {
                await store.loadThread(rootPostId: rootId, refresh: false)
            }
        }
    }

    private func load(_ ids: [ThreadScope], loadMore: Bool = false, resort: Bool = false) async {
        isLoading = true
        defer { if !Task.isCancelled { isLoading = false } }
        async let badges: Void = connection.refreshUnread()
        async let responding: Void = store.loadReplyingRoots()
        await store.loadFollowedThreads(scopes: ids, loadMore: loadMore)
        _ = await (badges, responding)
        guard !Task.isCancelled else { return }

        let latest = store.followedThreads(in: ids)
        if resort {
            cards = snapshotOrder.applyRefresh(with: latest)
        } else {
            cards = snapshotOrder.update(with: latest)
        }
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--debug-open-reply"),
           replyingToRootId == nil,
           let firstOpen = cards.first(where: { $0.thread.channel.archivedAt == nil })
        {
            replyingToRootId = firstOpen.id
        }
        #endif

        // Load full per-channel responding state so cards show exact waiting/reach verbs
        // and clickable silence notices (`no output for Nm — waiting on <cmd>`).
        var seenChannelIDs = Set<String>()
        var channelIDs: [String] = []
        for thread in latest where seenChannelIDs.insert(thread.channel.id).inserted {
            channelIDs.append(thread.channel.id)
        }
        await withTaskGroup(of: Void.self) { group in
            for (index, channelId) in channelIDs.enumerated() {
                if index >= 4 { await group.next() }
                guard !Task.isCancelled else { break }
                group.addTask { await self.store.loadResponding(channelId: channelId) }
            }
        }
    }
}

private struct OptionalDestinationPresenter: ViewModifier {
    let connection: AppConnectionStore
    let voice: VoiceCoordinator?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let voice {
            content.presentsBuddiesDestinations(connection: connection, voice: voice)
        } else {
            content
        }
    }
}

private extension View {
    func plainThreadListRow() -> some View {
        self
            .listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)
            .listSectionSeparator(.hidden)
            .listRowBackground(Color.clear)
    }
}

// MARK: - Wave-2 Thread Card

private struct FollowedThreadCard: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.openDestination) private var openDestination

    let card: ThreadCardSnapshot
    let connection: AppConnectionStore
    let voice: VoiceCoordinator
    let buddyNames: [String: String]
    let projectName: String?
    let isExpandedReplies: Bool
    let isComposingReply: Bool
    let onToggleExpandReplies: () -> Void
    let onToggleComposer: () -> Void
    let onReplySent: (Post) -> Void

    @State private var draft = PostSubmission()
    @State private var composerError: String?

    private var store: ChannelsStore { connection.channelsStore }
    private var thread: FollowedThread { card.thread }
    private var largeText: Bool { typeSize.isAccessibilitySize }

    private var participantsLine: String {
        formatParticipantsList(participants: thread.participants, buddyNames: buddyNames)
    }

    private var threadResponses: [ChannelResponse] {
        store.channelResponses(for: thread.channel.id).filter { $0.threadRootId == thread.root.id }
    }

    private var liveStatus: ThreadLiveStatusPresentation? {
        formatThreadLiveStatus(responses: threadResponses, buddyNames: buddyNames)
    }

    private var fallbackSilenceMinutes: Int? {
        guard liveStatus == nil else { return nil }
        return store.silentMinutes[thread.root.id]
    }

    private var fallbackIsReplying: Bool {
        guard liveStatus == nil, fallbackSilenceMinutes == nil else { return false }
        return store.replyingRoots.contains(thread.root.id)
    }

    private var expandedReplies: [Post] {
        let loaded = store.threadReplies(for: thread.root.id)
        return loaded.isEmpty ? card.posts : loaded
    }

    private var isLoadingExpandedReplies: Bool {
        store.isLoadingThread(thread.root.id) && store.threadReplies(for: thread.root.id).isEmpty
    }

    private var workspaceBuddies: [Buddy] {
        ChannelFeedHelpers.activeBuddies(in: thread.channel.workspaceId, connection: connection)
    }

    var body: some View {
        let channelLabel = ChannelFeedHelpers.channelBadgeLabel(for: thread.channel, connection: connection)
        let statusLabel = FollowedThreadRow.status(thread)
        let needsReply = thread.needsOwnerReply
        let stickyUnread = card.isStickyUnread
        let emphasized = stickyUnread || needsReply
        let activity = thread.latestReply?.createdDate ?? thread.root.createdDate
        let isArchived = thread.channel.archivedAt != nil
        let threadRoute = AppRoute.thread(
            channelId: thread.channel.id,
            rootPostId: thread.root.id,
            workspaceId: thread.channel.workspaceId
        )
        let shape = RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous)

        VStack(alignment: .leading, spacing: 0) {
            // Card header — tapping opens full ThreadView.
            NavigationLink(value: threadRoute) {
                VStack(alignment: .leading, spacing: 3) {
                    let headerLayout = largeText
                        ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
                        : AnyLayout(HStackLayout(spacing: 6))
                    headerLayout {
                        HStack(spacing: 5) {
                            if let projectName {
                                Text(projectName)
                                    .foregroundStyle(theme.textSecondary)
                                Text("·")
                                    .foregroundStyle(theme.textMuted)
                            }
                            Text(channelLabel)
                                .fontWeight(.semibold)
                                .foregroundStyle(theme.primaryBright)
                            if isArchived {
                                Text("Archived")
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(theme.textMuted)
                            }
                        }
                        .lineLimit(largeText ? nil : 1)

                        if !largeText { Spacer(minLength: 4) }

                        HStack(spacing: 8) {
                            if needsReply {
                                Text("Needs reply")
                                    .fontWeight(.bold)
                                    .foregroundStyle(theme.queueBright)
                            } else if stickyUnread {
                                Text(statusLabel)
                                    .fontWeight(.bold)
                                    .foregroundStyle(theme.userBright)
                            } else {
                                Text(statusLabel)
                                    .foregroundStyle(theme.textSecondary)
                            }

                            if let activity {
                                TimelineView(.periodic(from: .now, by: 60)) { context in
                                    Text(RelativeTimestampText.formatted(activity, relativeTo: context.date))
                                        .foregroundStyle(theme.textMuted)
                                        .accessibilityLabel(Text(activity.formatted(.relative(presentation: .numeric))))
                                }
                            }

                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(theme.textMuted)
                        }
                        .monospacedDigit()
                        .layoutPriority(1)
                    }
                    .font(.footnote)

                    if !participantsLine.isEmpty {
                        Text(participantsLine)
                            .font(.caption)
                            .foregroundStyle(theme.textSecondary)
                            .lineLimit(largeText ? nil : 1)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            #if os(iOS)
            .navigationLinkIndicatorVisibility(.hidden)
            #endif
            .accessibilityHint("Opens full thread")

            Rectangle().fill(theme.borderSubtle).frame(height: 0.5)

            // Root post
            ThreadCardPostRow(
                post: thread.root,
                rootId: thread.root.id,
                connection: connection,
                buddyNames: buddyNames,
                isStickyUnreadReply: false
            )

            // Replies section: folded tail or inline expanded replies
            if isExpandedReplies {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 8) {
                        if store.hasMoreThreadReplies(for: thread.root.id) {
                            NavigationLink(value: threadRoute) {
                                Text("Earlier replies are in the thread ›")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(theme.primaryBright)
                            }
                            .buttonStyle(.plain)
                        }
                        Spacer(minLength: 0)
                        Button("Collapse replies") {
                            onToggleExpandReplies()
                        }
                        .font(.caption.weight(.medium))
                        .foregroundStyle(theme.textSecondary)
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(theme.elevSurface2.opacity(theme.isLight ? 0.45 : 0.35))

                    if isLoadingExpandedReplies {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Loading replies…")
                                .font(.caption)
                                .foregroundStyle(theme.textSecondary)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                    }

                    ForEach(expandedReplies, id: \.id) { reply in
                        Rectangle().fill(theme.borderSubtle.opacity(0.6)).frame(height: 0.5)
                        ThreadCardPostRow(
                            post: reply,
                            rootId: thread.root.id,
                            connection: connection,
                            buddyNames: buddyNames,
                            isStickyUnreadReply: card.stickyUnreadReplyIDs.contains(reply.id)
                        )
                    }
                }
            } else {
                if card.hiddenCount > 0 {
                    Button {
                        onToggleExpandReplies()
                    } label: {
                        let foldLabel = "View \(card.hiddenCount) previous \(card.hiddenCount == 1 ? "reply" : "replies")"
                        HStack(spacing: 6) {
                            Image(systemName: "bubble.left.and.bubble.right")
                                .font(.caption2)
                            Text(foldLabel)
                                .font(.caption.weight(.semibold))
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.down")
                                .font(.caption2)
                        }
                        .foregroundStyle(theme.primaryBright)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                        .background(theme.elevSurface2.opacity(theme.isLight ? 0.45 : 0.35))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }

                ForEach(card.posts, id: \.id) { reply in
                    Rectangle().fill(theme.borderSubtle.opacity(0.6)).frame(height: 0.5)
                    ThreadCardPostRow(
                        post: reply,
                        rootId: thread.root.id,
                        connection: connection,
                        buddyNames: buddyNames,
                        isStickyUnreadReply: card.stickyUnreadReplyIDs.contains(reply.id)
                    )
                }
            }

            // Live status: rich waiting/reach verbs + clickable silence notice
            if let liveStatus {
                liveStatusRow(liveStatus)
            } else if let fallbackSilenceMinutes {
                HStack(spacing: 6) {
                    Circle().fill(theme.warning).frame(width: 6, height: 6)
                    Text("no output for \(fallbackSilenceMinutes) min")
                        .font(BuddiesTheme.captionFont.italic())
                        .foregroundStyle(theme.warningBright)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(theme.warning.opacity(theme.isLight ? 0.08 : 0.1))
            } else if fallbackIsReplying {
                HStack(spacing: 6) {
                    Circle().fill(theme.success).frame(width: 6, height: 6)
                    Text("Replying…")
                        .font(BuddiesTheme.captionFont)
                        .foregroundStyle(theme.success)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
            }

            // Inline quick-reply composer footer
            if !isArchived {
                Rectangle().fill(theme.borderSubtle.opacity(0.7)).frame(height: 0.5)
                if isComposingReply {
                    inlineComposer
                } else {
                    HStack(spacing: 12) {
                        Button {
                            onToggleComposer()
                        } label: {
                            Label("Reply", systemImage: "arrowshape.turn.up.left")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(theme.textSecondary)
                                .frame(minHeight: 36)
                        }
                        .buttonStyle(.plain)

                        Spacer(minLength: 0)

                        NavigationLink(value: threadRoute) {
                            Text("Open thread")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(theme.primaryBright)
                                .frame(minHeight: 36)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 2)
                }
            }
        }
        .background {
            ZStack {
                shape.fill(theme.bgCard)
                if emphasized {
                    shape.fill(
                        (needsReply ? theme.queue : theme.user)
                            .opacity(theme.isLight ? 0.045 : 0.06)
                    )
                }
            }
        }
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(
                emphasized
                    ? (needsReply ? theme.queue : theme.user).opacity(theme.isLight ? 0.35 : 0.4)
                    : theme.borderSubtle,
                lineWidth: emphasized ? 1 : 0.75
            )
            .allowsHitTesting(false)
        }
        .overlay(alignment: .leading) {
            if emphasized {
                Rectangle()
                    .fill(needsReply ? theme.queue : theme.user)
                    .frame(width: 3)
            }
        }
        .clipShape(shape)
        .onChange(of: isComposingReply) { _, composing in
            if !composing {
                composerError = nil
            }
            #if DEBUG
            if composing,
               ProcessInfo.processInfo.arguments.contains("--debug-attach"),
               draft.attachments.isEmpty
            {
                draft.attachments = Self.debugPreviewAttachments()
            }
            #endif
        }
    }

    @ViewBuilder
    private func liveStatusRow(_ status: ThreadLiveStatusPresentation) -> some View {
        Rectangle().fill(theme.borderSubtle.opacity(0.6)).frame(height: 0.5)
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Circle()
                    .fill(status.silence != nil ? theme.warning : (status.hasRunning ? theme.success : theme.queue))
                    .frame(width: 6, height: 6)
                Text(status.text)
                    .font(BuddiesTheme.captionFont)
                    .foregroundStyle(status.hasRunning ? theme.textSecondary : theme.queueBright)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let silence = status.silence {
                if let conversationId = silence.conversationId {
                    Button {
                        Haptics.selection()
                        openDestination(.conversation(id: conversationId))
                    } label: {
                        Text(silence.text)
                            .font(BuddiesTheme.captionFont.italic())
                            .foregroundStyle(theme.warningBright)
                            .underline()
                            .fixedSize(horizontal: false, vertical: true)
                            .multilineTextAlignment(.leading)
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Opens the stalled conversation")
                } else {
                    Text(silence.text)
                        .font(BuddiesTheme.captionFont.italic())
                        .foregroundStyle(theme.warningBright)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            status.silence != nil
                ? theme.warning.opacity(theme.isLight ? 0.08 : 0.1)
                : theme.elevSurface2.opacity(theme.isLight ? 0.35 : 0.25)
        )
    }

    private var inlineComposer: some View {
        let draftKey = ComposerDraftStore.channelDraftId(
            channelId: thread.channel.id,
            rootId: thread.root.id
        )
        return VStack(alignment: .leading, spacing: 0) {
            if let composerError {
                Text(composerError)
                    .font(.caption)
                    .foregroundStyle(theme.dangerBright)
                    .padding(.horizontal, 14)
                    .padding(.top, 8)
            }

            // Flush edge-to-edge lower half of the thread card (zero double-nested box or
            // trailing Close-reply gutter), sharing voice-to-text, Liquid Glass Oceanic Caustics,
            // attachments, @mention autocomplete, reply-model chips, and drafts with ThreadView.
            NativeComposerBar(
                text: $draft.text,
                mode: .thread,
                buddies: workspaceBuddies,
                voice: voice,
                attachments: $draft.attachments,
                isSending: draft.isSending,
                onSend: sendQuickReply,
                onAttachmentError: { composerError = $0 },
                mentionPicks: $draft.mentionPicks,
                catalog: connection.providerCatalog,
                seats: store.seats(for: thread.root.id),
                loadSeats: { Task { await store.loadSeats(rootId: thread.root.id) } },
                draftKey: draftKey,
                readOnly: ComposerReadOnlyReason.forChannel(thread.channel),
                isFlushInCard: true,
                autoFocus: true,
                onDismiss: {
                    if voice.dictationState != .idle {
                        Task { await voice.cancelDictation() }
                    }
                    composerError = nil
                    onToggleComposer()
                }
            )
        }
    }

    private func sendQuickReply() {
        let draftKey = ComposerDraftStore.channelDraftId(
            channelId: thread.channel.id,
            rootId: thread.root.id
        )
        PostSubmission.send(
            $draft,
            using: store,
            channelId: thread.channel.id,
            replyToId: thread.root.id,
            buddies: workspaceBuddies,
            draftKey: draftKey,
            errorMessage: $composerError,
            haptics: true
        ) { created in
            onReplySent(created)
        }
    }

    #if DEBUG
    private static func debugPreviewAttachments() -> [MediaAttachmentUpload] {
        #if os(iOS)
        let colors: [UIColor] = [
            UIColor(red: 0.45, green: 0.36, blue: 0.72, alpha: 1),
            UIColor(red: 0.22, green: 0.62, blue: 0.68, alpha: 1),
        ]
        return colors.enumerated().compactMap { idx, color in
            let renderer = UIGraphicsImageRenderer(size: CGSize(width: 96, height: 144))
            let data = renderer.pngData { ctx in
                color.setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: 96, height: 144))
                UIColor.white.withAlphaComponent(0.28).setFill()
                ctx.fill(CGRect(x: 12, y: 20, width: 72, height: 14))
                ctx.fill(CGRect(x: 12, y: 44, width: 54, height: 10))
            }
            return MediaAttachmentUpload(filename: "Screenshot-\(idx + 1).png", mimeType: "image/png", data: data)
        }
        #else
        return []
        #endif
    }
    #endif
}

// MARK: - Compact Post Row inside Thread Card (with clipped preview expansion)

private struct ThreadCardPostRow: View {
    @Environment(\.buddiesTheme) private var theme

    let post: Post
    let rootId: String
    let connection: AppConnectionStore
    let buddyNames: [String: String]
    let isStickyUnreadReply: Bool

    @State private var requestedFullMessage = false

    private var store: ChannelsStore { connection.channelsStore }

    private var displayedPost: Post {
        if post.id == rootId {
            return store.threadRoot(for: rootId) ?? post
        }
        return store.threadReplies(for: rootId).first(where: { $0.id == post.id }) ?? post
    }

    private var authorName: String {
        ChannelFeedHelpers.authorName(for: displayedPost.author, connection: connection)
    }

    private var authorBuddy: Buddy? {
        displayedPost.author.buddyId.flatMap { connection.buddy(for: $0) }
    }

    var body: some View {
        let current = displayedPost
        let isLoadingFull = requestedFullMessage && store.isLoadingThread(rootId)
        let loadError = requestedFullMessage ? store.threadRefreshError(for: rootId) : nil
        let loadedThread = store.threadRoot(for: rootId) != nil

        HStack(alignment: .top, spacing: 9) {
            if current.author.isOwner {
                AvatarView.owner(size: 26)
            } else if let authorBuddy {
                AvatarView(buddy: authorBuddy, size: 26)
            } else {
                AvatarView(id: current.author.actorKey, name: authorName, size: 26)
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(authorName)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(theme.textBright)
                    if let created = current.createdDate {
                        TimelineView(.periodic(from: .now, by: 60)) { context in
                            Text(RelativeTimestampText.formatted(created, relativeTo: context.date))
                                .font(.caption2)
                                .foregroundStyle(theme.textMuted)
                                .monospacedDigit()
                        }
                    }
                    if isStickyUnreadReply {
                        Text("New")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(theme.userBright)
                    }
                    Spacer(minLength: 0)
                }

                MarkdownContentView(
                    current.body,
                    collapsible: current.clippedFrom == nil,
                    resolveMediaURL: { connection.mediaURL(for: $0) },
                    buddyNames: buddyNames
                )

                if let clippedFrom = current.clippedFrom {
                    if isLoadingFull {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("Loading full message…")
                                .font(.caption)
                                .foregroundStyle(theme.textSecondary)
                        }
                        .padding(.top, 2)
                    } else if loadError != nil {
                        Button("Could not load: retry") {
                            loadFullMessage()
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(theme.warningBright)
                        .buttonStyle(.plain)
                        .padding(.top, 2)
                    } else if requestedFullMessage && loadedThread {
                        Text("Longer than the latest page: open the thread to read it")
                            .font(.caption)
                            .foregroundStyle(theme.textSecondary)
                            .padding(.top, 2)
                    } else {
                        Button("Show full message (\(clippedFrom) characters)") {
                            loadFullMessage()
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(theme.primaryBright)
                        .buttonStyle(.plain)
                        .padding(.top, 2)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(isStickyUnreadReply ? theme.user.opacity(theme.isLight ? 0.06 : 0.085) : Color.clear)
        .overlay(alignment: .leading) {
            if isStickyUnreadReply {
                Rectangle().fill(theme.user.opacity(0.65)).frame(width: 2)
            }
        }
    }

    private func loadFullMessage() {
        requestedFullMessage = true
        Task {
            await store.loadThread(rootPostId: rootId, refresh: true)
        }
    }
}

// MARK: - Legacy Compact Row (used by WorkspaceHomeView, Hidden section & status unit tests)

struct FollowedThreadRow: View {
    let thread: FollowedThread
    let connection: AppConnectionStore
    let projectName: String?

    // Hidden includes already-read history. Adding it to the tail made 1 new reply in a
    // 31-reply thread look like 31 unread. Guard: threadPreviewAndUnreadCounts.
    static func status(_ thread: FollowedThread) -> String {
        switch thread.tail {
        case .unread(let hidden, let posts):
            if let count = thread.unread, count > 0 { return "\(count) unread" }
            if posts.isEmpty { return "Unread" }
            if posts.count == 20 && hidden > 0 { return "20+ unread" }
            return "\(posts.count) unread"
        case .caughtUp:
            return thread.replies == 1 ? "1 reply" : "\(thread.replies) replies"
        case .unknown:
            return "Status unknown"
        }
    }

    var body: some View {
        NavigationLink(value: AppRoute.thread(
            channelId: thread.channel.id, rootPostId: thread.root.id, workspaceId: thread.channel.workspaceId
        )) {
            FollowedThreadRowContent(
                thread: thread,
                connection: connection,
                projectName: projectName
            )
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens thread")
    }
}

private struct FollowedThreadRowContent: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.dynamicTypeSize) private var typeSize
    let thread: FollowedThread
    let connection: AppConnectionStore
    let projectName: String?

    private var largeText: Bool { typeSize.isAccessibilitySize }

    private func preview(_ reply: Post, channel: String) -> some View {
        let sender = ChannelFeedHelpers.authorName(for: reply.author, connection: connection)
        let project = connection.workspace(for: thread.channel.workspaceId)?.name ?? ""
        let name = sender.hasPrefix(project + " ") ? String(sender.dropFirst(project.count + 1)) : sender
        let body = ChannelFeedHelpers.plainSnippet(from: reply.body)
        // Inline attribution lets the second line return to the full left margin.
        var prefix = AttributedString(channel == sender ? "" : "\(name) · ")
        prefix.font = .footnote.weight(.semibold)
        return Text(prefix + AttributedString(body))
            .font(.footnote)
            .foregroundStyle(theme.textSecondary)
            .lineLimit(largeText ? nil : (thread.isUnread || thread.needsOwnerReply ? 2 : 1))
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel("\(sender). \(body)")
    }

    var body: some View {
        let channel = ChannelFeedHelpers.channelBadgeLabel(for: thread.channel, connection: connection)
        let subject = ChannelFeedHelpers.plainSnippet(from: thread.root.body, topic: true)
        let status = FollowedThreadRow.status(thread)
        let replying = connection.channelsStore.replyingRoots.contains(thread.root.id)
        let silence = connection.channelsStore.silentMinutes[thread.root.id]
        let needsReply = thread.needsOwnerReply
        let emphasized = thread.isUnread || needsReply
        let activity = thread.latestReply?.createdDate ?? thread.root.createdDate
        let quiet = !emphasized && !replying && (activity?.timeIntervalSinceNow ?? 0) <= -86_400

        VStack(alignment: .leading, spacing: 3) {
            Text(subject)
                .font(.callout.weight(emphasized ? .bold : .medium))
                .foregroundStyle(emphasized ? theme.textBright : (quiet ? theme.textSecondary : theme.textPrimary))
                .lineLimit(largeText ? nil : 2)
                .fixedSize(horizontal: false, vertical: true)

            let layout = largeText
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 3))
                : AnyLayout(HStackLayout(spacing: 8))
            layout {
                HStack(spacing: 5) {
                    if let projectName {
                        Text(projectName)
                        Text("·")
                    }
                    Text(channel).foregroundStyle(theme.primaryBright)
                    if thread.channel.archivedAt != nil { Text("Archived") }
                }
                .lineLimit(largeText ? nil : 1)
                .fontWeight(.medium)
                if !largeText { Spacer(minLength: 0) }
                HStack(spacing: 10) {
                    if needsReply {
                        Text("Needs reply").bold().foregroundStyle(theme.queueBright)
                    } else if let silence {
                        Text("Silent \(silence)m").bold().foregroundStyle(theme.warningBright)
                    } else if replying {
                        Text("Replying…").bold().foregroundStyle(theme.success)
                    }
                    if thread.isUnread || (!needsReply && !replying && silence == nil) {
                        Text(status)
                            .fontWeight(thread.isUnread ? .bold : .regular)
                            .foregroundStyle(thread.isUnread ? theme.userBright : theme.textSecondary)
                    }
                    if let activity {
                        TimelineView(.periodic(from: .now, by: 60)) { context in
                            Text(RelativeTimestampText.formatted(activity, relativeTo: context.date))
                                .accessibilityLabel(Text(activity.formatted(.relative(presentation: .numeric))))
                        }
                    }
                }
                .monospacedDigit()
                .layoutPriority(1)
            }
            .font(.footnote)
            .foregroundStyle(theme.textSecondary)

            if let reply = thread.latestReply { preview(reply, channel: channel) }
        }
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(emphasized ? theme.user.opacity(0.035) : Color.clear)
        .overlay(alignment: .leading) {
            if emphasized { Rectangle().fill(needsReply ? theme.queue : theme.user).frame(width: 3) }
        }
        .overlay(alignment: .bottom) {
            HairlineDivider()
        }
        .contentShape(Rectangle())
    }
}
