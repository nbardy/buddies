import BuddiesCore
import BuddiesVoice
import BuddiesWire
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Channel Feed View

/// Scrollable feed for a single Buddy channel with live responding indicators,
/// bottom-following pagination, `@mention` composer, attachments, dictation,
/// inline editing, image lightbox, and Kokoro read-aloud.
public struct ChannelFeedView: View {
    @Environment(\.buddiesTheme) private var theme

    public let channel: Channel
    public let workspaceId: String
    public let connection: AppConnectionStore
    public let voice: VoiceCoordinator
    public let onOpenThread: (Post) -> Void

    private static let topAnchorID = "channel-feed-top"
    private static let bottomAnchorID = "channel-feed-bottom"

    @State private var draftText = ""
    @State private var attachments: [ComposerAttachment] = []
    @State private var isSending = false
    @State private var composerError: String?

    @State private var showAttachmentMenu = false
    @State private var showPhotoPicker = false
    @State private var showFileImporter = false
    @State private var selectedPhotoItems: [PhotosPickerItem] = []

    @State private var editingPost: Post?
    @State private var lightboxItem: ChannelFeedLightboxItem?

    @State private var isNearBottom = true
    @State private var hasPerformedInitialScroll = false
    @State private var lastObservedPostId: String?
    @State private var lastMarkedReadPostId: String?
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

