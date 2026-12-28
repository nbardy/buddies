import BuddiesCore
import BuddiesVoice
import BuddiesWire
import SwiftUI

/// Inbox listing followed threads across a workspace with channel badges,
/// unread indicators, root snippets, reply counts, and latest reply previews.
public struct ThreadsInboxView: View {
    public let workspaceId: String
    public let connection: AppConnectionStore
    public let voice: VoiceCoordinator
    public let onOpenThread: (_ channelId: String, _ rootPostId: String) -> Void

    @State private var isLoading = false

    public init(
        workspaceId: String,
        connection: AppConnectionStore,
        voice: VoiceCoordinator,
        onOpenThread: @escaping (_ channelId: String, _ rootPostId: String) -> Void
    ) {
        self.workspaceId = workspaceId
        self.connection = connection
        self.voice = voice
        self.onOpenThread = onOpenThread
    }

    private var channelsStore: ChannelsStore {
        connection.channelsStore
    }

    private var threads: [FollowedThread] {
        channelsStore.followedThreads(for: workspaceId)
    }

    public var body: some View {
        ScrollView {
            LazyVStack(spacing: BuddiesTheme.Spacing.sm) {
                if threads.isEmpty && isLoading {
                    ForEach(0..<5, id: \.self) { _ in
                        SkeletonRowView(showsAvatar: true, lineCount: 3)
                            .padding(BuddiesTheme.Spacing.md)
                            .buddiesSurface(cornerRadius: BuddiesTheme.Radius.md)
                    }
                } else if threads.isEmpty, let error = channelsStore.lastError {
                    InlineErrorCard(message: error) {
                        Task { await loadThreads() }
                    }
                    .padding(.top, BuddiesTheme.Spacing.lg)
                } else if threads.isEmpty {
                    EmptyStateView(
                        icon: "bubble.left.and.bubble.right",
                        title: "No followed threads",
                        message: "Threads you start or reply to across channels will appear here."
                    )
                    .padding(.vertical, BuddiesTheme.Spacing.xl * 2)
                } else {
                    ForEach(threads, id: \.root.id) { thread in
                        Button {
                            Haptics.impact(.light)
                            onOpenThread(thread.channel.id, thread.root.id)
                        } label: {
                            FollowedThreadRow(
                                thread: thread,
                                connection: connection
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(.horizontal, BuddiesTheme.Spacing.lg)
            .padding(.vertical, BuddiesTheme.Spacing.md)
        }
        .background(BuddiesTheme.canvas)
        .navigationTitle("Threads")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task(id: workspaceId) {
            await loadThreads()
        }
        .refreshable {
            await loadThreads()
        }
    }

    private func loadThreads() async {
        isLoading = true
        defer { isLoading = false }
        await channelsStore.loadFollowedThreads(workspaceId: workspaceId)
    }
}

// MARK: - Followed Thread Row

private struct FollowedThreadRow: View {
    let thread: FollowedThread
    let connection: AppConnectionStore

    private var channelLabel: String {
        ChannelFeedHelpers.channelBadgeLabel(for: thread.channel, connection: connection)
    }

    private var rootAuthorName: String {
        ChannelFeedHelpers.authorName(for: thread.root.author, connection: connection)
    }

    private var isUnread: Bool {
        if case .unread = thread.tail {
            return true
        }
        return false
    }

    private var unreadCount: Int {
        if case .unread(let hidden, let posts) = thread.tail {
            return hidden + posts.count
        }
        return 0
    }

    private var latestReply: Post? {
        switch thread.tail {
        case .unread(_, let posts), .caughtUp(_, let posts):
            return posts.last
        case .unknown:
            return nil
        }
    }

    private var activityDate: Date? {
        latestReply?.createdDate ?? thread.root.createdDate
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous)

        VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.sm) {
            // Header: channel badge + reply count + unread badge + timestamp
            HStack(spacing: BuddiesTheme.Spacing.sm) {
                Text(channelLabel)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(BuddiesTheme.accent)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(BuddiesTheme.accentSoft, in: Capsule())
                    .lineLimit(1)

                HStack(spacing: 3) {
                    Image(systemName: "bubble.left.and.bubble.right")
                        .font(.caption2)
                    Text("\(thread.replies)")
                        .font(.caption.weight(.medium))
                        .monospacedDigit()
                }
                .foregroundStyle(BuddiesTheme.textTertiary)

                Spacer(minLength: BuddiesTheme.Spacing.xs)

                if isUnread {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(BuddiesTheme.accent)
                            .frame(width: 7, height: 7)

                        if unreadCount > 0 {
                            Text("\(unreadCount)")
                                .font(.caption2.weight(.bold))
                                .monospacedDigit()
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(BuddiesTheme.accent, in: Capsule())
                        }
                    }
                    .accessibilityLabel(unreadCount > 0 ? "\(unreadCount) unread replies" : "Unread replies")
                }

                if let activityDate {
                    RelativeTimestampText(date: activityDate, style: .compact)
                }
            }

            // Root post author & snippet
            HStack(alignment: .top, spacing: BuddiesTheme.Spacing.sm) {
                if thread.root.author.isOwner {
                    AvatarView.owner(size: 28)
                } else {
                    AvatarView(
                        id: thread.root.author.buddyId ?? thread.root.author.actorKey,
                        name: rootAuthorName,
                        size: 28
                    )
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(rootAuthorName)
                        .font(.subheadline.weight(isUnread ? .semibold : .medium))
                        .foregroundStyle(BuddiesTheme.textPrimary)
                        .lineLimit(1)

                    Text(ChannelFeedHelpers.plainSnippet(from: thread.root.body))
                        .font(.subheadline)
                        .foregroundStyle(BuddiesTheme.textSecondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            // Latest reply preview
            if let latestReply {
                let replyAuthorName = ChannelFeedHelpers.authorName(for: latestReply.author, connection: connection)

                HStack(alignment: .top, spacing: BuddiesTheme.Spacing.sm) {
                    RoundedRectangle(cornerRadius: 1, style: .continuous)
                        .fill(isUnread ? BuddiesTheme.accent : BuddiesTheme.hairline)
                        .frame(width: 2.5)
                        .padding(.vertical, 2)

                    latestReplyPreviewText(authorName: replyAuthorName, body: latestReply.body)
                }
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .padding(.leading, 4)
            }
        }
        .padding(BuddiesTheme.Spacing.md)
        .background(BuddiesTheme.surface, in: shape)
        .overlay {
            shape.strokeBorder(
                isUnread ? BuddiesTheme.accent.opacity(0.32) : BuddiesTheme.hairline,
                lineWidth: isUnread ? 1.2 : 1
            )
        }
        .contentShape(shape)
    }

    private func latestReplyPreviewText(authorName: String, body: String) -> Text {
        var authorAttr = AttributedString("\(authorName): ")
        authorAttr.font = .caption.weight(.semibold)
        authorAttr.foregroundColor = isUnread ? BuddiesTheme.accent : BuddiesTheme.textPrimary

        var bodyAttr = AttributedString(ChannelFeedHelpers.plainSnippet(from: body, maxLength: 100))
        bodyAttr.font = .caption
        bodyAttr.foregroundColor = BuddiesTheme.textSecondary

        return Text(authorAttr + bodyAttr)
    }
}
