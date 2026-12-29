import BuddiesCore
import BuddiesWire
import SwiftUI

/// Search channels and posts in the current project.
public struct SearchScreenView: View {
    @Environment(\.buddiesTheme) private var theme

    private let connection: AppConnectionStore
    private let onOpenChannel: (Channel) -> Void
    private let onOpenThread: (_ channelId: String, _ rootPostId: String) -> Void

    @State private var searchText: String = ""

    public init(
        connection: AppConnectionStore,
        onOpenChannel: @escaping (Channel) -> Void,
        onOpenThread: @escaping (_ channelId: String, _ rootPostId: String) -> Void
    ) {
        self.connection = connection
        self.onOpenChannel = onOpenChannel
        self.onOpenThread = onOpenThread
    }

    private var searchStore: SearchStore {
        connection.searchStore
    }

    private var trimmedQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var matchingChannels: [Channel] {
        searchStore.workspaceResults?.channels ?? []
    }

    private var matchingPosts: [Post] {
        searchStore.workspaceResults?.posts ?? []
    }

    private var hasResults: Bool {
        !matchingChannels.isEmpty || !matchingPosts.isEmpty
    }

    public var body: some View {
        VStack(spacing: 0) {
            if let error = searchStore.errorMessage {
                InlineErrorCard(message: error) {
                    searchStore.search(query: searchText, workspaceId: connection.selectedWorkspace?.id)
                }
            }
            resultsArea
        }
        .buddiesPane(.center)
        .navigationTitle("Search")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.large)
        #endif
        .searchable(
            text: $searchText,
            prompt: "Search channels and posts"
        )
        .onChange(of: searchText) { _, newValue in
            searchStore.search(query: newValue, workspaceId: connection.selectedWorkspace?.id)
        }
        .onChange(of: connection.selectedWorkspaceId) { _, _ in
            guard !trimmedQuery.isEmpty else { return }
            searchStore.search(query: searchText, workspaceId: connection.selectedWorkspace?.id)
        }
        .onSubmit(of: .search) {
            searchStore.search(query: searchText, workspaceId: connection.selectedWorkspace?.id)
        }
        .onAppear {
            if searchText.isEmpty && !searchStore.query.isEmpty {
                searchText = searchStore.query
            }
        }
    }

    // MARK: - Results Content

    @ViewBuilder
    private var resultsArea: some View {
        if trimmedQuery.isEmpty {
            ScrollView {
                EmptyStateView(
                    icon: "magnifyingglass",
                    title: "Search Buddies",
                    message: emptyPromptMessage
                )
                .padding(.top, BuddiesTheme.Spacing.xl)
                .frame(maxWidth: 760)
                .frame(maxWidth: .infinity)
            }
        } else if searchStore.isSearching && !hasResults {
            VStack(spacing: BuddiesTheme.Spacing.md) {
                ProgressView()
                    .controlSize(.regular)
                    .tint(theme.primary)
                Text("Searching \"\(trimmedQuery)\"…")
                    .font(.subheadline)
                    .foregroundStyle(theme.textSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if !hasResults {
            ScrollView {
                EmptyStateView(
                    icon: "doc.text.magnifyingglass",
                    title: "No Results",
                    message: "Nothing matched “\(trimmedQuery)”. Try a shorter keyword or phrase."
                )
                .padding(.top, BuddiesTheme.Spacing.xl)
                .frame(maxWidth: 760)
                .frame(maxWidth: .infinity)
            }
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: BuddiesTheme.Spacing.lg) {
                    if !matchingChannels.isEmpty {
                        sectionHeader(title: "Channels", count: matchingChannels.count, icon: "number")
                        VStack(spacing: 0) {
                            ForEach(matchingChannels) { channel in
                                Button {
                                    Haptics.impact(.light)
                                    onOpenChannel(channel)
                                } label: {
                                    ChannelHitCard(channel: channel)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    if !matchingPosts.isEmpty {
                        sectionHeader(title: "Posts", count: matchingPosts.count, icon: "text.bubble")
                        VStack(spacing: 0) {
                            ForEach(matchingPosts) { post in
                                Button {
                                    Haptics.impact(.light)
                                    onOpenThread(post.channelId, post.rootId ?? post.id)
                                } label: {
                                    PostHitCard(
                                        post: post,
                                        query: trimmedQuery,
                                        authorName: ChannelFeedHelpers.authorName(for: post.author, connection: connection),
                                        authorId: post.author.actorKey
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .padding(.horizontal, BuddiesTheme.Spacing.lg)
                .padding(.bottom, BuddiesTheme.Spacing.xl)
                .frame(maxWidth: 760)
                .frame(maxWidth: .infinity)
            }
        }
    }

    private var emptyPromptMessage: String {
        guard let workspace = connection.selectedWorkspace else { return "Select a project to search." }
        return "Find channels and posts in \(workspace.name)."
    }

    private func sectionHeader(title: String, count: Int, icon: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.caption.weight(.semibold))
                .foregroundStyle(theme.primary)
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(theme.textSecondary)
                .textCase(.uppercase)
            Text("\(count)")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(theme.textMuted)
                .monospacedDigit()
            Spacer()
        }
        .padding(.top, 2)
    }

}

// MARK: - Result Cards

private struct ChannelHitCard: View {
    @Environment(\.buddiesTheme) private var theme
    let channel: Channel

    private var presentation: (icon: String, name: String, subtitle: String) {
        switch channel.kind {
        case let .public(name, purpose):
            return ("number", "#\(name)", purpose)
        case let .direct(members):
            return ("person.2", "Direct message", "\(members.count) members")
        case let .task(taskId):
            return ("checklist", "Task channel", taskId)
        case let .unknown(raw):
            return ("bubble.left", raw, channel.id)
        }
    }

    var body: some View {
        HStack(spacing: BuddiesTheme.Spacing.md) {
            Image(systemName: presentation.icon)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(theme.primary)
                .frame(width: 34, height: 34)
                .background(theme.primarySoft, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(presentation.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(theme.textBright)
                        .lineLimit(1)

                    if channel.archivedAt != nil {
                        Text("Archived")
                            .font(.system(size: 10, weight: .semibold, design: .rounded))
                            .foregroundStyle(theme.textMuted)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                    }
                }

                if !presentation.subtitle.isEmpty {
                    Text(presentation.subtitle)
                        .font(.caption)
                        .foregroundStyle(theme.textSecondary)
                        .lineLimit(2)
                }
            }

            Spacer(minLength: 4)

            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(theme.textMuted)
        }
        .padding(.vertical, 8)
        .frame(minHeight: 44)
        .overlay(alignment: .bottom) {
            Rectangle().fill(theme.borderSubtle).frame(height: 0.5)
        }
        .contentShape(Rectangle())
    }
}

private struct PostHitCard: View {
    @Environment(\.buddiesTheme) private var theme
    let post: Post
    let query: String
    let authorName: String
    let authorId: String

    var body: some View {
        HStack(alignment: .top, spacing: BuddiesTheme.Spacing.md) {
            if post.author.isOwner {
                AvatarView.owner(size: 32)
            } else {
                AvatarView(id: authorId, name: authorName, size: 32)
            }

            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(authorName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(theme.textBright)
                        .lineLimit(1)

                    if post.rootId != nil {
                        Text("Thread reply")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(theme.textMuted)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                    }

                    Spacer(minLength: 4)

                    RelativeTimestampText(isoString: post.createdAt, style: .compact)
                }

                Text(highlightedSnippet(ChannelFeedHelpers.plainSnippet(from: post.body, maxLength: 280), query: query, theme: theme))
                    .font(.subheadline)
                    .foregroundStyle(theme.textSecondary)
                    .lineLimit(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.vertical, 8)
        .frame(minHeight: 44)
        .overlay(alignment: .bottom) {
            Rectangle().fill(theme.borderSubtle).frame(height: 0.5)
        }
        .contentShape(Rectangle())
    }
}

// MARK: - Highlight Helper

private func highlightedSnippet(_ text: String, query: String, theme: ResolvedTheme) -> AttributedString {
    let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
    var attributed = AttributedString(cleaned)
    let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedQuery.isEmpty else { return attributed }

    var searchRange = attributed.startIndex..<attributed.endIndex
    while let match = attributed[searchRange].range(of: trimmedQuery, options: [.caseInsensitive, .diacriticInsensitive]) {
        attributed[match].foregroundColor = theme.textBright
        attributed[match].backgroundColor = theme.primarySoft
        attributed[match].inlinePresentationIntent = .stronglyEmphasized
        searchRange = match.upperBound..<attributed.endIndex
    }
    return attributed
}
