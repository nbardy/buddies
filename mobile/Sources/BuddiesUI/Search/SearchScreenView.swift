import BuddiesCore
import BuddiesVoice
import BuddiesWire
import SwiftUI

/// Global search across workspace channels/posts and all conversations with scoped filtering.
public struct SearchScreenView: View {
    @Environment(\.buddiesTheme) private var theme

    public enum Scope: String, CaseIterable, Identifiable, Sendable {
        case all = "All"
        case channelsAndPosts = "Channels & Posts"
        case messages = "Messages"

        public var id: String { rawValue }
    }

    private let connection: AppConnectionStore
    private let voice: VoiceCoordinator
    private let onOpenChannel: (Channel) -> Void
    private let onOpenThread: (_ channelId: String, _ rootPostId: String) -> Void
    private let onOpenConversation: (String) -> Void

    @State private var searchText: String = ""
    @State private var selectedScope: Scope = .all

    public init(
        connection: AppConnectionStore,
        voice: VoiceCoordinator,
        onOpenChannel: @escaping (Channel) -> Void,
        onOpenThread: @escaping (_ channelId: String, _ rootPostId: String) -> Void,
        onOpenConversation: @escaping (String) -> Void
    ) {
        self.connection = connection
        self.voice = voice
        self.onOpenChannel = onOpenChannel
        self.onOpenThread = onOpenThread
        self.onOpenConversation = onOpenConversation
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

    private var matchingConversations: [GlobalSearchHit] {
        searchStore.conversationHits
    }

    private var visibleChannels: [Channel] {
        selectedScope == .messages ? [] : matchingChannels
    }

    private var visiblePosts: [Post] {
        selectedScope == .messages ? [] : matchingPosts
    }

    private var visibleConversations: [GlobalSearchHit] {
        selectedScope == .channelsAndPosts ? [] : matchingConversations
    }

    private var hasAnyResultsInCurrentScope: Bool {
        !visibleChannels.isEmpty || !visiblePosts.isEmpty || !visibleConversations.isEmpty
    }

    private var hasResultsOutsideScope: Bool {
        switch selectedScope {
        case .all:
            return false
        case .channelsAndPosts:
            return !matchingConversations.isEmpty
        case .messages:
            return !matchingChannels.isEmpty || !matchingPosts.isEmpty
        }
    }

    public var body: some View {
        VStack(spacing: 0) {
            scopeHeader
            resultsArea
        }
        .buddiesPane(.center)
        .navigationTitle("Search")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.large)
        #endif
        .searchable(
            text: $searchText,
            prompt: "Search channels, posts, and messages"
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

    // MARK: - Scope Picker & Errors

    private var scopeHeader: some View {
        VStack(spacing: BuddiesTheme.Spacing.sm) {
            Picker("Search scope", selection: $selectedScope) {
                ForEach(Scope.allCases) { scope in
                    Text(scope.rawValue).tag(scope)
                }
            }
            .pickerStyle(.segmented)
            .onChange(of: selectedScope) { _, _ in
                Haptics.selection()
            }

            if let errorMessage = searchStore.errorMessage {
                InlineErrorCard(
                    message: errorMessage,
                    retryTitle: "Retry",
                    onRetry: {
                        searchStore.search(query: searchText, workspaceId: connection.selectedWorkspace?.id)
                    }
                )
            }
        }
        .padding(.horizontal, BuddiesTheme.Spacing.lg)
        .padding(.top, BuddiesTheme.Spacing.sm)
        .padding(.bottom, BuddiesTheme.Spacing.md)
        .frame(maxWidth: 760)
        .frame(maxWidth: .infinity)
        .background(theme.paneCenter)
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
        } else if searchStore.isSearching && !hasAnyResultsInCurrentScope {
            VStack(spacing: BuddiesTheme.Spacing.md) {
                ProgressView()
                    .controlSize(.regular)
                    .tint(theme.primary)
                Text("Searching \"\(trimmedQuery)\"…")
                    .font(.subheadline)
                    .foregroundStyle(theme.textSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if !hasAnyResultsInCurrentScope {
            ScrollView {
                EmptyStateView(
                    icon: "doc.text.magnifyingglass",
                    title: "No Results",
                    message: hasResultsOutsideScope
                        ? "No matches in \(selectedScope.rawValue). Switch scope to view other results."
                        : "Nothing matched \"\(trimmedQuery)\". Try a shorter keyword or different phrase.",
                    actionTitle: hasResultsOutsideScope ? "Show All" : nil,
                    action: hasResultsOutsideScope ? { selectedScope = .all } : nil
                )
                .padding(.top, BuddiesTheme.Spacing.xl)
                .frame(maxWidth: 760)
                .frame(maxWidth: .infinity)
            }
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: BuddiesTheme.Spacing.lg) {
                    if searchStore.isSearching {
                        HStack(spacing: BuddiesTheme.Spacing.sm) {
                            ProgressView()
                                .controlSize(.small)
                                .tint(theme.primary)
                            Text("Updating results…")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(theme.textSecondary)
                        }
                        .padding(.horizontal, BuddiesTheme.Spacing.xs)
                    }

                    if !visibleChannels.isEmpty {
                        sectionHeader(title: "Channels", count: visibleChannels.count, icon: "number")
                        VStack(spacing: BuddiesTheme.Spacing.sm) {
                            ForEach(visibleChannels) { channel in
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

                    if !visiblePosts.isEmpty {
                        sectionHeader(title: "Posts", count: visiblePosts.count, icon: "text.bubble")
                        VStack(spacing: BuddiesTheme.Spacing.sm) {
                            ForEach(visiblePosts) { post in
                                Button {
                                    Haptics.impact(.light)
                                    onOpenThread(post.channelId, post.rootId ?? post.id)
                                } label: {
                                    PostHitCard(
                                        post: post,
                                        query: trimmedQuery,
                                        authorName: Self.authorName(for: post.author, connection: connection),
                                        authorId: post.author.actorKey
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    if !visibleConversations.isEmpty {
                        sectionHeader(title: "Messages", count: visibleConversations.count, icon: "bubble.left.and.bubble.right")
                        VStack(spacing: BuddiesTheme.Spacing.sm) {
                            ForEach(visibleConversations) { hit in
                                Button {
                                    Haptics.impact(.light)
                                    onOpenConversation(hit.conversationId)
                                } label: {
                                    ConversationHitCard(
                                        hit: hit,
                                        query: trimmedQuery,
                                        title: Self.conversationTitle(for: hit, connection: connection)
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
        if let workspace = connection.selectedWorkspace {
            return "Find channels and posts in \(workspace.name), plus messages across all conversations."
        }
        return "Find channels, posts, and messages across all conversations."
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

    // MARK: - Helpers

    private static func authorName(for actor: Actor, connection: AppConnectionStore) -> String {
        switch actor {
        case .owner:
            return "You"
        case .system:
            return "System"
        case let .buddy(id):
            return connection.buddy(for: id)?.name ?? id
        case let .unknown(raw):
            return raw
        }
    }

    private static func conversationTitle(for hit: GlobalSearchHit, connection: AppConnectionStore) -> String {
        if let row = connection.conversationsStore.rowById[hit.conversationId] {
            let trimmed = row.label.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        let pathComponent = URL(fileURLWithPath: hit.workingDirectory).lastPathComponent
        return pathComponent.isEmpty ? hit.conversationId : pathComponent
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
                            .background(theme.codeBackground, in: Capsule())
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
        .padding(BuddiesTheme.Spacing.md)
        .buddiesSurface(cornerRadius: BuddiesTheme.Radius.md)
        .contentShape(RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous))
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
                            .background(theme.codeBackground, in: Capsule())
                    }

                    Spacer(minLength: 4)

                    RelativeTimestampText(isoString: post.createdAt, style: .compact)
                }

                Text(highlightedSnippet(post.body, query: query, theme: theme))
                    .font(.subheadline)
                    .foregroundStyle(theme.textSecondary)
                    .lineLimit(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(BuddiesTheme.Spacing.md)
        .buddiesSurface(cornerRadius: BuddiesTheme.Radius.md)
        .contentShape(RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous))
    }
}

private struct ConversationHitCard: View {
    @Environment(\.buddiesTheme) private var theme
    let hit: GlobalSearchHit
    let query: String
    let title: String

    private var compactCwd: String {
        let trimmed = hit.workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let last = URL(fileURLWithPath: trimmed).lastPathComponent
        return last.isEmpty ? trimmed : last
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: BuddiesTheme.Spacing.sm) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(theme.textBright)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)

                RelativeTimestampText(isoString: hit.timestamp, style: .compact)
            }

            Text(highlightedSnippet(hit.snippet, query: query, theme: theme))
                .font(.subheadline)
                .foregroundStyle(theme.textSecondary)
                .lineLimit(3)
                .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 6) {
                let isAssistant = hit.role.lowercased() == "assistant"
                Text(hit.role.capitalized)
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .foregroundStyle(isAssistant ? theme.primary : theme.textSecondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        isAssistant ? theme.primarySoft : theme.codeBackground,
                        in: Capsule()
                    )

                if !compactCwd.isEmpty {
                    HStack(spacing: 3) {
                        Image(systemName: "folder")
                            .font(.system(size: 10))
                        Text(compactCwd)
                            .lineLimit(1)
                    }
                    .font(.caption2)
                    .foregroundStyle(theme.textMuted)
                }

                Spacer()

                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(theme.textMuted)
            }
        }
        .padding(BuddiesTheme.Spacing.md)
        .buddiesSurface(cornerRadius: BuddiesTheme.Radius.md)
        .contentShape(RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous))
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
