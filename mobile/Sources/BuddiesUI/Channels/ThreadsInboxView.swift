import BuddiesCore
import BuddiesVoice
import BuddiesWire
import SwiftUI

/// Desktop-unified Threads inbox (`ThreadsPane.css`):
/// clean `paneCenter` canvas with Material 3 level-1 cards, subtle unread tint and border,
/// glowing author sigils, channel `#name` pills, and vertical-bar latest-reply previews.
public struct ThreadsInboxView: View {
    @Environment(\.buddiesTheme) private var theme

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
            LazyVStack(spacing: BuddiesTheme.Spacing.md) {
                if threads.isEmpty && isLoading {
                    ForEach(0..<5, id: \.self) { _ in
                        SkeletonRowView(showsAvatar: true, lineCount: 3)
                            .padding(14)
                            .buddiesElevation(
                                .level1,
                                cornerRadius: BuddiesTheme.Radius.md,
                                specularTop: true
                            )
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
                        .buttonStyle(ThreadCardButtonStyle())
                    }
                }
            }
            .frame(maxWidth: 760)
            .padding(.horizontal, BuddiesTheme.Spacing.lg)
            .padding(.vertical, BuddiesTheme.Spacing.lg)
            .frame(maxWidth: .infinity)
        }
        .buddiesPane(.center)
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
    @Environment(\.buddiesTheme) private var theme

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

        VStack(alignment: .leading, spacing: 11) {
            // Header: channel #name pill + reply count + unread indicator + timestamp
            HStack(spacing: BuddiesTheme.Spacing.sm) {
                Text(channelLabel)
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(isUnread ? theme.userBright : theme.primaryBright)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(isUnread ? theme.user.opacity(0.16) : theme.primarySoft, in: Capsule())
                    .overlay {
                        Capsule()
                            .strokeBorder(
                                isUnread ? theme.user.opacity(0.32) : theme.primary.opacity(0.22),
                                lineWidth: 0.75
                            )
                    }
                    .lineLimit(1)

                HStack(spacing: 4) {
                    Image(systemName: "bubble.left.and.bubble.right")
                        .font(.caption2)
                    Text("\(thread.replies)")
                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                }
                .foregroundStyle(theme.textMuted)

                Spacer(minLength: BuddiesTheme.Spacing.xs)

                if isUnread {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(theme.user)
                            .frame(width: 7, height: 7)

                        if unreadCount > 0 {
                            Text("\(unreadCount)")
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(theme.textOnAccent)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .frame(minWidth: 19)
                                .background(theme.user, in: Capsule())
                        }
                    }
                    .accessibilityLabel(unreadCount > 0 ? "\(unreadCount) unread replies" : "Unread replies")
                }

                if let activityDate {
                    RelativeTimestampText(date: activityDate, style: .compact)
                }
            }

            // Root post glowing sigil, author & snippet
            HStack(alignment: .top, spacing: 10) {
                if thread.root.author.isOwner {
                    AvatarView.owner(size: 32)
                } else {
                    AvatarView(
                        id: thread.root.author.buddyId ?? thread.root.author.actorKey,
                        name: rootAuthorName,
                        size: 32
                    )
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(rootAuthorName)
                        .font(.system(size: 14.5, weight: isUnread ? .bold : .semibold))
                        .foregroundStyle(isUnread ? theme.textBright : theme.textPrimary)
                        .lineLimit(1)

                    Text(ChannelFeedHelpers.plainSnippet(from: thread.root.body))
                        .font(.system(size: 14))
                        .foregroundStyle(theme.textSecondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            // Sleek vertical-bar latest reply preview
            if let latestReply {
                let replyAuthorName = ChannelFeedHelpers.authorName(for: latestReply.author, connection: connection)

                HStack(alignment: .top, spacing: 9) {
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(isUnread ? theme.user : theme.borderDefault)
                        .frame(width: 2.5)
                        .padding(.vertical, 2)

                    latestReplyPreviewText(authorName: replyAuthorName, body: latestReply.body)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .padding(.leading, 4)
                .padding(.top, 1)
            }
        }
        .padding(14)
        .background {
            if isUnread {
                shape.fill(theme.user.opacity(0.08))
            }
        }
        .buddiesElevation(
            .level1,
            cornerRadius: BuddiesTheme.Radius.md,
            showBorder: true,
            borderColor: isUnread ? theme.user.opacity(0.35) : nil,
            specularTop: true
        )
        .contentShape(shape)
    }

    private func latestReplyPreviewText(authorName: String, body: String) -> Text {
        var authorAttr = AttributedString("\(authorName): ")
        authorAttr.font = .system(size: 12.5, weight: .semibold)
        authorAttr.foregroundColor = isUnread ? theme.userBright : theme.textPrimary

        var bodyAttr = AttributedString(ChannelFeedHelpers.plainSnippet(from: body, maxLength: 120))
        bodyAttr.font = .system(size: 12.5)
        bodyAttr.foregroundColor = theme.textSecondary

        return Text(authorAttr + bodyAttr)
    }
}

private struct ThreadCardButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.99 : 1.0)
            .opacity(configuration.isPressed ? 0.92 : 1.0)
            .animation(.easeOut(duration: 0.14), value: configuration.isPressed)
    }
}
