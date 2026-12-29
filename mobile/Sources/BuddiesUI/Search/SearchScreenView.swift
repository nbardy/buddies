import BuddiesCore
import BuddiesWire
import SwiftUI

/// Global search across Buddies, workspace channels and posts, local conversations,
/// and deep message history (`GET /api/search`).
public struct SearchScreenView: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.openDestination) private var openDestination

    private let connection: AppConnectionStore
    private let onOpenChannel: (Channel) -> Void
    private let onOpenThread: (_ channelId: String, _ rootPostId: String) -> Void

    @State private var searchText: String = ""
    @State private var activeDirectoryFilter: String?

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

    private var workspaceDirectoryOption: String? {
        if let root = connection.selectedWorkspace?.rootPath.trimmingCharacters(in: .whitespacesAndNewlines),
           !root.isEmpty {
            return root
        }
        let fallback = connection.defaultCwd.trimmingCharacters(in: .whitespacesAndNewlines)
        return fallback.isEmpty ? nil : fallback
    }

    private var matchingBuddies: [BuddySearchHit] {
        searchStore.buddyHits
    }

    private var matchingChannels: [Channel] {
        searchStore.workspaceResults?.channels ?? []
    }

    private var matchingPosts: [Post] {
        searchStore.workspaceResults?.posts ?? []
    }

    private var matchingConversations: [ConversationRow] {
        searchStore.conversationHits
    }

    private var matchingHistoryGroups: [SearchHistoryGroup] {
        searchStore.historyGroups
    }

    private var channelNames: [String: String] {
        var map: [String: String] = [:]
        if let workspaceId = connection.selectedWorkspace?.id {
            for channel in connection.channelsStore.channels(for: workspaceId) {
                map[channel.id] = ChannelFeedHelpers.channelBadgeLabel(for: channel, connection: connection)
            }
        }
        for channel in matchingChannels {
            map[channel.id] = ChannelFeedHelpers.channelBadgeLabel(for: channel, connection: connection)
        }
        return map
    }

    private var hasAnyResults: Bool {
        !matchingBuddies.isEmpty
            || !matchingChannels.isEmpty
            || !matchingPosts.isEmpty
            || !matchingConversations.isEmpty
            || !matchingHistoryGroups.isEmpty
    }

    private var isLoadingAny: Bool {
        searchStore.isSearching || searchStore.isSearchingHistory
    }

    public var body: some View {
        VStack(spacing: 0) {
            if let folder = workspaceDirectoryOption {
                directoryFilterBar(folder: folder)
            }
            if let error = searchStore.errorMessage {
                InlineErrorCard(message: error) {
                    runSearch()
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
            prompt: "Search Buddies, channels, and history"
        )
        .onChange(of: searchText) { _, _ in
            runSearch()
        }
        .onChange(of: connection.selectedWorkspaceId) { _, _ in
            if activeDirectoryFilter != nil, let folder = workspaceDirectoryOption {
                activeDirectoryFilter = folder
            }
            runSearch()
        }
        .onChange(of: activeDirectoryFilter) { _, _ in
            runSearch()
        }
        .onSubmit(of: .search) {
            runSearch()
        }
        .onAppear {
            if searchText.isEmpty && !searchStore.query.isEmpty {
                searchText = searchStore.query
            }
            if activeDirectoryFilter == nil, let stored = searchStore.filterDirectory {
                activeDirectoryFilter = stored
            }
            runSearch()
        }
    }

    private func runSearch() {
        searchStore.searchGlobal(
            query: searchText,
            workspaceId: connection.selectedWorkspace?.id,
            workspaces: connection.workspaces,
            archivedBuddyIds: connection.archivedBuddyIds,
            conversationRows: connection.conversationsStore.rows,
            filterDirectory: activeDirectoryFilter
        )
    }

    // MARK: - Directory Filter Chip

    private func directoryFilterBar(folder: String) -> some View {
        let folderName = (folder as NSString).lastPathComponent
        let displayName = folderName.isEmpty ? folder : folderName
        let isScoped = activeDirectoryFilter != nil

        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: BuddiesTheme.Spacing.sm) {
                filterChip(
                    title: "All folders",
                    icon: "globe",
                    selected: !isScoped
                ) {
                    Haptics.selection()
                    activeDirectoryFilter = nil
                }

                filterChip(
                    title: "In \(displayName)",
                    icon: "folder",
                    selected: isScoped
                ) {
                    Haptics.selection()
                    activeDirectoryFilter = isScoped ? nil : folder
                }
            }
            .padding(.horizontal, BuddiesTheme.Spacing.lg)
            .padding(.vertical, BuddiesTheme.Spacing.xs)
        }
    }

    private func filterChip(
        title: String,
        icon: String,
        selected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.caption2.weight(.semibold))
                Text(title)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(selected ? theme.textOnAccent : theme.textSecondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                selected ? theme.primary : theme.elevSurface2,
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .strokeBorder(selected ? Color.clear : theme.borderSubtle, lineWidth: 0.75)
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Results Content

    @ViewBuilder
    private var resultsArea: some View {
        if trimmedQuery.isEmpty && matchingConversations.isEmpty {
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
        } else if searchStore.needsMoreCharacters {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: BuddiesTheme.Spacing.lg) {
                    HStack(spacing: BuddiesTheme.Spacing.sm) {
                        Image(systemName: "info.circle")
                            .font(.subheadline)
                            .foregroundStyle(theme.primary)
                        Text("Type at least \(SearchStore.minimumQueryLength) characters to search Buddies, channels, posts, and message history.")
                            .font(.subheadline)
                            .foregroundStyle(theme.textSecondary)
                    }
                    .padding(BuddiesTheme.Spacing.md)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(theme.elevSurface2, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                    if !matchingConversations.isEmpty {
                        conversationsSection(title: "Conversations")
                    }
                }
                .padding(.horizontal, BuddiesTheme.Spacing.lg)
                .padding(.top, BuddiesTheme.Spacing.md)
                .padding(.bottom, BuddiesTheme.Spacing.xl)
                .frame(maxWidth: 760)
                .frame(maxWidth: .infinity)
            }
        } else if isLoadingAny && !hasAnyResults {
            VStack(spacing: BuddiesTheme.Spacing.md) {
                ProgressView()
                    .controlSize(.regular)
                    .tint(theme.primary)
                Text("Searching \"\(trimmedQuery)\"…")
                    .font(.subheadline)
                    .foregroundStyle(theme.textSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if !hasAnyResults && searchStore.historyErrorMessage == nil {
            ScrollView {
                EmptyStateView(
                    icon: "doc.text.magnifyingglass",
                    title: "No Results",
                    message: "Nothing matched “\(trimmedQuery)”. Try a shorter keyword or clear the folder filter."
                )
                .padding(.top, BuddiesTheme.Spacing.xl)
                .frame(maxWidth: 760)
                .frame(maxWidth: .infinity)
            }
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: BuddiesTheme.Spacing.lg) {
                    if !matchingBuddies.isEmpty {
                        sectionHeader(title: "Buddies", count: matchingBuddies.count, icon: "person.2")
                        VStack(spacing: 0) {
                            ForEach(matchingBuddies) { hit in
                                Button {
                                    Haptics.impact(.light)
                                    openDestination(.buddy(id: hit.buddy.id))
                                } label: {
                                    BuddyHitCard(hit: hit, query: trimmedQuery)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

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
                                        channelLabel: resolveChannelLabel(for: post.channelId),
                                        authorName: ChannelFeedHelpers.authorName(for: post.author, connection: connection),
                                        authorId: post.author.actorKey
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    if !matchingConversations.isEmpty {
                        conversationsSection(
                            title: trimmedQuery.isEmpty ? "Recent Conversations" : "Conversations"
                        )
                    }

                    if !trimmedQuery.isEmpty {
                        historySection
                    }
                }
                .padding(.horizontal, BuddiesTheme.Spacing.lg)
                .padding(.top, BuddiesTheme.Spacing.sm)
                .padding(.bottom, BuddiesTheme.Spacing.xl)
                .frame(maxWidth: 760)
                .frame(maxWidth: .infinity)
            }
        }
    }

    @ViewBuilder
    private func conversationsSection(title: String) -> some View {
        sectionHeader(title: title, count: matchingConversations.count, icon: "bubble.left.and.bubble.right")
        VStack(spacing: 0) {
            ForEach(matchingConversations) { row in
                Button {
                    Haptics.impact(.light)
                    openDestination(.conversation(id: row.id))
                } label: {
                    ConversationHitCard(row: row, query: trimmedQuery)
                }
                .buttonStyle(.plain)
            }
        }
    }

    @ViewBuilder
    private var historySection: some View {
        if !matchingHistoryGroups.isEmpty || searchStore.isSearchingHistory || searchStore.historyErrorMessage != nil {
            HStack(spacing: 6) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(theme.primary)
                Text("Deep Message History")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(theme.textSecondary)
                    .textCase(.uppercase)
                if !matchingHistoryGroups.isEmpty {
                    Text("\(matchingHistoryGroups.count)")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(theme.textMuted)
                        .monospacedDigit()
                }
                if searchStore.isSearchingHistory {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(theme.primary)
                }
                Spacer()
            }
            .padding(.top, 2)

            if let histError = searchStore.historyErrorMessage {
                InlineErrorCard(message: histError) {
                    runSearch()
                }
            }

            if !matchingHistoryGroups.isEmpty {
                VStack(spacing: 0) {
                    ForEach(matchingHistoryGroups) { group in
                        Button {
                            Haptics.impact(.light)
                            openDestination(.conversation(id: group.conversationId))
                        } label: {
                            HistoryGroupCard(group: group, query: trimmedQuery)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func resolveChannelLabel(for channelId: String) -> String {
        if let label = channelNames[channelId] {
            return label
        }
        if channelId.hasPrefix("tc_") {
            return "task-\(channelId.dropFirst(3).prefix(6))"
        }
        if channelId.hasPrefix("dm_") {
            return "DM"
        }
        return "#channel"
    }

    private var emptyPromptMessage: String {
        guard let workspace = connection.selectedWorkspace else {
            return "Find Buddies, conversations, and message history across your server."
        }
        return "Find Buddies, channels, posts in \(workspace.name), and deep message history."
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

private struct BuddyHitCard: View {
    @Environment(\.buddiesTheme) private var theme
    let hit: BuddySearchHit
    let query: String

    var body: some View {
        HStack(alignment: .top, spacing: BuddiesTheme.Spacing.md) {
            AvatarView(buddy: hit.buddy, size: 34)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(hit.buddy.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(theme.textBright)
                        .lineLimit(1)

                    Text(hit.workspaceName)
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                        .foregroundStyle(theme.primary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(theme.primarySoft, in: Capsule())
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(theme.textMuted)
                }

                if !hit.buddy.role.isEmpty {
                    Text(highlightedExcerpt(hit.buddy.role, query: query, theme: theme, maxLength: 140))
                        .font(.caption)
                        .foregroundStyle(theme.textSecondary)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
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
            HairlineDivider()
        }
        .contentShape(Rectangle())
    }
}

private struct PostHitCard: View {
    @Environment(\.buddiesTheme) private var theme
    let post: Post
    let query: String
    let channelLabel: String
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
                    Text(channelLabel)
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                        .foregroundStyle(theme.primary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(theme.primarySoft, in: Capsule())
                        .lineLimit(1)

                    Text(authorName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(theme.textBright)
                        .lineLimit(1)

                    if post.rootId != nil {
                        Text("Reply")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(theme.textMuted)
                    }

                    Spacer(minLength: 4)

                    RelativeTimestampText(isoString: post.createdAt, style: .compact)
                }

                let plainBody = ChannelFeedHelpers.plainSnippet(from: post.body, maxLength: max(post.body.count, 4000))
                Text(highlightedExcerpt(plainBody, query: query, theme: theme, maxLength: SearchExcerptBuilder.defaultMaxLength))
                    .font(.subheadline)
                    .foregroundStyle(theme.textSecondary)
                    .lineLimit(4)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.vertical, 8)
        .frame(minHeight: 44)
        .overlay(alignment: .bottom) {
            HairlineDivider()
        }
        .contentShape(Rectangle())
    }
}

private struct ConversationHitCard: View {
    @Environment(\.buddiesTheme) private var theme
    let row: ConversationRow
    let query: String

    private var title: String {
        let trimmed = row.label.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        let short = shortenHomePath(row.cwd)
        return short.isEmpty ? String(row.id.prefix(8)) : short
    }

    var body: some View {
        HStack(alignment: .top, spacing: BuddiesTheme.Spacing.md) {
            Image(systemName: "bubble.left.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(theme.ai)
                .frame(width: 32, height: 32)
                .background(theme.aiSoft, in: RoundedRectangle(cornerRadius: 9, style: .continuous))

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(shortenHomePath(row.cwd).isEmpty ? String(row.id.prefix(8)) : shortenHomePath(row.cwd))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(theme.textMuted)
                        .lineLimit(1)

                    if row.run == .running || row.run == .streaming {
                        Circle()
                            .fill(theme.success)
                            .frame(width: 6, height: 6)
                    } else if row.run == .queued {
                        Circle()
                            .fill(theme.queue)
                            .frame(width: 6, height: 6)
                    }

                    Spacer(minLength: 4)

                    Text("\(row.messageCount) msg")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(theme.textMuted)

                    RelativeTimestampText(epochMillis: row.activityAt, style: .compact)
                }

                Text(highlightedExcerpt(title, query: query, theme: theme, maxLength: 160))
                    .font(.subheadline)
                    .foregroundStyle(theme.textPrimary)
                    .lineLimit(2)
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

private struct HistoryGroupCard: View {
    @Environment(\.buddiesTheme) private var theme
    let group: SearchHistoryGroup
    let query: String

    private static let hitsPerGroup = 3

    private var title: String {
        let short = shortenHomePath(group.workingDirectory)
        return short.isEmpty ? String(group.conversationId.prefix(8)) : short
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("Chat")
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .foregroundStyle(theme.ai)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(theme.aiSoft, in: Capsule())

                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(theme.textBright)
                    .lineLimit(1)

                Spacer(minLength: 4)

                Text("\(group.hits.count) hit\(group.hits.count == 1 ? "" : "s")")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(theme.textMuted)

                if let latest = group.latestDate {
                    RelativeTimestampText(date: latest, style: .compact)
                }
            }

            ForEach(group.hits.prefix(Self.hitsPerGroup)) { hit in
                HStack(alignment: .top, spacing: 6) {
                    Text(hit.role)
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(hit.role == "user" ? theme.user : theme.ai)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(
                            hit.role == "user" ? theme.userSoft : theme.aiSoft,
                            in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                        )

                    Text(highlightedExcerpt(hit.snippet, query: query, theme: theme, maxLength: SearchExcerptBuilder.defaultMaxLength))
                        .font(.caption)
                        .foregroundStyle(theme.textSecondary)
                        .lineLimit(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(.vertical, 10)
        .frame(minHeight: 44)
        .overlay(alignment: .bottom) {
            Rectangle().fill(theme.borderSubtle).frame(height: 0.5)
        }
        .contentShape(Rectangle())
    }
}

// MARK: - Highlight & Path Helpers

private func highlightedExcerpt(
    _ text: String,
    query: String,
    theme: ResolvedTheme,
    maxLength: Int
) -> AttributedString {
    let excerpt = SearchExcerptBuilder.build(text: text, query: query, maxLength: maxLength)
    var attributed = AttributedString(excerpt.text)

    for range in excerpt.highlightRanges {
        guard let attrRange = Range(range, in: attributed) else { continue }
        attributed[attrRange].foregroundColor = theme.textBright
        attributed[attrRange].backgroundColor = theme.primarySoft
        attributed[attrRange].inlinePresentationIntent = .stronglyEmphasized
    }
    return attributed
}

private func shortenHomePath(_ path: String) -> String {
    let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "" }
    #if os(macOS)
    let home = NSHomeDirectory()
    if trimmed.hasPrefix(home) {
        return "~" + trimmed.dropFirst(home.count)
    }
    #endif
    let parts = trimmed.split(separator: "/")
    if parts.count >= 2, parts[0] == "Users" {
        return "~/" + parts.dropFirst(2).joined(separator: "/")
    }
    return trimmed
}
