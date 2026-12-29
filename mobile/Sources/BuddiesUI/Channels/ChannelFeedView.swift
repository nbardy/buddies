import BuddiesCore
import BuddiesVoice
import BuddiesWire
import SwiftUI

// MARK: - Channel Feed View

/// Scrollable feed for a single Buddy channel with live responding indicators,
/// bottom-following pagination, `@mention` composer, attachments, dictation,
/// inline editing, image lightbox, and Kokoro read-aloud.
public struct ChannelFeedView: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.scenePhase) private var scenePhase

    public let channel: Channel
    public let workspaceId: String
    public let connection: AppConnectionStore
    public let voice: VoiceCoordinator
    public let onOpenThread: (Post) -> Void

    private static let topAnchorID = "channel-feed-top"
    private static let bottomAnchorID = "channel-feed-bottom"

    @State private var draftText = ""
    @State private var attachments: [MediaAttachmentUpload] = []
    @State private var mentionPicks: [String: ConversationConfig] = [:]
    @State private var isSending = false
    @State private var composerError: String?

    @State private var editingPost: Post?
    @State private var lightboxItem: ImageLightboxItem?

    @State private var isNearBottom = true
    @State private var hasPerformedInitialScroll = false
    @State private var lastObservedPostId: String?
    @State private var lastMarkedReadPostId: String?
    @State private var visibleEnd: String?
    @State private var markingPostId: String?
    @State private var unreadBelowCount = 0

    public init(
        channel: Channel,
        workspaceId: String,
        connection: AppConnectionStore,
        voice: VoiceCoordinator,
        onOpenThread: @escaping (Post) -> Void
    ) {
        self.channel = channel
        self.workspaceId = workspaceId
        self.connection = connection
        self.voice = voice
        self.onOpenThread = onOpenThread
    }

    private var channelsStore: ChannelsStore {
        connection.channelsStore
    }

    private var posts: [Post] {
        channelsStore.posts(for: channel.id)
    }

    private var threadStats: [String: ThreadStat] {
        channelsStore.threadStats(for: channel.id)
    }

    private var channelResponses: [ChannelResponse] {
        channelsStore.channelResponses(for: channel.id)
    }

    private var responsesByRoot: [String: [ChannelResponse]] {
        ChannelRespondingFormatter.groupByRoot(channelResponses)
    }

    private var unmatchedResponses: [ChannelResponse] {
        let visibleRootIds = Set(posts.map(\.id))
        return channelResponses.filter { !visibleRootIds.contains($0.threadRootId) }
    }

    private var isLoading: Bool {
        channelsStore.isLoadingChannel(channel.id)
    }

    private var hasMoreOlder: Bool {
        channelsStore.hasMorePosts(for: channel.id)
    }

    private var workspaceBuddies: [Buddy] {
        ChannelFeedHelpers.activeBuddies(in: workspaceId, connection: connection)
    }

    private var channelTitle: String {
        ChannelFeedHelpers.channelDisplayTitle(for: channel, connection: connection)
    }

    private var channelComposerName: String {
        ChannelFeedHelpers.composerChannelName(for: channel, connection: connection)
    }

    private var channelSubtitle: String? {
        ChannelFeedHelpers.channelSubtitle(for: channel)
    }

    private var latestSpeakablePost: Post? {
        posts.last { !$0.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private var isSpeakingLatestPost: Bool {
        guard let latest = latestSpeakablePost else { return false }
        return voice.isSpeaking && voice.currentItem?.sourceId == latest.id
    }

    public var body: some View {
        screen.presentsBuddiesDestinations(connection: connection, voice: voice)
    }

    @ViewBuilder
    private var screen: some View {
        ScrollViewReader { proxy in
            ZStack(alignment: .bottom) {
                feedScrollView(proxy: proxy)

                if !isNearBottom && unreadBelowCount > 0 {
                    Button {
                        Haptics.impact(.light)
                        scrollToBottom(proxy: proxy, animated: true)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.down")
                                .font(.caption.weight(.bold))
                            Text(unreadBelowCount == 1 ? "1 new message" : "\(unreadBelowCount) new messages")
                                .font(.caption.weight(.semibold))
                        }
                        .foregroundStyle(theme.textOnAccent)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(theme.primary, in: Capsule())
                        .shadow(color: Color.black.opacity(theme.keyShadowOpacity), radius: 8, x: 0, y: 3)
                    }
                    .buttonStyle(.plain)
                    .padding(.bottom, BuddiesTheme.Spacing.md)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .buddiesPane(.center)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                bottomChrome
            }
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Button {
                        Haptics.impact(.light)
                        withAnimation(.easeInOut(duration: 0.25)) {
                            proxy.scrollTo(Self.topAnchorID, anchor: .top)
                        }
                    } label: {
                        VStack(spacing: 1) {
                            Text(channelTitle)
                                .font(BuddiesTheme.headlineFont)
                                .foregroundStyle(theme.textBright)
                                .lineLimit(1)

                            if let subtitle = channelSubtitle {
                                Text(subtitle)
                                    .font(.caption2)
                                    .foregroundStyle(theme.textSecondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Scrolls to top of channel")
                }

                ToolbarItem(placement: .buddiesTrailing) {
                    Button {
                        toggleSpeakLatestPost()
                    } label: {
                        Image(systemName: isSpeakingLatestPost ? "stop.circle.fill" : "speaker.wave.2")
                            .foregroundStyle(isSpeakingLatestPost ? theme.primary : theme.textSecondary)
                    }
                    .disabled(latestSpeakablePost == nil && !isSpeakingLatestPost)
                    .accessibilityLabel(isSpeakingLatestPost ? "Stop reading" : "Read latest post aloud")
                }
            }
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .task(id: channel.id) {
                await loadInitial(proxy: proxy)
            }
            .onChange(of: posts.last?.id) { oldId, newId in
                handleLatestPostChange(oldId: oldId, newId: newId, proxy: proxy)
            }
            .refreshable {
                await refreshChannel()
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    Task { await refreshChannel() }
                    markVisibleLatest()
                }
            }
            .onChange(of: connection.connectionState) { _, state in
                if state == .connected && scenePhase == .active {
                    Task { await refreshChannel() }
                }
            }
            .onDisappear { visibleEnd = nil }
            .sheet(item: $editingPost) { post in
                ChannelFeedEditPostSheet(post: post) { updatedBody in
                    try await channelsStore.editPost(
                        postId: post.id,
                        channelId: post.channelId,
                        body: updatedBody,
                        baseRevision: post.editRevision ?? 1
                    )
                }
            }
            .sheet(item: $lightboxItem) { item in
                ImageLightboxSheet(item: item)
            }
            .animation(.easeInOut(duration: 0.2), value: unreadBelowCount)
        }
    }

    // MARK: - Feed Content

    private func feedScrollView(proxy: ScrollViewProxy) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                Color.clear
                    .frame(height: 1)
                    .id(Self.topAnchorID)

                if hasMoreOlder && !posts.isEmpty {
                    LoadOlderButton(title: "Load older messages", isLoading: isLoading) {
                        let anchorId = posts.first?.id
                        Task {
                            await channelsStore.loadOlderPosts(channelId: channel.id)
                            if let anchorId {
                                proxy.scrollTo(anchorId, anchor: .top)
                            }
                        }
                    }
                }

                if !posts.isEmpty, let error = channelsStore.channelRefreshError(for: channel.id) {
                    InlineErrorCard(message: "Posts could not refresh: \(error)", retryTitle: "Retry") {
                        Task { await refreshChannel() }
                    }
                    .padding(.horizontal, BuddiesTheme.Spacing.md)
                    .padding(.top, BuddiesTheme.Spacing.sm)
                }

                if posts.isEmpty && isLoading {
                    FeedSkeletonView(count: 6)
                } else if posts.isEmpty, let error = channelsStore.channelRefreshError(for: channel.id) ?? channelsStore.lastError {
                    InlineErrorCard(message: error) {
                        Task { await refreshChannel() }
                    }
                    .padding(BuddiesTheme.Spacing.lg)
                } else if posts.isEmpty {
                    EmptyStateView(
                        icon: "bubble.left.and.bubble.right",
                        title: "No messages in \(channelTitle)",
                        message: channelSubtitle ?? "Start a conversation or @mention a Buddy to get things moving."
                    )
                    .padding(.vertical, BuddiesTheme.Spacing.xl * 2)
                } else {
                    ForEach(Array(posts.enumerated()), id: \.element.id) { index, post in
                        let previous = index > 0 ? posts[index - 1] : nil
                        let needsDayDivider = ChannelFeedHelpers.shouldShowDaySeparator(
                            previous: previous,
                            current: post
                        )
                        let isContinuation = !needsDayDivider && ChannelFeedHelpers.isContinuation(
                            previous: previous,
                            current: post
                        )

                        if needsDayDivider, let date = post.createdDate {
                            DaySeparatorView(date: date)
                        }

                        ChannelFeedHelpers.postRow(
                            for: post,
                            workspaceId: workspaceId,
                            connection: connection,
                            voice: voice,
                            isContinuation: isContinuation,
                            threadStat: threadStats[post.id],
                            isInThread: false,
                            onReply: { onOpenThread(post) },
                            onOpenThread: { onOpenThread(post) },
                            onEdit: { editingPost = post },
                            onOpenImage: { lightboxItem = ImageLightboxItem(url: $0, alt: $1) }
                        )

                        // Per-root responding status inline beneath the root (and "Open thread" when
                        // the root has 0 replies yet), matching web ChannelRows ThreadSummary.
                        if let rootResponses = responsesByRoot[post.id], !rootResponses.isEmpty {
                            ChannelFeedThreadRespondingRow(
                                responses: rootResponses,
                                showOpenThread: (threadStats[post.id]?.replies ?? 0) == 0,
                                connection: connection,
                                onOpenThread: { onOpenThread(post) }
                            )
                        }
                    }
                }

                // Tie read-mark visibility to the newest post so scrolled-up history or background
                // loads never advance the channel's read cursor (matching ThreadView.markVisibleReply).
                if let last = posts.last {
                    Color.clear
                        .frame(height: 12)
                        .onScrollVisibilityChange(threshold: 0.1) { visible in
                            if visible {
                                visibleEnd = last.id
                                markVisibleLatest()
                            } else if visibleEnd == last.id {
                                visibleEnd = nil
                            }
                        }
                        .id("end-\(last.id)")
                }
                Color.clear
                    .frame(height: 1)
                    .id(Self.bottomAnchorID)
            }
            .frame(maxWidth: 820, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .onScrollGeometryChange(for: Bool.self) { geo in
            let distanceFromBottom = geo.contentSize.height - (geo.contentOffset.y + geo.containerSize.height)
            return distanceFromBottom < 120
        } action: { _, nearBottom in
            isNearBottom = nearBottom
            if nearBottom {
                unreadBelowCount = 0
            }
        }
    }

    private var bottomChrome: some View {
        VStack(spacing: 0) {
            ComposerErrorBanner(message: $composerError, paneTier: .center)

            if !unmatchedResponses.isEmpty {
                ChannelFeedRespondingStrip(
                    responses: unmatchedResponses,
                    connection: connection,
                    paneTier: .center
                )
            }

            NativeComposerBar(
                text: $draftText,
                mode: .channel(channelName: channelComposerName),
                buddies: workspaceBuddies,
                voice: voice,
                attachments: $attachments,
                isSending: isSending,
                onSend: sendMessage,
                onAttachmentError: { composerError = $0 },
                mentionPicks: $mentionPicks,
                catalog: connection.providerCatalog,
                draftKey: ComposerDraftStore.channelDraftId(channelId: channel.id),
                readOnly: ComposerReadOnlyReason.forChannel(channel)
            )
        }
    }

    // MARK: - Actions & Lifecycle

    private func loadInitial(proxy: ScrollViewProxy) async {
        hasPerformedInitialScroll = false
        lastObservedPostId = nil
        lastMarkedReadPostId = nil
        visibleEnd = nil
        markingPostId = nil
        unreadBelowCount = 0
        isNearBottom = true
        composerError = nil

        async let postsTask: Void = channelsStore.loadChannelPosts(channelId: channel.id, refresh: true)
        async let respondingTask: Void = channelsStore.loadResponding(channelId: channel.id)
        _ = await (postsTask, respondingTask)

        guard !Task.isCancelled else { return }

        if !posts.isEmpty {
            scrollToBottom(proxy: proxy, animated: false)
            lastObservedPostId = posts.last?.id
        }
        hasPerformedInitialScroll = true
        markVisibleLatest()
    }

    private func refreshChannel() async {
        async let postsTask: Void = channelsStore.loadChannelPosts(channelId: channel.id, refresh: true)
        async let respondingTask: Void = channelsStore.loadResponding(channelId: channel.id)
        _ = await (postsTask, respondingTask)
        markVisibleLatest()
    }

    private func handleLatestPostChange(oldId: String?, newId: String?, proxy: ScrollViewProxy) {
        guard let newId, newId != oldId else { return }

        if !hasPerformedInitialScroll {
            scrollToBottom(proxy: proxy, animated: false)
            hasPerformedInitialScroll = true
            lastObservedPostId = newId
            return
        }

        let previousObserved = lastObservedPostId
        lastObservedPostId = newId
        guard newId != previousObserved else { return }

        let newestIsOwner = posts.last?.author.isOwner ?? false
        if isNearBottom || newestIsOwner {
            scrollToBottom(proxy: proxy, animated: true)
        } else {
            unreadBelowCount += 1
        }
    }

    private func scrollToBottom(proxy: ScrollViewProxy, animated: Bool) {
        unreadBelowCount = 0
        isNearBottom = true
        if animated {
            withAnimation(.easeOut(duration: 0.22)) {
                proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
            }
        } else {
            proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
        }
    }

    private func markVisibleLatest() {
        guard scenePhase == .active,
              let targetId = visibleEnd,
              targetId == posts.last?.id,
              targetId != lastMarkedReadPostId,
              markingPostId == nil else { return }
        markingPostId = targetId
        Task {
            let saved = await channelsStore.markChannelRead(channelId: channel.id, postId: targetId)
            markingPostId = nil
            if saved {
                lastMarkedReadPostId = targetId
                await connection.refreshUnread()
            }
            if visibleEnd != targetId { markVisibleLatest() }
        }
    }

    private func sendMessage() {
        let staged = attachments
        guard !isSending else { return }
        let prepared: PostSubmission.Prepared
        switch PostSubmission.prepare(
            rawText: draftText,
            hasAttachments: !staged.isEmpty,
            buddies: workspaceBuddies,
            mentionPicks: mentionPicks
        ) {
        case .empty:
            return
        case .foreignMention(let message):
            composerError = message
            return
        case .ready(let ready):
            prepared = ready
        }
        let draftKey = ComposerDraftStore.channelDraftId(channelId: channel.id)

        isSending = true
        composerError = nil

        Task {
            do {
                let created = try await channelsStore.sendPost(
                    channelId: channel.id,
                    body: prepared.body,
                    replyToId: nil,
                    kind: .inform,
                    attachments: staged,
                    mentionConfigs: prepared.mentionConfigs
                )
                draftText = ""
                // Only what was sent: an image pasted while sending stays staged.
                let sent = Set(staged.map(\.id))
                attachments.removeAll { sent.contains($0.id) }
                mentionPicks = [:]
                ComposerDraftStore.shared.clear(for: draftKey)
                lastMarkedReadPostId = created.id
                let saved = await channelsStore.markChannelRead(channelId: channel.id, postId: created.id)
                if saved {
                    await connection.refreshUnread()
                }
                // Mentioning a Buddy opens the thread its reply (or why not) will land in.
                if !MentionParser.mentionedIds(in: created.body).isEmpty {
                    onOpenThread(created)
                }
            } catch {
                composerError = error.localizedDescription
            }
            isSending = false
        }
    }

    private func toggleSpeakLatestPost() {
        if isSpeakingLatestPost {
            voice.stopSpeaking()
            return
        }
        guard let post = latestSpeakablePost else { return }
        let authorName = ChannelFeedHelpers.authorName(for: post.author, connection: connection)
        voice.speak(text: post.body, sourceId: post.id, authorName: authorName)
    }
}

// MARK: - Shared Internal Helpers (Channels)

@MainActor
enum ChannelFeedHelpers {
    static func activeBuddies(in workspaceId: String, connection: AppConnectionStore) -> [Buddy] {
        guard let roster = connection.workspace(for: workspaceId) else { return [] }
        return roster.buddies.filter { buddy in
            !buddy.isArchived && !connection.archivedBuddyIds.contains(buddy.id)
        }
    }

    static func publicChannels(in workspaceId: String, connection: AppConnectionStore) -> [Channel] {
        connection.channelsStore.channels(for: workspaceId).filter { channel in
            guard channel.archivedAt == nil else { return false }
            if case .public = channel.kind { return true }
            return false
        }
    }

    static func publicChannelInfo(_ channel: Channel) -> (name: String, purpose: String) {
        if case let .public(name, purpose) = channel.kind {
            return (name, purpose)
        }
        return (channel.id, "")
    }

    static func unreadThreadChannelIds(in workspaceId: String, connection: AppConnectionStore) -> Set<String> {
        Set(connection.channelsStore.followedThreads(in: [.project(workspaceId)]).compactMap { thread in
            if case .unread = thread.tail { return thread.channel.id }
            return nil
        })
    }

    static func taskCountByBuddyId(in workspace: WorkspaceRoster?) -> [String: TaskCount] {
        guard let workspace else { return [:] }
        var map: [String: TaskCount] = [:]
        map.reserveCapacity(workspace.taskCounts.count)
        for count in workspace.taskCounts {
            map[count.buddyId] = count
        }
        return map
    }

    static func allBuddyNames(connection: AppConnectionStore) -> [String: String] {
        var names: [String: String] = [:]
        for workspace in connection.workspaces {
            for buddy in workspace.buddies { names[buddy.id] = buddy.name }
        }
        return names
    }

    /// Standard `PostRowView` factory shared by ChannelFeedView, ThreadView, and TaskDetailView.
    static func postRow(
        for post: Post,
        workspaceId: String,
        connection: AppConnectionStore,
        voice: VoiceCoordinator,
        isContinuation: Bool = false,
        threadStat: ThreadStat? = nil,
        isInThread: Bool,
        onReply: (() -> Void)? = nil,
        onOpenThread: (() -> Void)? = nil,
        onAfterReact: (() async -> Void)? = nil,
        onEdit: @escaping () -> Void,
        onOpenImage: @escaping (_ url: URL, _ alt: String) -> Void
    ) -> some View {
        let authorName = authorName(for: post.author, connection: connection)
        let authorBuddy = post.author.buddyId.flatMap { connection.buddy(for: $0) }
        let isSpeaking = voice.isSpeaking && voice.currentItem?.sourceId == post.id

        return PostRowView(
            post: post,
            authorName: authorName,
            authorBuddy: authorBuddy,
            isOwner: post.author.isOwner,
            isContinuation: isContinuation,
            threadStat: threadStat,
            isInThread: isInThread,
            host: PostRowHost(workspaceId: workspaceId, connection: connection),
            resolveMediaURL: { connection.mediaURL(for: $0) },
            isSpeaking: isSpeaking,
            onReply: onReply,
            onOpenThread: onOpenThread,
            onReact: { emoji, currentlyActive in
                Task {
                    await connection.channelsStore.toggleReaction(
                        postId: post.id,
                        channelId: post.channelId,
                        emoji: emoji,
                        currentlyActive: currentlyActive
                    )
                    await onAfterReact?()
                }
            },
            onSpeak: {
                toggleSpeak(post: post, authorName: authorName, voice: voice)
            },
            onRetry: {
                Task {
                    await connection.channelsStore.retryReply(postId: post.id, channelId: post.channelId)
                }
            },
            onEdit: post.author.isOwner ? onEdit : nil,
            onOpenImage: onOpenImage
        )
        .id(post.id)
    }

    static func authorName(for actor: Actor, connection: AppConnectionStore) -> String {
        switch actor {
        case .owner:
            return "You"
        case .buddy(let id):
            return connection.buddy(for: id)?.name ?? id
        case .system:
            return "System"
        case .unknown(let raw):
            return raw
        }
    }

    static func channelDisplayTitle(for channel: Channel, connection: AppConnectionStore) -> String {
        switch channel.kind {
        case .public(let name, _):
            return "#\(name)"
        case .direct(let members):
            if let buddyId = members.first(where: { !$0.isOwner })?.buddyId,
               let buddy = connection.buddy(for: buddyId) {
                return buddy.name
            }
            return "Direct Message"
        case .task(let taskId):
            return "Task \(taskId.prefix(6))"
        case .unknown(let raw):
            return "#\(raw)"
        }
    }

    static func composerChannelName(for channel: Channel, connection: AppConnectionStore) -> String {
        switch channel.kind {
        case .public(let name, _):
            return name
        case .direct(let members):
            if let buddyId = members.first(where: { !$0.isOwner })?.buddyId,
               let buddy = connection.buddy(for: buddyId) {
                return buddy.name
            }
            return "direct"
        case .task(let taskId):
            return "task-\(taskId.prefix(6))"
        case .unknown(let raw):
            return raw
        }
    }

    static func channelBadgeLabel(for channel: Channel, connection: AppConnectionStore) -> String {
        switch channel.kind {
        case .public(let name, _):
            return "#\(name)"
        case .direct(let members):
            if let buddyId = members.first(where: { !$0.isOwner })?.buddyId,
               let buddy = connection.buddy(for: buddyId) {
                return buddy.name
            }
            return "DM"
        case .task(let taskId):
            return "task-\(taskId.prefix(6))"
        case .unknown(let raw):
            return "#\(raw)"
        }
    }

    static func channelSubtitle(for channel: Channel) -> String? {
        switch channel.kind {
        case .public(_, let purpose):
            let trimmed = purpose.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        case .direct:
            return "Direct message"
        case .task, .unknown:
            return nil
        }
    }

    static func toggleSpeak(post: Post, authorName: String, voice: VoiceCoordinator) {
        if voice.isSpeaking && voice.currentItem?.sourceId == post.id {
            voice.stopSpeaking()
        } else {
            voice.speak(text: post.body, sourceId: post.id, authorName: authorName)
        }
    }

    static func shouldShowDaySeparator(previous: Post?, current: Post) -> Bool {
        guard let currentDate = current.createdDate else { return false }
        guard let prevDate = previous?.createdDate else { return true }
        return !Calendar.current.isDate(prevDate, inSameDayAs: currentDate)
    }

    static func isContinuation(previous: Post?, current: Post) -> Bool {
        PostGrouping.isContinuation(previous: previous, current: current)
    }

    static func plainSnippet(from markdown: String, maxLength: Int = 140, topic: Bool = false) -> String {
        // Parse before clipping: a single [@Name](buddy:UUID) used to fill both subject lines.
        // Guard: threadPreviewAndUnreadCounts.
        let withoutAddressees = topic ? markdown.replacingOccurrences(
            of: #"^(?:\s*\[@[^\]]+\]\(buddy:[^)]+\)[,:]?\s*)+"#, with: "", options: .regularExpression
        ) : markdown
        let cleaned = (withoutAddressees.isEmpty ? markdown : withoutAddressees)
            .replacingOccurrences(of: #"(?m)^\s*#{1,6}\s+"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"!\[([^\]]*)\]\([^\n]*?\)"#, with: " $1 ", options: .regularExpression)
        let plain = String(MarkdownBlockParser.renderInline(cleaned).characters)
            .replacingOccurrences(of: "**", with: "")
        // The gallery URL took 25 characters before "Icon dataset". Keep shortened links
        // when there is no other title. Guard: threadTopicPrefersTextAfterLinks.
        var topicStart: Int?
        let words = plain.split(whereSeparator: \.isWhitespace).enumerated().map { index, word -> String in
            guard word.hasPrefix("https://") || word.hasPrefix("http://"),
                  let url = URL(string: String(word)), let host = url.host else {
                if topic && topicStart == nil && (index == 0 || !word.allSatisfy(\.isPunctuation)) {
                    topicStart = index
                }
                return String(word)
            }
            let domain = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
            let path = url.path
            return domain + (path.count > 40 ? "/…" + String(path.suffix(24)) : path)
        }
        let collapsed = words.dropFirst(topicStart ?? 0).joined(separator: " ")
        if collapsed.isEmpty { return markdown.contains("![") ? "Image" : "Attachment" }
        guard collapsed.count > maxLength else { return collapsed }
        let idx = collapsed.index(collapsed.startIndex, offsetBy: maxLength)
        return "\(collapsed[..<idx].trimmingCharacters(in: .whitespaces))…"
    }
}

// MARK: - Live Responding Formatting & Indicator Views

/// Formatted responding status and optional silence notice matching
/// `client/src/components/buddies/channel-data.ts` (`respondingText`).
public struct ChannelRespondingNote: Sendable, Equatable {
    public struct SilenceNotice: Sendable, Equatable {
        public let text: String
        public let conversationId: String?

        public init(text: String, conversationId: String?) {
            self.text = text
            self.conversationId = conversationId
        }
    }

    public let text: String
    public let hasRunning: Bool
    public let silence: SilenceNotice?

    public init(text: String, hasRunning: Bool, silence: SilenceNotice? = nil) {
        self.text = text
        self.hasRunning = hasRunning
        self.silence = silence
    }
}

public enum ChannelRespondingFormatter {
    public static func reachVerb(_ reach: LiveReach) -> String {
        switch reach {
        case .buddyToolOnly(let harness):
            return "on \(harness): reads new messages at its next Buddy tool call or after this turn…"
        case .modelPick:
            return "answering on your picked model after this turn…"
        case .turnNotLive:
            return "answering after its current turn ends…"
        case .unknown:
            return "answering after its current turn ends…"
        }
    }

    public static func waitingVerb(_ waiting: RunWaiting, reach: LiveReach?) -> String {
        switch waiting {
        case .conversationBusy:
            return reach.map(reachVerb) ?? "answering after its current turn ends…"
        case .poolFull(let active, let max):
            return "queued at the run limit (\(active)/\(max))…"
        case .notBefore:
            return "waiting for its scheduled time…"
        case .taskPaused:
            return "waiting for the Task to resume…"
        case .buddyArchived:
            return "waiting while archived…"
        case .unknown:
            return "queued…"
        }
    }

    public static func verb(for response: ChannelResponse) -> String {
        switch response.state {
        case .replying:
            return "replying…"
        case .queued, .unknown:
            return response.waiting.map { waitingVerb($0, reach: response.reach) } ?? "queued…"
        }
    }

    public static func silenceText(for silence: ChannelResponse.Silence) -> String {
        if let waitingOn = silence.waitingOn?.trimmingCharacters(in: .whitespacesAndNewlines),
           !waitingOn.isEmpty {
            return "no output for \(silence.minutes) min — waiting on `\(waitingOn)`"
        }
        return "no output for \(silence.minutes) min"
    }

    public static func joinNames(_ names: [String]) -> String {
        switch names.count {
        case 0: return ""
        case 1: return names[0]
        case 2: return "\(names[0]) and \(names[1])"
        default: return "\(names.dropLast().joined(separator: ", ")) and \(names[names.count - 1])"
        }
    }

    /// Groups deliveries by `(verb, buddyId)` — never ORing `running` across a Buddy's rows —
    /// so 1 running + 1 queued reads `"UI Engineer is replying… · UI Engineer is queued…"`,
    /// never `"UI Engineer ×2 is responding"`.
    public static func note(
        for responses: [ChannelResponse],
        buddyName: (String) -> String
    ) -> ChannelRespondingNote? {
        guard !responses.isEmpty else { return nil }

        var verbOrder: [String] = []
        var countsByVerb: [String: (order: [String], counts: [String: Int])] = [:]
        var hasRunning = false
        var longestSilence: ChannelResponse.Silence?

        for response in responses {
            if response.state == .replying {
                hasRunning = true
            }
            if let silence = response.silence {
                if longestSilence == nil || silence.minutes >= (longestSilence?.minutes ?? 0) {
                    longestSilence = silence
                }
            }

            let v = verb(for: response)
            if countsByVerb[v] == nil {
                verbOrder.append(v)
                countsByVerb[v] = (order: [], counts: [:])
            }
            var group = countsByVerb[v]!
            if group.counts[response.buddyId] == nil {
                group.order.append(response.buddyId)
            }
            group.counts[response.buddyId, default: 0] += 1
            countsByVerb[v] = group
        }

        let lines = verbOrder.compactMap { v -> String? in
            guard let group = countsByVerb[v], !group.order.isEmpty else { return nil }
            let named = group.order.map { buddyId -> String in
                let name = buddyName(buddyId)
                let count = group.counts[buddyId] ?? 1
                return count == 1 ? name : "\(name) (\(count) posts)"
            }
            let agreement = group.order.count == 1 ? "is" : "are"
            return "\(joinNames(named)) \(agreement) \(v)"
        }

        let silenceNotice = longestSilence.map { silence in
            ChannelRespondingNote.SilenceNotice(
                text: silenceText(for: silence),
                conversationId: silence.conversationId.flatMap { $0.isEmpty ? nil : $0 }
            )
        }

        return ChannelRespondingNote(
            text: lines.joined(separator: " · "),
            hasRunning: hasRunning,
            silence: silenceNotice
        )
    }

    public static func groupByRoot(_ responses: [ChannelResponse]) -> [String: [ChannelResponse]] {
        Dictionary(grouping: responses, by: \.threadRootId)
    }
}

struct ChannelFeedSilenceLink: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.openDestination) private var openDestination

    let silence: ChannelRespondingNote.SilenceNotice

    var body: some View {
        if let conversationId = silence.conversationId {
            Button {
                Haptics.selection()
                openDestination(.conversation(id: conversationId))
            } label: {
                Text("· \(silence.text)")
                    .font(BuddiesTheme.captionFont.italic())
                    .foregroundStyle(theme.warningBright)
                    .underline()
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.leading)
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens the stalled conversation")
        } else {
            Text("· \(silence.text)")
                .font(BuddiesTheme.captionFont.italic())
                .foregroundStyle(theme.warningBright)
                .fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.leading)
        }
    }
}

