import BuddiesCore
import BuddiesWire
import SwiftUI

/// The tab starts across projects. Channels and Home start inside their own project.
public struct ThreadsInboxView: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var typeSize

    private let connection: AppConnectionStore
    @State private var scope: ThreadScope
    @State private var unreadOnly = false
    @State private var isLoading = false
    @State private var showHidden = false
    @State private var undoHiddenThreadId: String?
    @State private var undoDismissTask: Task<Void, Never>?

    public init(connection: AppConnectionStore, workspaceId: String? = nil) {
        self.connection = connection
        _scope = State(initialValue: workspaceId.map(ThreadScope.project) ?? .all)
    }

    private var store: ChannelsStore { connection.channelsStore }

    private var scopes: [ThreadScope] {
        if scope == .all && store.needsProjectFanout {
            return connection.workspaces.map { .project($0.id) }
        }
        return [scope]
    }

    private func name(_ value: ThreadScope) -> String {
        switch value {
        case .all: "All projects"
        case .project(let id): connection.workspace(for: id)?.name ?? "Unavailable project"
        }
    }

    public var body: some View {
        let ids = scopes
        let rows = store.followedThreads(in: ids).filter { !unreadOnly || $0.isUnread }
        let hiddenRows = store.hiddenFollowedThreads(in: ids)
        let failures = ids.filter { store.followedErrors[$0] != nil }
        let truncated = ids.filter { id in
            guard let page = store.followedPages[id], page.more else { return false }
            return !unreadOnly || page.threads.allSatisfy(\.isUnread)
        }
        let expandable = truncated.filter { (store.followedPages[$0]?.threads.count ?? 0) < 200 }

        VStack(spacing: 0) {
            filters
            HairlineDivider()
            List {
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
                    }
                    .buttonStyle(.plain)
                    .plainThreadListRow()
                }
                if rows.isEmpty && (isLoading || connection.isConnecting) {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .padding()
                        .plainThreadListRow()
                } else if rows.isEmpty && failures.isEmpty {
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
                ForEach(rows, id: \.root.id) { thread in
                    threadListRow(thread)
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button {
                                hideThread(thread)
                            } label: {
                                Label("Hide", systemImage: "eye.slash")
                            }
                            .tint(theme.textMuted)
                        }
                        .contextMenu {
                            Button {
                                hideThread(thread)
                            } label: {
                                Label("Hide thread", systemImage: "eye.slash")
                            }
                        }
                }
                if !expandable.isEmpty {
                    Button("Show older threads") {
                        Task { await load(expandable, loadMore: true) }
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .disabled(isLoading)
                    .plainThreadListRow()
                } else if !truncated.isEmpty {
                    Text("Showing the first 200 threads. Narrow the list by project or search for a post.")
                        .font(.footnote)
                        .foregroundStyle(theme.textSecondary)
                        .padding(12)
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
                await load(scopes)
            }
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
        .navigationTitle("Threads")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task(id: ids) { await load(ids) }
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
            undoHiddenThreadId = thread.root.id
        }
        scheduleUndoDismiss()
    }

    private func unhideThread(_ thread: FollowedThread) {
        Haptics.selection()
        withAnimation(.snappy(duration: 0.25)) {
            store.unhideThread(rootId: thread.root.id)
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

    private var filters: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
            : AnyLayout(HStackLayout(spacing: 8))
        return layout {
            Menu {
                Picker("Project", selection: $scope) {
                    Text("All projects").tag(ThreadScope.all)
                    ForEach(connection.workspaces) { project in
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

    private func load(_ ids: [ThreadScope], loadMore: Bool = false) async {
        isLoading = true
        defer { if !Task.isCancelled { isLoading = false } }
        async let badges: Void = connection.refreshUnread()
        async let responding: Void = store.loadReplyingRoots()
        await store.loadFollowedThreads(scopes: ids, loadMore: loadMore)
        _ = await (badges, responding)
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
