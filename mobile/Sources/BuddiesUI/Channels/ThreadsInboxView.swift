import BuddiesCore
import BuddiesWire
import SwiftUI

/// The tab starts across projects. Channels and Home start inside their own project.
public struct ThreadsInboxView: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var typeSize

    private let connection: AppConnectionStore
    @State private var workspaceId: String?
    @State private var unreadOnly = false
    @State private var isLoading = false

    public init(connection: AppConnectionStore, workspaceId: String? = nil) {
        self.connection = connection
        _workspaceId = State(initialValue: workspaceId)
    }

    private var store: ChannelsStore { connection.channelsStore }

    private var workspaceIds: [String] {
        if let workspaceId { return [workspaceId] }
        return connection.workspaces.map(\.id)
    }

    public var body: some View {
        let ids = workspaceIds
        let rows = store.followedThreads(in: ids).filter { !unreadOnly || $0.isUnread }
        let failures = ids.filter { store.followedErrors[$0] != nil }
        let truncated = ids.filter { id in
            guard let page = store.followedPages[id], page.more else { return false }
            return !unreadOnly || page.threads.allSatisfy(\.isUnread)
        }
        let expandable = truncated.filter { store.followedThreads(for: $0).count < 200 }

        VStack(spacing: 0) {
            filters
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if !failures.isEmpty {
                        Button {
                            Task { await load(failures) }
                        } label: {
                            let names = failures.compactMap { connection.workspace(for: $0)?.name }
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
                            projectName: workspaceId == nil ? connection.workspace(for: thread.channel.workspaceId)?.name : nil
                        )
                    }
                    if !expandable.isEmpty {
                        Button("Show older threads") {
                            Task { await load(expandable, loadMore: true) }
                        }
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .disabled(isLoading)
                    } else if !truncated.isEmpty {
                        Text("Showing up to 200 threads per project.")
                            .font(.footnote).foregroundStyle(theme.textSecondary).padding(12)
                    }
                }
            }
            .refreshable {
                await connection.refreshOverview()
                await load(workspaceIds)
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
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await load(workspaceIds) } }
        }
    }

    private var filters: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
            : AnyLayout(HStackLayout(spacing: 8))
        return layout {
            Menu {
                Picker("Project", selection: $workspaceId) {
                    Text("All projects").tag(String?.none)
                    ForEach(connection.workspaces) { project in
                        Text(project.name).tag(Optional(project.id))
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Text(workspaceId.flatMap { connection.workspace(for: $0)?.name } ?? "All projects")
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

    private func load(_ ids: [String], loadMore: Bool = false) async {
        isLoading = true
        defer { if !Task.isCancelled { isLoading = false } }
        async let badges: Void = connection.refreshUnread()
        let ordered = ids.sorted {
            (connection.unreadByWorkspace[$0]?.unreadThreads ?? 0) >
                (connection.unreadByWorkspace[$1]?.unreadThreads ?? 0)
        }
        await store.loadFollowedThreads(workspaceIds: ordered, loadMore: loadMore)
        await badges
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
        let channel = ChannelFeedHelpers.channelBadgeLabel(for: thread.channel, connection: connection)
        let subject = ChannelFeedHelpers.plainSnippet(from: thread.root.body)
        let status = Self.status(thread)
        let activity = thread.latestReply?.createdDate ?? thread.root.createdDate
        let reply = thread.latestReply.map { post in
            (author: ChannelFeedHelpers.authorName(for: post.author, connection: connection),
             text: ChannelFeedHelpers.plainSnippet(from: post.body))
        }
        NavigationLink(value: AppRoute.thread(
            channelId: thread.channel.id, rootPostId: thread.root.id, workspaceId: thread.channel.workspaceId
        )) {
            VStack(alignment: .leading, spacing: 3) {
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
                        Text(status)
                            .fontWeight(thread.isUnread ? .bold : .regular)
                            .foregroundStyle(thread.isUnread ? theme.userBright : theme.textSecondary)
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

                Text(subject)
                    .font(.callout.weight(thread.isUnread ? .bold : .medium))
                    .foregroundStyle(thread.isUnread ? theme.textBright : theme.textPrimary)
                    .lineLimit(largeText ? nil : 2)
                    .fixedSize(horizontal: false, vertical: true)

                if let reply {
                    layout {
                        Text(reply.author)
                            .fontWeight(.semibold)
                            .frame(maxWidth: largeText ? nil : 138, alignment: .leading)
                            .fixedSize(horizontal: !largeText, vertical: true)
                        Text(reply.text)
                    }
                    .font(.footnote)
                    .foregroundStyle(theme.textSecondary)
                    .lineLimit(largeText ? nil : 1)
                }
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .overlay(alignment: .leading) {
                if thread.isUnread { Rectangle().fill(theme.user).frame(width: 3).padding(.vertical, 8) }
            }
            .overlay(alignment: .bottom) { Divider() }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens thread")
    }
}