/// Inline per-root responding status beneath a channel post, plus an "Open thread" button when
/// the root has no replies yet (matching web `ChannelRows.tsx` `ThreadSummary`).
struct ChannelFeedThreadRespondingRow: View {
    @Environment(\.buddiesTheme) private var theme

    let responses: [ChannelResponse]
    let showOpenThread: Bool
    let connection: AppConnectionStore
    let onOpenThread: () -> Void

    var body: some View {
        if let note = ChannelRespondingFormatter.note(
            for: responses,
            buddyName: { connection.buddy(for: $0)?.name ?? $0 }
        ) {
            let indicatorTint = note.hasRunning
                ? (note.silence != nil ? theme.warningBright : theme.primary)
                : theme.warning

            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if showOpenThread {
                        Button {
                            Haptics.selection()
                            onOpenThread()
                        } label: {
                            Text("Open thread")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(theme.user)
                        }
                        .buttonStyle(.plain)
                    }

                    HStack(spacing: 6) {
                        TypingDotsView(size: .sm, tint: indicatorTint)
                        Text(note.text)
                            .font(BuddiesTheme.captionFont.italic())
                            .foregroundStyle(note.hasRunning ? theme.textSecondary : theme.textMuted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                if let silence = note.silence {
                    ChannelFeedSilenceLink(silence: silence)
                }
            }
            // Align with MessageRowView message column (16px horizontal padding + 36px avatar + 12px gap).
            .padding(.leading, MessageRowMetrics.contentLeadingInset)
            .padding(.trailing, 16)
            .padding(.bottom, 6)
            .accessibilityElement(children: .combine)
        }
    }
}

struct ChannelFeedRespondingStrip: View {
    @Environment(\.buddiesTheme) private var theme