    private var respondingEntries: [Responding] {
        channelsStore.responding(for: channel.id)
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

                ToolbarItem(placement: ChannelFeedHelpers.trailingToolbarPlacement) {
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
            .modifier(
                ChannelFeedAttachmentModifier(
                    showAttachmentMenu: $showAttachmentMenu,
                    showPhotoPicker: $showPhotoPicker,
                    showFileImporter: $showFileImporter,
                    selectedPhotoItems: $selectedPhotoItems,
                    attachments: $attachments,
                    onError: { message in composerError = message }
                )
            )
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
                    loadOlderButton(proxy: proxy)
                }

                if posts.isEmpty && isLoading {
                    loadingSkeleton
                } else if posts.isEmpty, let error = channelsStore.lastError {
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
                        let authorName = ChannelFeedHelpers.authorName(for: post.author, connection: connection)
                        let authorBuddy = post.author.buddyId.flatMap { connection.buddy(for: $0) }
                        let isSpeaking = voice.isSpeaking && voice.currentItem?.sourceId == post.id

                        if needsDayDivider, let date = post.createdDate {
                            ChannelDaySeparator(date: date)
                        }

                        PostRowView(
                            post: post,
                            authorName: authorName,
                            authorBuddy: authorBuddy,
                            isOwner: post.author.isOwner,
                            isContinuation: isContinuation,
                            threadStat: threadStats[post.id],
                            isInThread: false,
                            resolveMediaURL: { connection.mediaURL(for: $0) },
                            isSpeaking: isSpeaking,
                            onReply: { onOpenThread(post) },
                            onOpenThread: { onOpenThread(post) },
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
                }

                Color.clear
                    .frame(height: 12)
                    .id(Self.bottomAnchorID)
            }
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

    private func loadOlderButton(proxy: ScrollViewProxy) -> some View {
        HStack {
            Spacer()
            Button {
                let anchorId = posts.first?.id
                Task {
                    await channelsStore.loadOlderPosts(channelId: channel.id)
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
                    Text(isLoading ? "Loading…" : "Load older messages")
                        .font(.caption.weight(.semibold))
                }
                .foregroundStyle(BuddiesTheme.accent)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(BuddiesTheme.accentSoft, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(isLoading)
            Spacer()
        }
        .padding(.vertical, BuddiesTheme.Spacing.md)
    }

    private var loadingSkeleton: some View {
        VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.sm) {
            ForEach(0..<6, id: \.self) { idx in
                SkeletonRowView(showsAvatar: true, lineCount: idx.isMultiple(of: 2) ? 3 : 2)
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
                .background(BuddiesTheme.canvas)
            }

            if !respondingEntries.isEmpty {
                ChannelFeedRespondingStrip(
                    entries: respondingEntries,
                    connection: connection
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
                onPickAttachment: { showAttachmentMenu = true }
            )
        }
    }

    // MARK: - Actions & Lifecycle

    private func loadInitial(proxy: ScrollViewProxy) async {
        hasPerformedInitialScroll = false
        lastObservedPostId = nil
        lastMarkedReadPostId = nil
        unreadBelowCount = 0
        isNearBottom = true
        composerError = nil

        async let postsTask: Void = channelsStore.loadChannelPosts(channelId: channel.id, refresh: true)
        async let respondingTask: Void = channelsStore.loadResponding(channelId: channel.id)
        _ = await (postsTask, respondingTask)

        guard !Task.isCancelled else { return }

        if !posts.isEmpty {
            scrollToBottom(proxy: proxy, animated: false)
            hasPerformedInitialScroll = true
            lastObservedPostId = posts.last?.id
            await markLatestPostReadIfNeeded()
        } else {
            hasPerformedInitialScroll = true
        }
    }

    private func refreshChannel() async {
        async let postsTask: Void = channelsStore.loadChannelPosts(channelId: channel.id, refresh: true)
        async let respondingTask: Void = channelsStore.loadResponding(channelId: channel.id)
        _ = await (postsTask, respondingTask)
        await markLatestPostReadIfNeeded()
    }

    private func handleLatestPostChange(oldId: String?, newId: String?, proxy: ScrollViewProxy) {
        guard let newId, newId != oldId else { return }

        if !hasPerformedInitialScroll {
            scrollToBottom(proxy: proxy, animated: false)
            hasPerformedInitialScroll = true
            lastObservedPostId = newId
            Task { await markLatestPostReadIfNeeded() }
            return
        }

        let previousObserved = lastObservedPostId
        lastObservedPostId = newId
        guard newId != previousObserved else { return }

        let newestIsOwner = posts.last?.author.isOwner ?? false
        if isNearBottom || newestIsOwner {
            scrollToBottom(proxy: proxy, animated: true)
            Task { await markLatestPostReadIfNeeded() }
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

    private func markLatestPostReadIfNeeded() async {
        guard let latest = posts.last else { return }
        guard latest.id != lastMarkedReadPostId else { return }
        lastMarkedReadPostId = latest.id
        await channelsStore.markChannelRead(channelId: channel.id, postId: latest.id)
    }

    private func sendMessage() {
        let body = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        let staged = attachments
        guard (!body.isEmpty || !staged.isEmpty), !isSending else { return }

        isSending = true
        composerError = nil

        let uploads = staged.map {
            MediaAttachmentUpload(filename: $0.filename, mimeType: $0.mimeType, data: $0.data)
        }

        Task {
            do {
                let created = try await channelsStore.sendPost(
                    channelId: channel.id,
                    body: body,
                    replyToId: nil,
                    kind: .inform,
                    attachments: uploads
                )
                draftText = ""
                attachments = []
                lastMarkedReadPostId = created.id
                await channelsStore.markChannelRead(channelId: channel.id, postId: created.id)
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
    static var trailingToolbarPlacement: ToolbarItemPlacement {
        #if os(iOS)
        .topBarTrailing
        #else
        .automatic
        #endif
    }

    static func activeBuddies(in workspaceId: String, connection: AppConnectionStore) -> [Buddy] {
        guard let roster = connection.workspace(for: workspaceId) else { return [] }
        return roster.buddies.filter { buddy in
            !buddy.isArchived && !connection.archivedBuddyIds.contains(buddy.id)
        }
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
        guard let previous else { return false }
        guard previous.author == current.author else { return false }
        guard let prevDate = previous.createdDate, let currDate = current.createdDate else {
            return false
        }
        return currDate.timeIntervalSince(prevDate) < 300
    }

    static func plainSnippet(from markdown: String, maxLength: Int = 140) -> String {
        let collapsed = markdown
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        guard collapsed.count > maxLength else { return collapsed }
        let idx = collapsed.index(collapsed.startIndex, offsetBy: maxLength)
        return "\(collapsed[..<idx].trimmingCharacters(in: .whitespaces))…"
    }
}

// MARK: - Live Responding Indicator Strip

struct ChannelFeedRespondingStrip: View {
    let entries: [Responding]
    let connection: AppConnectionStore

    private struct AggregatedResponder: Identifiable {
        let id: String
        let name: String
        let count: Int
        let isRunning: Bool
    }

    private var aggregated: [AggregatedResponder] {
        var order: [String] = []
        var counts: [String: Int] = [:]
        var runningFlags: [String: Bool] = [:]

        for entry in entries {
            if counts[entry.buddyId] == nil {
                order.append(entry.buddyId)
                counts[entry.buddyId] = 0
                runningFlags[entry.buddyId] = false
            }
            counts[entry.buddyId, default: 0] += 1
            if entry.running {
                runningFlags[entry.buddyId] = true
            }
        }

        return order.map { buddyId in
            let name = connection.buddy(for: buddyId)?.name ?? buddyId
            return AggregatedResponder(
                id: buddyId,
                name: name,
                count: counts[buddyId] ?? 1,
                isRunning: runningFlags[buddyId] ?? false
            )
        }
    }

    private var summaryText: String {
        let items = aggregated
        guard !items.isEmpty else { return "" }

        let activeItems = items.filter(\.isRunning)
        let queuedItems = items.filter { !$0.isRunning }

        func formatList(_ list: [AggregatedResponder]) -> String {
            list.map { item in
                item.count > 1 ? "\(item.name) ×\(item.count)" : item.name
            }
            .joined(separator: ", ")
        }

        if !activeItems.isEmpty && !queuedItems.isEmpty {
            return "\(formatList(activeItems)) responding · \(formatList(queuedItems)) queued"
        } else if !activeItems.isEmpty {
            let verb = activeItems.count == 1 ? "is" : "are"
            return "\(formatList(activeItems)) \(verb) responding…"
        } else {
            let verb = queuedItems.count == 1 ? "is" : "are"
            return "\(formatList(queuedItems)) \(verb) queued…"
        }
    }

    var body: some View {
        let items = aggregated
        if !items.isEmpty {
            HStack(spacing: BuddiesTheme.Spacing.sm) {
                ProgressView()
                    .controlSize(.mini)
                    .tint(items.contains(where: \.isRunning) ? BuddiesTheme.accent : BuddiesTheme.warning)

                HStack(spacing: -6) {
                    ForEach(items.prefix(3)) { item in
                        AvatarView(
                            id: item.id,
                            name: item.name,
                            size: 18,
                            status: nil,
                            isActive: false
                        )
                        .overlay {
                            Circle()
                                .strokeBorder(BuddiesTheme.surface, lineWidth: 1.2)
                        }
                    }
                }

                Text(summaryText)
                    .font(BuddiesTheme.captionFont)
                    .foregroundStyle(BuddiesTheme.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 0)
            }
            .padding(.horizontal, BuddiesTheme.Spacing.lg)
            .padding(.vertical, 6)
            .background(BuddiesTheme.surface.opacity(0.95))
            .overlay(alignment: .top) {
                Rectangle()
                    .fill(BuddiesTheme.hairline)
                    .frame(height: 0.5)
            }
            .transition(.opacity.combined(with: .move(edge: .bottom)))
        }
    }
}

// MARK: - Attachment Picker Modifier (PhotosPicker + File Importer)

struct ChannelFeedAttachmentModifier: ViewModifier {
    @Binding var showAttachmentMenu: Bool
    @Binding var showPhotoPicker: Bool
    @Binding var showFileImporter: Bool
    @Binding var selectedPhotoItems: [PhotosPickerItem]
    @Binding var attachments: [ComposerAttachment]
    let onError: (String) -> Void

    func body(content: Content) -> some View {
        content
            .confirmationDialog(
                "Add Attachment",
                isPresented: $showAttachmentMenu,
                titleVisibility: .visible
            ) {
                Button("Photo Library") {
                    showPhotoPicker = true
                }
                Button("Choose File") {
                    showFileImporter = true
                }
                Button("Cancel", role: .cancel) {}
            }
            .photosPicker(
                isPresented: $showPhotoPicker,
                selection: $selectedPhotoItems,
                maxSelectionCount: 10,
                matching: .images
            )
            .onChange(of: selectedPhotoItems) { _, newItems in
                guard !newItems.isEmpty else { return }
                let itemsToLoad = newItems
                selectedPhotoItems = []
                Task {
                    await loadPhotoItems(itemsToLoad)
                }
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: [.item],
                allowsMultipleSelection: true
            ) { result in
                switch result {
                case .success(let urls):
                    Task {
                        await loadFileURLs(urls)
                    }
                case .failure(let error):
                    onError(error.localizedDescription)
                }
            }
    }

    @MainActor
    private func loadPhotoItems(_ items: [PhotosPickerItem]) async {
        for item in items {
            do {
                guard let data = try await item.loadTransferable(type: Data.self) else {
                    continue
                }
                let contentType = item.supportedContentTypes.first
                let ext = contentType?.preferredFilenameExtension ?? "jpg"
                let mimeType = contentType?.preferredMIMEType ?? "image/jpeg"
                let safeBase = (item.itemIdentifier ?? UUID().uuidString)
                    .replacingOccurrences(of: "/", with: "-")
                let filename = safeBase.hasSuffix(".\(ext)") ? safeBase : "\(safeBase).\(ext)"
                let isImage = mimeType.lowercased().hasPrefix("image/") || (contentType?.conforms(to: .image) ?? true)

                attachments.append(
                    ComposerAttachment(
                        filename: filename,
                        mimeType: mimeType,
                        data: data,
                        isImage: isImage
                    )
                )
            } catch {
                onError("Failed to load photo: \(error.localizedDescription)")
            }
        }
    }

    @MainActor
    private func loadFileURLs(_ urls: [URL]) async {
        for url in urls {
            do {
                let attachment = try await Task.detached(priority: .userInitiated) {
                    try Self.readFileAttachment(from: url)
                }.value
                attachments.append(attachment)
            } catch {
                onError("Failed to attach \(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
    }

    private nonisolated static func readFileAttachment(from url: URL) throws -> ComposerAttachment {
        let didAccess = url.startAccessingSecurityScopedResource()
        defer {
            if didAccess {
                url.stopAccessingSecurityScopedResource()
            }
        }

        let data = try Data(contentsOf: url)
        let filename = url.lastPathComponent.isEmpty ? "attachment" : url.lastPathComponent
        let utType = UTType(filenameExtension: url.pathExtension)
        let mimeType = utType?.preferredMIMEType ?? "application/octet-stream"
        let isImage = mimeType.lowercased().hasPrefix("image/") || (utType?.conforms(to: .image) ?? false)

        return ComposerAttachment(
            filename: filename,
            mimeType: mimeType,
            data: data,
            isImage: isImage
        )
    }
}

// MARK: - Edit Post Sheet

struct ChannelFeedEditPostSheet: View {
    let post: Post
    let onSave: (String) async throws -> Post

    @Environment(\.dismiss) private var dismiss
    @State private var draftBody: String
    @State private var isSaving = false
    @State private var errorMessage: String?

    init(post: Post, onSave: @escaping (String) async throws -> Post) {
        self.post = post
        self.onSave = onSave
        self._draftBody = State(initialValue: post.body)
    }

    private var trimmedDraft: String {
        draftBody.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canSave: Bool {
        !isSaving && !trimmedDraft.isEmpty && trimmedDraft != post.body.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.md) {
                if let errorMessage {
                    InlineErrorCard(message: errorMessage)
                }

                TextEditor(text: $draftBody)
                    .font(BuddiesTheme.bodyFont)
                    .scrollContentBackground(.hidden)
                    .padding(BuddiesTheme.Spacing.sm)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .buddiesSurface(cornerRadius: BuddiesTheme.Radius.md)
            }
            .padding(BuddiesTheme.Spacing.lg)
            .background(BuddiesTheme.canvas)
            .navigationTitle("Edit Message")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                    .disabled(isSaving)
                }

                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        save()
                    } label: {
                        if isSaving {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Text("Save")
                                .fontWeight(.semibold)
                        }
                    }
                    .disabled(!canSave)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 280)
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

// MARK: - Fullscreen Image Lightbox Sheet

struct ChannelFeedLightboxItem: Identifiable, Equatable {
    let id = UUID()
    let url: URL
    let alt: String
}

struct ChannelFeedImageLightboxSheet: View {
    let item: ChannelFeedLightboxItem

    @Environment(\.dismiss) private var dismiss
    @State private var scale: CGFloat = 1.0
    @State private var lastScale: CGFloat = 1.0
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()

                AsyncImage(url: item.url) { phase in
                    switch phase {
                    case .empty:
                        ProgressView()
                            .tint(.white)
                            .controlSize(.large)
                    case .success(let image):
                        image
                            .resizable()
                            .scaledToFit()
                            .scaleEffect(scale)
                            .offset(offset)
                            .gesture(zoomGesture)
                            .simultaneousGesture(panGesture, including: scale > 1.01 ? .all : .none)
                            .onTapGesture(count: 2) {
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                                    if scale > 1.05 {
                                        resetZoom()
                                    } else {
                                        scale = 2.5
                                        lastScale = 2.5
                                    }
                                }
                            }
                    case .failure:
                        VStack(spacing: BuddiesTheme.Spacing.sm) {
                            Image(systemName: "photo.badge.exclamationmark")
                                .font(.largeTitle)
                                .foregroundStyle(.white.opacity(0.7))
                            Text("Unable to load image")
                                .font(.subheadline)
                                .foregroundStyle(.white.opacity(0.75))
                        }
                    @unknown default:
                        EmptyView()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .safeAreaInset(edge: .bottom) {
                let caption = item.alt.trimmingCharacters(in: .whitespacesAndNewlines)
                if !caption.isEmpty {
                    Text(caption)
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.9))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, BuddiesTheme.Spacing.lg)
                        .padding(.vertical, BuddiesTheme.Spacing.sm)
                        .frame(maxWidth: .infinity)
                        .background(Color.black.opacity(0.6))
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.body.weight(.semibold))
                            #if os(iOS)
                            .foregroundStyle(.white)
                            #endif
                    }
                    .accessibilityLabel("Close image")
                }

                ToolbarItem(placement: ChannelFeedHelpers.trailingToolbarPlacement) {
                    ShareLink(item: Self.sanitizedShareURL(item.url)) {
                        Image(systemName: "square.and.arrow.up")
                            #if os(iOS)
                            .foregroundStyle(.white)
                            #endif
                    }
                    .accessibilityLabel("Share image")
                }
            }
            #if os(iOS)
            .toolbarBackground(.hidden, for: .navigationBar)
            .navigationBarTitleDisplayMode(.inline)
            #endif
        }
        #if os(macOS)
        .frame(minWidth: 640, minHeight: 480)
        #endif
    }

    private static func sanitizedShareURL(_ url: URL) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url
        }
        if let items = components.queryItems {
            let filtered = items.filter { $0.name.lowercased() != "token" }
            components.queryItems = filtered.isEmpty ? nil : filtered
        }
        return components.url ?? url
    }

    private var zoomGesture: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                let proposed = lastScale * value.magnification
                scale = min(max(proposed, 1.0), 5.0)
            }
            .onEnded { _ in
                lastScale = scale
                if scale <= 1.02 {
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                        resetZoom()
                    }
                }
            }
    }

    private var panGesture: some Gesture {
        DragGesture()
            .onChanged { value in
                offset = CGSize(
                    width: lastOffset.width + value.translation.width,
                    height: lastOffset.height + value.translation.height
                )
            }
            .onEnded { _ in
                lastOffset = offset
            }
    }

    private func resetZoom() {
        scale = 1.0
        lastScale = 1.0
        offset = .zero
        lastOffset = .zero
    }
}
