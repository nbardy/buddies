import BuddiesCore
import BuddiesVoice
import BuddiesWire
import SwiftUI

/// Thread detail view showing the root post, chronological replies, thread-filtered
/// responding strip, Kokoro queue playback, and a pinned `.thread` composer bar.
public struct ThreadView: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.scenePhase) private var scenePhase

    public let channelId: String
    public let rootPostId: String
    public let workspaceId: String
    public let connection: AppConnectionStore
    public let voice: VoiceCoordinator

    private static let topAnchorID = "thread-top"
    private static let bottomAnchorID = "thread-bottom"
    private static let maxQueuedReplies = 12

    @State private var draftText = ""
    @State private var attachments: [MediaAttachmentUpload] = []
    @State private var mentionPicks: [String: ConversationConfig] = [:]
    @State private var isSending = false
    @State private var composerError: String?

    @State private var editingPost: Post?
    @State private var lightboxItem: ChannelFeedLightboxItem?

    @State private var isNearBottom = true
    @State private var hasPerformedInitialScroll = false
    @State private var lastObservedReplyId: String?
    @State private var lastMarkedReadPostId: String?
    @State private var visibleEnd: String?
    @State private var markingPostId: String?

    public init(
        channelId: String,
        rootPostId: String,
        workspaceId: String,
        connection: AppConnectionStore,
        voice: VoiceCoordinator
    ) {
        self.channelId = channelId
        self.rootPostId = rootPostId
        self.workspaceId = workspaceId
        self.connection = connection
        self.voice = voice
    }

    private var channelsStore: ChannelsStore {
        connection.channelsStore
    }

    private var rootPost: Post? {
        channelsStore.threadRoot(for: rootPostId)
            ?? channelsStore.posts(for: channelId).first(where: { $0.id == rootPostId })
    }

    private var replies: [Post] {
        channelsStore.threadReplies(for: rootPostId)
    }

    private var threadRespondingEntries: [ChannelResponse] {
        channelsStore.channelResponses(for: channelId).filter { $0.threadRootId == rootPostId }
    }

    private var isLoading: Bool {
        channelsStore.isLoadingThread(rootPostId)
    }

    private var hasMoreOlderReplies: Bool {
        channelsStore.hasMoreThreadReplies(for: rootPostId)
    }

    private var workspaceBuddies: [Buddy] {
        ChannelFeedHelpers.activeBuddies(in: workspaceId, connection: connection)
    }

    private var followedThread: FollowedThread? {
        channelsStore.followedThread(rootId: rootPostId, workspaceId: workspaceId)
    }

    private var channelBadgeTitle: String? {
        let channel = channelsStore.channels(for: workspaceId).first { $0.id == channelId }
            ?? followedThread?.channel
        guard let channel else { return nil }
        let name = ChannelFeedHelpers.channelDisplayTitle(for: channel, connection: connection)
        guard let project = connection.workspace(for: workspaceId) else { return name }
        return "\(project.name) · \(name)"
    }

    private var threadPostIds: Set<String> {
        var ids = Set(replies.map(\.id))
        ids.insert(rootPostId)
        return ids
    }

    private var isSpeakingThisThread: Bool {
        guard voice.isSpeaking, let sourceId = voice.currentItem?.sourceId else {
            return false
        }
        return threadPostIds.contains(sourceId)
    }

    private var replyCount: Int {
        let statCount = channelsStore.threadStats(for: channelId)[rootPostId]?.replies ?? 0
        return max(replies.count, statCount, followedThread?.replies ?? 0)
    }

    private var replyCountLabel: String {
        switch replyCount {
        case 0: return "No replies yet"
        case 1: return "1 reply"
        default: return "\(replyCount) replies"
        }
    }

    public var body: some View {
        screen.presentsBuddiesDestinations(workspaceId: workspaceId, connection: connection, voice: voice)
    }

    @ViewBuilder
    private var screen: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    Color.clear
                        .frame(height: 1)
                        .id(Self.topAnchorID)

                    if let rootPost {
                        if let error = channelsStore.threadRefreshError(for: rootPostId) {
                            InlineErrorCard(message: "Thread could not refresh: \(error)", retryTitle: "Retry") {
                                Task { await refreshThread() }
                            }
                            .padding(.horizontal, BuddiesTheme.Spacing.md)
                            .padding(.top, BuddiesTheme.Spacing.sm)
                        }

                        postRow(for: rootPost)
                            .padding(.vertical, 4)
                            .background(theme.elevSurface1.opacity(theme.isLight ? 0.55 : 0.36))

                        replyCountDivider

                        if hasMoreOlderReplies {
                            loadOlderRepliesButton(proxy: proxy)
                        }

                        ForEach(Array(replies.enumerated()), id: \.element.id) { index, reply in
                            let previous = index > 0 ? replies[index - 1] : nil
                            let needsDay = ChannelFeedHelpers.shouldShowDaySeparator(
                                previous: previous,
                                current: reply
                            )
                            let isCont = !needsDay && ChannelFeedHelpers.isContinuation(
                                previous: previous,
                                current: reply
                            )
                            if needsDay, let date = reply.createdDate {
                                ChannelDaySeparator(date: date)
                            }
                            postRow(for: reply, isContinuation: isCont)
                        }
                    } else if isLoading {
                        loadingSkeleton
                    } else if let error = channelsStore.lastError {
                        InlineErrorCard(message: error) {
                            Task { await refreshThread() }
                        }
                        .padding(BuddiesTheme.Spacing.lg)
                    } else {
                        EmptyStateView(
                            icon: "bubble.left.and.text.bubble.right",
                            title: "Thread unavailable",
                            message: "Pull to refresh or return to the channel."
                        )
                        .padding(.vertical, BuddiesTheme.Spacing.xl * 2)
                    }

                    // Tie visibility to a specific reply. An offscreen arrival must not inherit
                    // the previous end's visibility or advance the cursor while reading history.
                    if let last = replies.last {
                        Color.clear
                            .frame(height: 12)
                            .onScrollVisibilityChange(threshold: 0.1) { visible in
                                if visible {
                                    visibleEnd = last.id
                                    markVisibleReply()
                                } else if visibleEnd == last.id {
                                    visibleEnd = nil
                                }
                            }
                            .id("end-\(last.id)")
                    }
                    Color.clear.frame(height: 1).id(Self.bottomAnchorID)
                }
                .frame(maxWidth: 820, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .buddiesPane(.raised)
            .onScrollGeometryChange(for: Bool.self) { geo in
                let distanceFromBottom = geo.contentSize.height - (geo.contentOffset.y + geo.containerSize.height)
                return distanceFromBottom < 120
            } action: { _, nearBottom in
                isNearBottom = nearBottom
            }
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
                            Text("Thread")
                                .font(BuddiesTheme.headlineFont)
                                .foregroundStyle(theme.textBright)

                            if let channelBadgeTitle {
                                Text(channelBadgeTitle)
                                    .font(.caption2)
                                    .foregroundStyle(theme.textSecondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Scrolls to top of thread")
                }

                ToolbarItem(placement: ChannelFeedHelpers.trailingToolbarPlacement) {
                    Button {
                        toggleSpeakThread()
                    } label: {
                        Image(systemName: isSpeakingThisThread ? "stop.circle.fill" : "speaker.wave.2")
                            .foregroundStyle(isSpeakingThisThread ? theme.primary : theme.textSecondary)
                    }
                    .disabled(rootPost == nil && replies.isEmpty && !isSpeakingThisThread)
                    .accessibilityLabel(isSpeakingThisThread ? "Stop reading thread" : "Read thread aloud")
                }
            }
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .task(id: rootPostId) {
                await loadInitial(proxy: proxy)
            }
            .onChange(of: replies.last?.id) { oldId, newId in
                handleLatestReplyChange(oldId: oldId, newId: newId, proxy: proxy)
            }
            .refreshable {
                await refreshThread()
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { Task { await refreshThread() } }
            }
            .onChange(of: connection.connectionState) { _, state in
                if state == .connected && scenePhase == .active { Task { await refreshThread() } }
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
                ChannelFeedImageLightboxSheet(item: item)
            }
        }
    }

    // MARK: - Subviews

    private func postRow(for post: Post, isContinuation: Bool = false) -> some View {
        let authorName = ChannelFeedHelpers.authorName(for: post.author, connection: connection)
        let authorBuddy = post.author.buddyId.flatMap { connection.buddy(for: $0) }
        let isSpeaking = voice.isSpeaking && voice.currentItem?.sourceId == post.id

        return PostRowView(
            post: post,
            authorName: authorName,
            authorBuddy: authorBuddy,
            isOwner: post.author.isOwner,
            isContinuation: isContinuation,
            threadStat: nil,
            isInThread: true,
            host: PostRowHost(workspaceId: workspaceId, connection: connection),
            resolveMediaURL: { connection.mediaURL(for: $0) },
            isSpeaking: isSpeaking,
            onReply: nil,
            onOpenThread: nil,
            onReact: { emoji, currentlyActive in
                Task {
                    await channelsStore.toggleReaction(
                        postId: post.id,
                        channelId: post.channelId,
                        emoji: emoji,
                        currentlyActive: currentlyActive
                    )
                }
            },
            onSpeak: {
                ChannelFeedHelpers.toggleSpeak(
                    post: post,
                    authorName: authorName,
                    voice: voice
                )
            },
            onRetry: {
                Task {
                    await channelsStore.retryReply(postId: post.id, channelId: post.channelId)
                }
            },
            onEdit: post.author.isOwner ? { editingPost = post } : nil,
            onOpenImage: { url, alt in
                lightboxItem = ChannelFeedLightboxItem(url: url, alt: alt)
            }
        )
        .id(post.id)
    }

    private var replyCountDivider: some View {
        HStack(spacing: 8) {
            Text(replyCountLabel)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(theme.textSecondary)
            Rectangle().fill(theme.borderDefault).frame(height: 1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private func loadOlderRepliesButton(proxy: ScrollViewProxy) -> some View {
        HStack {
            Spacer()
            Button {
                let anchorId = replies.first?.id
                Task {
                    await channelsStore.loadOlderThreadReplies(rootPostId: rootPostId)
                    if let anchorId {
                        proxy.scrollTo(anchorId, anchor: .top)
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    if isLoading {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "arrow.up.circle")
                            .font(.caption.weight(.semibold))
                    }
                    Text(isLoading ? "Loading…" : "Load older replies")
                        .font(.caption.weight(.semibold))
                }
                .foregroundStyle(theme.primary)
                .frame(minHeight: 44)
            }
            .buttonStyle(.plain)
            .disabled(isLoading)
            Spacer()
        }
        .padding(.vertical, BuddiesTheme.Spacing.sm)
    }

    private var loadingSkeleton: some View {
        VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.sm) {
            ForEach(0..<4, id: \.self) { idx in
                SkeletonRowView(showsAvatar: true, lineCount: idx == 0 ? 3 : 2)
                    .padding(.horizontal, BuddiesTheme.Spacing.lg)
            }
        }
        .padding(.vertical, BuddiesTheme.Spacing.md)
    }

    private var bottomChrome: some View {
        VStack(spacing: 0) {
            if let composerError {
                InlineErrorCard(message: composerError, retryTitle: "Dismiss") {
                    self.composerError = nil
                }
                .padding(.horizontal, BuddiesTheme.Spacing.md)
                .padding(.vertical, BuddiesTheme.Spacing.xs)
                .background(theme.paneRaised)
            }

            if !threadRespondingEntries.isEmpty {
                ChannelFeedRespondingStrip(
                    responses: threadRespondingEntries,
                    connection: connection,
                    paneTier: .raised
                )
            }

            NativeComposerBar(
                text: $draftText,
                mode: .thread,
                buddies: workspaceBuddies,
                voice: voice,
                attachments: $attachments,
                isSending: isSending,
                onSend: sendReply,
                onAttachmentError: { composerError = $0 },
                mentionPicks: $mentionPicks,
                catalog: connection.providerCatalog,
                seats: channelsStore.seats(for: rootPostId),
                loadSeats: { Task { await channelsStore.loadSeats(rootId: rootPostId) } },
                draftKey: ComposerDraftStore.channelDraftId(channelId: channelId, rootId: rootPostId),
                readOnly: (channelsStore.channels(for: workspaceId).first { $0.id == channelId }
                    ?? followedThread?.channel)
                    .flatMap(ComposerReadOnlyReason.forChannel)
            )
        }
    }

    // MARK: - Actions & Lifecycle

    private func loadInitial(proxy: ScrollViewProxy) async {
        hasPerformedInitialScroll = false
        lastObservedReplyId = nil
        lastMarkedReadPostId = nil
        isNearBottom = true
        composerError = nil

        async let threadTask: Void = channelsStore.loadThread(rootPostId: rootPostId, refresh: true)
        async let respondingTask: Void = channelsStore.loadResponding(channelId: channelId)
        _ = await (threadTask, respondingTask)

        guard !Task.isCancelled else { return }

        if !replies.isEmpty {
            lastObservedReplyId = replies.last?.id
            proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
        }
        hasPerformedInitialScroll = true
        markVisibleReply()
    }

    private func refreshThread() async {
        async let threadTask: Void = channelsStore.loadThread(rootPostId: rootPostId, refresh: true)
        async let respondingTask: Void = channelsStore.loadResponding(channelId: channelId)
        _ = await (threadTask, respondingTask)
        markVisibleReply()
    }

    private func handleLatestReplyChange(oldId: String?, newId: String?, proxy: ScrollViewProxy) {
        guard let newId, newId != oldId else { return }

        if !hasPerformedInitialScroll {
            hasPerformedInitialScroll = true
            lastObservedReplyId = newId
            proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
            return
        }

        let previous = lastObservedReplyId
        lastObservedReplyId = newId
        guard newId != previous else { return }

        let newestIsOwner = replies.last?.author.isOwner ?? false
        if isNearBottom || newestIsOwner {
            withAnimation(.easeOut(duration: 0.22)) {
                proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
            }
        }
    }

    private func markVisibleReply() {
        guard scenePhase == .active, let targetId = visibleEnd, targetId == replies.last?.id,
              targetId != lastMarkedReadPostId, markingPostId == nil else { return }
        markingPostId = targetId
        Task {
            let saved = await channelsStore.markThreadRead(rootId: rootPostId, postId: targetId)
            markingPostId = nil
            if saved {
                lastMarkedReadPostId = targetId
                await connection.refreshUnread()
            }
            if visibleEnd != targetId { markVisibleReply() }
        }
    }

    private func sendReply() {
        let rawBody = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        let staged = attachments
        guard (!rawBody.isEmpty || !staged.isEmpty), !isSending else { return }

        let resolution = MentionParser.resolveReferences(in: rawBody, buddies: workspaceBuddies)
        guard resolution.foreign.isEmpty else {
            composerError = "\(resolution.foreign[0]) is not a Buddy in this workspace; edit it to mention someone else"
            return
        }
        let body = resolution.body.trimmingCharacters(in: .whitespacesAndNewlines)
        let draftKey = ComposerDraftStore.channelDraftId(channelId: channelId, rootId: rootPostId)

        isSending = true
        composerError = nil

        Task {
            do {
                let created = try await channelsStore.sendPost(
                    channelId: channelId,
                    body: body,
                    replyToId: rootPostId,
                    kind: .inform,
                    attachments: staged,
                    mentionConfigs: MentionReplyChoice.mentionConfigs(for: body, picks: mentionPicks)
                )
                draftText = ""
                // Only what was sent: an image pasted while sending stays staged.
                let sent = Set(staged.map(\.id))
                attachments.removeAll { sent.contains($0.id) }
                mentionPicks = [:]
                ComposerDraftStore.shared.clear(for: draftKey)
                lastMarkedReadPostId = created.id
                // Posting already advances the author's cursor on the server.
                await connection.refreshUnread()
            } catch {
                composerError = error.localizedDescription
            }
            isSending = false
        }
    }

    private func toggleSpeakThread() {
        if isSpeakingThisThread {
            voice.stopSpeaking()
            return
        }

        let speakableReplies = replies
            .filter { !$0.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .suffix(Self.maxQueuedReplies)

        voice.stopSpeaking()

        if !speakableReplies.isEmpty {
            for reply in speakableReplies {
                let authorName = ChannelFeedHelpers.authorName(for: reply.author, connection: connection)
                voice.enqueue(text: reply.body, sourceId: reply.id, authorName: authorName)
            }
        } else if let rootPost,
                  !rootPost.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let authorName = ChannelFeedHelpers.authorName(for: rootPost.author, connection: connection)
            voice.enqueue(text: rootPost.body, sourceId: rootPost.id, authorName: authorName)
        }
    }
}