    let responses: [ChannelResponse]
    let connection: AppConnectionStore
    var paneTier: BuddiesPaneTier = .center

    private struct AvatarEntry: Identifiable {
        let id: String
        let name: String
        let isRunning: Bool
    }

    private var avatars: [AvatarEntry] {
        var order: [String] = []
        var runningIds: Set<String> = []
        for response in responses {
            if !order.contains(response.buddyId) {
                order.append(response.buddyId)
            }
            if response.state == .replying {
                runningIds.insert(response.buddyId)
            }
        }
        return order.map { buddyId in
            AvatarEntry(
                id: buddyId,
                name: connection.buddy(for: buddyId)?.name ?? buddyId,
                isRunning: runningIds.contains(buddyId)
            )
        }
    }

    var body: some View {
        if let note = ChannelRespondingFormatter.note(
            for: responses,
            buddyName: { connection.buddy(for: $0)?.name ?? $0 }
        ) {
            let indicatorTint = note.hasRunning
                ? (note.silence != nil ? theme.warningBright : theme.primary)
                : theme.warning
            let baseColor = theme.paneColor(for: paneTier)

            HStack(alignment: .top, spacing: BuddiesTheme.Spacing.sm) {
                HStack(spacing: -5) {
                    ForEach(avatars.prefix(3)) { item in
                        AvatarView(
                            id: item.id,
                            name: item.name,
                            size: 18,
                            shape: .squircle,
                            status: nil,
                            isActive: item.isRunning && note.silence == nil
                        )
                        .shadow(
                            color: (item.isRunning && note.silence == nil) ? theme.primary.opacity(0.45) : .clear,
                            radius: (item.isRunning && note.silence == nil) ? 4 : 0,
                            x: 0,
                            y: 0
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .strokeBorder(baseColor, lineWidth: 1.4)
                        }
                    }
                }
                .padding(.top, 1)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(note.text)
                            .font(BuddiesTheme.captionFont.italic())
                            .foregroundStyle(note.hasRunning ? theme.textSecondary : theme.textMuted)
                            .fixedSize(horizontal: false, vertical: true)

                        TypingDotsView(size: .sm, tint: indicatorTint)
                    }

                    if let silence = note.silence {
                        ChannelFeedSilenceLink(silence: silence)
                    }
                }

                Spacer(minLength: 0)
            }
            .padding(.horizontal, BuddiesTheme.Spacing.lg)
            .padding(.vertical, 7)
            .frame(maxWidth: 820, alignment: .leading)
            .frame(maxWidth: .infinity)
            .background(theme.elevSurface1.opacity(theme.isLight ? 0.92 : 0.96))
            .overlay(alignment: .top) {
                HairlineDivider()
            }
            .transition(.opacity.combined(with: .move(edge: .bottom)))
        }
    }
}

