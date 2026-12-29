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
        let failures = ids.filter { store.followedErrors[$0] != nil }
        let truncated = ids.filter { id in
            guard let page = store.followedPages[id], page.more else { return false }
            return !unreadOnly || page.threads.allSatisfy(\.isUnread)
        }
        let expandable = truncated.filter { (store.followedPages[$0]?.threads.count ?? 0) < 200 }

        VStack(spacing: 0) {
            filters
            Rectangle().fill(theme.borderSubtle).frame(height: 0.5)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if !failures.isEmpty {
                        Button {
                            Task { await load(failures) }
                        } label: {
                            let names = failures.map { name($0) }
                            Text("Couldn’t refresh \(names.joined(separator: ", ")). Retry")
                                .font(.subheadline)
                                .foregroundStyle(theme.warning)
                                .padding(12)
                                .frame(minHeight: 44)
                        }
                        .buttonStyle(.plain)
                    }
                    if rows.isEmpty && (isLoading || connection.isConnecting) {
                        ProgressView().frame(maxWidth: .infinity).padding()
                    } else if rows.isEmpty && failures.isEmpty {
                        EmptyStateView(
                            icon: "bubble.left.and.bubble.right",
                            title: unreadOnly ? "You’re caught up" : "No followed threads",
                            message: unreadOnly ? "No unread threads here." : "Threads you start or reply to will appear here."
                        )
                        .padding(.vertical, 32)
                    }
                    ForEach(rows, id: \.root.id) { thread in
                        FollowedThreadRow(
                            thread: thread,
                            connection: connection,
                            projectName: scope == .all ? connection.workspace(for: thread.channel.workspaceId)?.name : nil
                        )
                    }
                    if !expandable.isEmpty {
                        Button("Show older threads") {
                            Task { await load(expandable, loadMore: true) }
                        }
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .disabled(isLoading)
                    } else if !truncated.isEmpty {
                        Text("Showing the first 200 threads. Narrow the list by project or search for a post.")
                            .font(.footnote).foregroundStyle(theme.textSecondary).padding(12)
                    }
                }
            }
            .refreshable {
                await connection.refreshOverview()
                await load(scopes)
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

struct FollowedThreadRow: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.dynamicTypeSize) private var typeSize
    let thread: FollowedThread
    let connection: AppConnectionStore
    let projectName: String?

    private var largeText: Bool { typeSize.isAccessibilitySize }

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
        let status = Self.status(thread)
        let replying = connection.channelsStore.replyingRoots.contains(thread.root.id)
        let silence = connection.channelsStore.silentMinutes[thread.root.id]
        let needsReply = thread.needsOwnerReply
        let emphasized = thread.isUnread || needsReply
        let activity = thread.latestReply?.createdDate ?? thread.root.createdDate
        let quiet = !emphasized && !replying && (activity?.timeIntervalSinceNow ?? 0) <= -86_400
        NavigationLink(value: AppRoute.thread(
            channelId: thread.channel.id, rootPostId: thread.root.id, workspaceId: thread.channel.workspaceId
        )) {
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
            // Fix-guard: SwiftUI's Divider() inside .overlay(alignment: .bottom) inherits the
            // enclosing horizontal axis on iOS 26 and draws vertically through the row center.
            .overlay(alignment: .bottom) {
                Rectangle().fill(theme.borderSubtle).frame(height: 0.5)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens thread")
    }
}
