import BuddiesCore
import BuddiesVoice
import BuddiesWire
import SwiftUI

/// Thread detail view showing the root post, chronological replies, thread-filtered
/// responding strip, Kokoro queue playback, and a pinned `.thread` composer bar.
public struct ThreadView: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.scenePhase) private var scenePhase
    #if os(iOS)
    @Environment(\.dismiss) private var dismiss
    @Environment(\.showThreads) private var showThreads
    #endif

    public let channelId: String
    public let rootPostId: String
    public let workspaceId: String
    public let connection: AppConnectionStore
    public let voice: VoiceCoordinator
    public let linkedPostId: String?

    private static let topAnchorID = "thread-top"
    private static let bottomAnchorID = "thread-bottom"
    private static let maxQueuedReplies = 12

    @AppStorage("buddies.preferences.autoReadReplies") private var autoReadReplies = false

    @State private var draftText = ""
    @State private var attachments: [MediaAttachmentUpload] = []
    @State private var mentionPicks: [String: ConversationConfig] = [:]
    @State private var composerKind: PostKind = .inform
    @State private var answeringRequest: Post?
    @State private var isSending = false
    @State private var composerError: String?

    @State private var copiedPermalink = false
    @State private var copyPermalinkResetTask: Task<Void, Never>?

    @State private var editingPost: Post?
    @State private var lightboxItem: ImageLightboxItem?

    @State private var isNearBottom = true
    @State private var hasPerformedInitialScroll = false
    @State private var hasScrolledToLinkedPost = false
    @State private var highlightedPostId: String?
    @State private var highlightResetTask: Task<Void, Never>?
    @State private var lastObservedReplyId: String?
    @State private var lastMarkedReadPostId: String?
    @State private var visibleEnd: String?
    @State private var markingPostId: String?

    public init(
        channelId: String,
        rootPostId: String,
        workspaceId: String,
        connection: AppConnectionStore,
        voice: VoiceCoordinator,
        linkedPostId: String? = nil
    ) {
        self.channelId = channelId
        self.rootPostId = rootPostId
        self.workspaceId = workspaceId
        self.connection = connection
        self.voice = voice
        self.linkedPostId = linkedPostId
    }

    private var channelsStore: ChannelsStore {
        connection.channelsStore
    }

    private var channel: Channel? {
        channelsStore.channels(for: workspaceId).first { $0.id == channelId }
            ?? followedThread?.channel
    }

    private var isGroupDM: Bool {
        channel.map(ChannelFeedHelpers.isGroupDM) ?? false
    }

    private var outboxEntries: [OutboxEntry] {
        channelsStore.outbox(for: channelId, rootId: rootPostId)
    }

    private var readMarkTargetId: String? {
        replies.last?.id ?? rootPost?.id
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
        screen.presentsBuddiesDestinations(connection: connection, voice: voice)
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

                        if case .awaiting = rootPost.request, !rootPost.author.isOwner, !isGroupDM {
                            ChannelInlineAnswerRequestBar(
                                isSelected: answeringRequest?.id == rootPost.id,
                                onToggle: {
                                    answeringRequest = (answeringRequest?.id == rootPost.id) ? nil : rootPost
                                }
                            )
                        }

                        replyCountDivider

                        if hasMoreOlderReplies {
                            LoadOlderButton(title: "Load older replies", isLoading: isLoading) {
                                let anchorId = replies.first?.id
                                Task {
                                    await channelsStore.loadOlderThreadReplies(rootPostId: rootPostId)
                                    if let anchorId {
                                        proxy.scrollTo(anchorId, anchor: .top)
                                    }
                                }
                            }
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
                                DaySeparatorView(date: date)
                            }
                            postRow(for: reply, isContinuation: isCont)

                            if case .awaiting = reply.request, !reply.author.isOwner, !isGroupDM {
                                ChannelInlineAnswerRequestBar(
                                    isSelected: answeringRequest?.id == reply.id,
                                    onToggle: {
                                        answeringRequest = (answeringRequest?.id == reply.id) ? nil : reply
                                    }
                                )
                            }
                        }

                        ForEach(outboxEntries) { entry in
                            ChannelOutboxRowView(
                                entry: entry,
                                onRetry: {
                                    Task {
                                        await channelsStore.retryOutboxEntry(id: entry.id)
                                    }
                                },
                                onDismiss: {
                                    channelsStore.dismissOutboxEntry(id: entry.id)
                                }
                            )
                        }
                    } else if isLoading {
                        FeedSkeletonView(count: 4)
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

                    // Tie visibility to the newest reply — or the root post when there are no
                    // replies yet — so root-only threads still mark read when viewed.
                    if let targetId = readMarkTargetId {
                        Color.clear
                            .frame(height: 12)
                            .onScrollVisibilityChange(threshold: 0.1) { visible in
                                if visible {
                                    visibleEnd = targetId
                                    markVisibleReply()
                                } else if visibleEnd == targetId {
                                    visibleEnd = nil
                                }
                            }
                            .id("end-\(targetId)")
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
                #if os(iOS)
                ToolbarItem(placement: .topBarTrailing) {
                    if let root = rootPost ?? followedThread?.root {
                        archiveButton(for: root)
                    }
                }
                #endif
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

                ToolbarItem(placement: .buddiesTrailing) {
                    HStack(spacing: 6) {
                        Button {
                            copyThreadPermalink()
                        } label: {
                            Image(systemName: copiedPermalink ? "checkmark" : "link")
                                .foregroundStyle(copiedPermalink ? theme.success : theme.textSecondary)
                        }
                        .accessibilityLabel(copiedPermalink ? "Link copied" : "Copy thread link")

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
            }
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .task(id: "\(rootPostId):\(linkedPostId ?? "")") {
                await loadInitial(proxy: proxy)
            }
            .onChange(of: replies.last?.id) { oldId, newId in
                handleLatestReplyChange(oldId: oldId, newId: newId, proxy: proxy)
            }
            .refreshable {
                await refreshThread()
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    Task { await refreshThread() }
                    markVisibleReply()
                }
            }
            .onChange(of: connection.connectionState) { _, state in
                if state == .connected && scenePhase == .active { Task { await refreshThread() } }
            }
            .onDisappear {
                visibleEnd = nil
                copyPermalinkResetTask?.cancel()
                highlightResetTask?.cancel()
            }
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
        }
    }

    // MARK: - Subviews

    #if os(iOS)
    private func archiveButton(for root: Post) -> some View {
        let latest = channelsStore.latestActivityOrd(for: root, workspaceId: workspaceId)
        let archived = channelsStore.isThreadHidden(rootId: root.id, activityOrd: latest)
        return Button {
            Haptics.impact(.light)
            if archived {
                channelsStore.unhideThread(rootId: root.id)
            } else {
                channelsStore.hideThread(rootId: root.id, activityOrd: latest)
            }
            // Close the originating sheet or pushed detail before switching tabs.
            dismiss()
            showThreads()
        } label: {
            Image(systemName: archived ? "tray.and.arrow.up" : "archivebox")
                .foregroundStyle(theme.textSecondary)
        }
        .accessibilityLabel(archived ? "Unarchive thread" : "Archive thread")
        .accessibilityHint(archived ? "Restores this thread to Threads" : "Hides this thread until the next reply")
    }
    #endif

    private func postRow(for post: Post, isContinuation: Bool = false) -> some View {
        let isHighlighted = highlightedPostId == post.id

        return ChannelFeedHelpers.postRow(
            for: post,
            workspaceId: workspaceId,
            connection: connection,
            voice: voice,
            isContinuation: isContinuation,
            isInThread: true,
            onEdit: { editingPost = post },
            onOpenImage: { lightboxItem = ImageLightboxItem(url: $0, alt: $1) }
        )
        .background {
            if isHighlighted {
                RoundedRectangle(cornerRadius: BuddiesTheme.Radius.sm, style: .continuous)
                    .fill(theme.primary.opacity(0.14))
                    .overlay(alignment: .leading) {
                        Rectangle()
                            .fill(theme.primary)
                            .frame(width: 3)
                    }
                    .padding(.horizontal, 4)
            }
        }
        .animation(.easeOut(duration: 0.35), value: highlightedPostId)
    }

    private var replyCountDivider: some View {
        HStack(spacing: 8) {
            Text(replyCountLabel)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(theme.textSecondary)
            HairlineDivider(color: theme.borderDefault, thickness: 1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private var bottomChrome: some View {
        VStack(spacing: 0) {
            ComposerErrorBanner(message: $composerError, paneTier: .raised)

            if !threadRespondingEntries.isEmpty {
                ChannelFeedRespondingStrip(
                    responses: threadRespondingEntries,
                    connection: connection,
                    paneTier: .raised
                )
            }

            if isGroupDM {
                ChannelGroupDMNoticeView(paneTier: .raised)
            } else {
                if channel?.archivedAt == nil {
                    ChannelRequestControlsBar(
                        composerKind: $composerKind,
                        answeringRequest: $answeringRequest,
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
                    readOnly: channel.flatMap(ComposerReadOnlyReason.forChannel)
                )
            }
        }
    }

    // MARK: - Actions & Lifecycle

    private func loadInitial(proxy: ScrollViewProxy) async {
        hasPerformedInitialScroll = false
        hasScrolledToLinkedPost = false
        highlightedPostId = nil
        lastObservedReplyId = nil
        lastMarkedReadPostId = nil
        isNearBottom = true
        composerError = nil

        if let targetId = linkedPostId, !targetId.isEmpty {
            async let threadTask: Void = channelsStore.loadThreadAroundPost(
                channelId: channelId,
                rootId: rootPostId,
                postId: targetId
            )
            async let respondingTask: Void = channelsStore.loadResponding(channelId: channelId)
            _ = await (threadTask, respondingTask)
        } else {
            async let threadTask: Void = channelsStore.loadThread(rootPostId: rootPostId, refresh: true)
            async let respondingTask: Void = channelsStore.loadResponding(channelId: channelId)
            _ = await (threadTask, respondingTask)
        }

        guard !Task.isCancelled else { return }

        if let targetId = linkedPostId,
           targetId == rootPostId || replies.contains(where: { $0.id == targetId }) {
            scrollToLinkedPost(targetId, proxy: proxy)
        } else if !replies.isEmpty {
            proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
        }
        lastObservedReplyId = replies.last?.id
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
            if let targetId = linkedPostId, !hasScrolledToLinkedPost,
               targetId == rootPostId || replies.contains(where: { $0.id == targetId }) {
                scrollToLinkedPost(targetId, proxy: proxy)
            } else {
                proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
            }
            return
        }

        let previous = lastObservedReplyId
        lastObservedReplyId = newId
        guard newId != previous else { return }

        if let newest = replies.last {
            if autoReadReplies, scenePhase == .active, !newest.author.isOwner {
                let body = newest.body.trimmingCharacters(in: .whitespacesAndNewlines)
                if !body.isEmpty {
                    let authorName = ChannelFeedHelpers.authorName(for: newest.author, connection: connection)
                    voice.enqueue(text: newest.body, sourceId: newest.id, authorName: authorName)
                }
            }

            if isNearBottom || newest.author.isOwner {
                withAnimation(.easeOut(duration: 0.22)) {
                    proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
                }
            }
        }
    }

    private func scrollToLinkedPost(_ postId: String, proxy: ScrollViewProxy) {
        hasScrolledToLinkedPost = true
        highlightedPostId = postId
        withAnimation(.easeOut(duration: 0.22)) {
            proxy.scrollTo(postId, anchor: .center)
        }
        highlightResetTask?.cancel()
        highlightResetTask = Task {
            try? await Task.sleep(for: .seconds(3.5))
            guard !Task.isCancelled else { return }
            highlightedPostId = nil
        }
    }

    private func markVisibleReply() {
        guard scenePhase == .active,
              let targetId = visibleEnd,
              targetId == readMarkTargetId,
              targetId != lastMarkedReadPostId,
              markingPostId == nil else { return }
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
        let draftKey = ComposerDraftStore.channelDraftId(channelId: channelId, rootId: rootPostId)
        let kind = composerKind
        let answerId = answeringRequest?.id

        // Clear draft immediately; optimistic outbox displays .sending / .failed + Retry/Dismiss.
        draftText = ""
        let sent = Set(staged.map(\.id))
        attachments.removeAll { sent.contains($0.id) }
        mentionPicks = [:]
        composerKind = .inform
        answeringRequest = nil
        ComposerDraftStore.shared.clear(for: draftKey)
        composerError = nil

        Task {
            if let created = await channelsStore.sendThreadReply(
                channelId: channelId,
                rootId: rootPostId,
                body: prepared.body,
                kind: kind,
                answers: answerId,
                attachments: staged,
                mentionConfigs: prepared.mentionConfigs
            ) {
                lastMarkedReadPostId = created.id
                // Posting already advances the author's cursor on the server.
                await connection.refreshUnread()
            }
        }
    }

    private func copyThreadPermalink() {
        let link = ChannelFeedHelpers.threadPermalink(
            workspaceId: workspaceId,
            channelId: channelId,
            rootId: rootPostId,
            postId: linkedPostId,
            baseURL: connection.activeProfile?.baseURL
        )
        ClipboardHelper.copy(link)
        Haptics.notification(.success)
        copiedPermalink = true
        copyPermalinkResetTask?.cancel()
        copyPermalinkResetTask = Task {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            copiedPermalink = false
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