// MARK: - Edit Post Sheet

struct ChannelFeedEditPostSheet: View {
    let post: Post
    let onSave: (String) async throws -> Post

    @Environment(\.buddiesTheme) private var theme
    @Environment(\.dismiss) private var dismiss
    @FocusState private var isEditorFocused: Bool
    @State private var draftBody: String
    @State private var isSaving = false
    @State private var errorMessage: String?

    private var draftKey: String {
        ComposerDraftStore.editPostDraftId(postId: post.id)
    }

    init(post: Post, onSave: @escaping (String) async throws -> Post) {
        self.post = post
        self.onSave = onSave
        let saved = ComposerDraftStore.shared.load(for: ComposerDraftStore.editPostDraftId(postId: post.id))
        self._draftBody = State(initialValue: saved.isEmpty ? post.body : saved.text)
    }

    private var trimmedDraft: String {
        draftBody.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var hasChanges: Bool {
        trimmedDraft != post.body.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canSave: Bool {
        !isSaving && !trimmedDraft.isEmpty && hasChanges
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.md) {
                if let errorMessage {
                    InlineErrorCard(message: errorMessage)
                }

                VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.sm) {
                    HStack {
                        Text("EDITING MESSAGE")
                            .font(BuddiesTheme.sectionLabelFont)
                            .tracking(0.6)
                            .foregroundStyle(theme.textMuted)

                        Spacer(minLength: 0)

                        Text(hasChanges ? "Unsaved changes" : "No changes")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(hasChanges ? theme.warning : theme.textMuted)
                    }

                    TextEditor(text: $draftBody)
                        .font(BuddiesTheme.postBodyFont)
                        .foregroundStyle(theme.textPrimary)
                        .tint(theme.primary)
                        .scrollContentBackground(.hidden)
                        .focused($isEditorFocused)
                        .padding(BuddiesTheme.Spacing.sm)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .buddiesElevation(
                            .level2,
                            cornerRadius: BuddiesTheme.Radius.md,
                            showBorder: true,
                            borderColor: isEditorFocused ? theme.primary.opacity(0.6) : theme.borderDefault,
                            specularTop: true
                        )
                        .animation(.easeOut(duration: 0.16), value: isEditorFocused)
                }
                .padding(BuddiesTheme.Spacing.md)
                .buddiesElevation(
                    .level1,
                    cornerRadius: BuddiesTheme.Radius.lg,
                    showBorder: true,
                    borderColor: theme.borderSubtle,
                    specularTop: true
                )
            }
            .padding(BuddiesTheme.Spacing.lg)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(theme.paneRaised)
            .navigationTitle("Edit Message")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(theme.paneRaised, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbarColorScheme(theme.colorScheme, for: .navigationBar)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        ComposerDraftStore.shared.clear(for: draftKey)
                        dismiss()
                    }
                    .foregroundStyle(theme.textSecondary)
                    .disabled(isSaving)
                }

                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        save()
                    } label: {
                        if isSaving {
                            ProgressView()
                                .controlSize(.small)
                                .tint(theme.primary)
                        } else {
                            Text("Save")
                                .fontWeight(.semibold)
                                .foregroundStyle(canSave ? theme.primary : theme.textMuted)
                        }
                    }
                    .disabled(!canSave)
                }
            }
            .onChange(of: draftBody) { _, updated in
                if updated == post.body || updated.isEmpty {
                    ComposerDraftStore.shared.clear(for: draftKey)
                } else {
                    ComposerDraftStore.shared.save(ComposerDraft(text: updated), for: draftKey)
                }
            }
            .onAppear {
                isEditorFocused = true
            }
        }
        .presentationBackground(theme.paneRaised)
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 300)
        #endif
    }

    private func save() {
        guard canSave else { return }
        isSaving = true
        errorMessage = nil

        let updatedBody = draftBody
        Task {
            do {
                _ = try await onSave(updatedBody)
                ComposerDraftStore.shared.clear(for: draftKey)
                Haptics.notification(.success)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
                Haptics.notification(.error)
            }
            isSaving = false
        }
    }
}
