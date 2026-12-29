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
                .foregroundStyle(theme.primary)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(theme.primarySoft, in: Capsule())
                .overlay {
                    Capsule().strokeBorder(theme.borderSubtle, lineWidth: 1)
                }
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
                .background(theme.paneCenter)
            }

            if !respondingEntries.isEmpty {
                ChannelFeedRespondingStrip(
                    entries: respondingEntries,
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
        let collapsed = plain.split(whereSeparator: \.isWhitespace).map { word -> String in
            guard word.hasPrefix("https://") || word.hasPrefix("http://"),
                  let url = URL(string: String(word)), let host = url.host else { return String(word) }
            let domain = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
            let path = url.path
            return domain + (path.count > 40 ? "/…" + String(path.suffix(24)) : path)
        }.joined(separator: " ")
        if collapsed.isEmpty { return markdown.contains("![") ? "Image" : "Attachment" }
        guard collapsed.count > maxLength else { return collapsed }
        let idx = collapsed.index(collapsed.startIndex, offsetBy: maxLength)
        return "\(collapsed[..<idx].trimmingCharacters(in: .whitespaces))…"
    }
}

// MARK: - Animated Typing Dots (Matches desktop ui-typing-dots)

/// Three pulsing dots matching `client/src/ui/TypingDots.tsx` and `.ui-typing-dots`
/// (`1.2s` ease-in-out cycle, `0 / 0.15 / 0.30s` phase offsets, respects Reduce Motion).
struct TypingDotsView: View {
    enum Size {
        case sm
        case md
        case lg

        var dotDiameter: CGFloat {
            switch self {
            case .sm: 4.5
            case .md: 6
            case .lg: 8
            }
        }

        var gap: CGFloat {
            switch self {
            case .sm: 3.5
            case .md: 5
            case .lg: 6
            }
        }
    }

    @Environment(\.buddiesTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let size: Size
    let tint: Color?

    init(size: Size = .sm, tint: Color? = nil) {
        self.size = size
        self.tint = tint
    }

    private var resolvedColor: Color {
        tint ?? theme.primary
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: reduceMotion)) { context in
            let now = context.date.timeIntervalSinceReferenceDate
            HStack(spacing: size.gap) {
                ForEach(0..<3, id: \.self) { index in
                    let state = dotState(time: now, index: index)
                    Circle()
                        .fill(resolvedColor)
                        .frame(width: size.dotDiameter, height: size.dotDiameter)
                        .opacity(state.opacity)
                        .scaleEffect(state.scale)
                }
            }
        }
        .accessibilityHidden(true)
    }

    private func dotState(time: TimeInterval, index: Int) -> (opacity: Double, scale: CGFloat) {
        if reduceMotion {
            return (0.6, 1.0)
        }
        let period = 1.2
        let delay = Double(index) * 0.15
        let phase = (time - delay).truncatingRemainder(dividingBy: period)
        let normalized = (phase < 0 ? phase + period : phase) / period

        // Mirrors CSS keyframes: 0%, 60%, 100% -> (0.25, 0.8); 30% -> (1.0, 1.0)
        let pulse: Double
        if normalized < 0.3 {
            let t = normalized / 0.3
            pulse = smoothStep(t)
        } else if normalized < 0.6 {
            let t = (normalized - 0.3) / 0.3
            pulse = 1.0 - smoothStep(t)
        } else {
            pulse = 0.0
        }

        let opacity = 0.25 + (0.75 * pulse)
        let scale = 0.8 + (0.2 * pulse)
        return (opacity, CGFloat(scale))
    }

    private func smoothStep(_ t: Double) -> Double {
        let clamped = min(max(t, 0.0), 1.0)
        return clamped * clamped * (3.0 - 2.0 * clamped)
    }
}

// MARK: - Live Responding Indicator Strip

struct ChannelFeedRespondingStrip: View {
    @Environment(\.buddiesTheme) private var theme

    let entries: [Responding]
    let connection: AppConnectionStore
    var paneTier: BuddiesPaneTier = .center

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
            return "\(formatList(activeItems)) \(verb) responding"
        } else {
            let verb = queuedItems.count == 1 ? "is" : "are"
            return "\(formatList(queuedItems)) \(verb) queued"
        }
    }

    var body: some View {
        let items = aggregated
        if !items.isEmpty {
            let hasRunning = items.contains(where: \.isRunning)
            let indicatorTint = hasRunning ? theme.primary : theme.warning
            let baseColor = theme.paneColor(for: paneTier)

            HStack(spacing: BuddiesTheme.Spacing.sm) {
                HStack(spacing: -5) {
                    ForEach(items.prefix(3)) { item in
                        AvatarView(
                            id: item.id,
                            name: item.name,
                            size: 18,
                            shape: .squircle,
                            status: nil,
                            isActive: item.isRunning
                        )
                        .shadow(
                            color: item.isRunning ? theme.primary.opacity(0.45) : .clear,
                            radius: item.isRunning ? 4 : 0,
                            x: 0,
                            y: 0
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .strokeBorder(baseColor, lineWidth: 1.4)
                        }
                    }
                }

                Text(summaryText)
                    .font(BuddiesTheme.captionFont.italic())
                    .foregroundStyle(hasRunning ? theme.textSecondary : theme.textMuted)
                    .lineLimit(1)
                    .truncationMode(.tail)

                TypingDotsView(size: .sm, tint: indicatorTint)
                    .padding(.leading, 1)

                Spacer(minLength: 0)
            }
            .padding(.horizontal, BuddiesTheme.Spacing.lg)
            .padding(.vertical, 7)
            .frame(maxWidth: 820, alignment: .leading)
            .frame(maxWidth: .infinity)
            .background(theme.elevSurface1.opacity(theme.isLight ? 0.92 : 0.96))
            .overlay(alignment: .top) {
                Rectangle()
                    .fill(theme.borderSubtle)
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

    @Environment(\.buddiesTheme) private var theme
    @Environment(\.dismiss) private var dismiss
    @FocusState private var isEditorFocused: Bool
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

// MARK: - Fullscreen Image Lightbox Sheet (Matches desktop .channel-file-overlay)

struct ChannelFeedLightboxItem: Identifiable, Equatable {
    let id = UUID()
    let url: URL
    let alt: String
}

struct ChannelFeedImageLightboxSheet: View {
    let item: ChannelFeedLightboxItem

    @Environment(\.buddiesTheme) private var theme
    @Environment(\.dismiss) private var dismiss
    @State private var scale: CGFloat = 1.0
    @State private var lastScale: CGFloat = 1.0
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero

    private var overlayBackdrop: Color {
        Color.black.opacity(0.92)
    }

    var body: some View {
        ZStack {
            overlayBackdrop
                .ignoresSafeArea()
                .onTapGesture {
                    if scale <= 1.02 {
                        dismiss()
                    }
                }

            AsyncImage(url: item.url) { phase in
                switch phase {
                case .empty:
                    ProgressView()
                        .tint(.white.opacity(0.85))
                        .controlSize(.large)
                case .success(let image):
                    image
                        .resizable()
                        .scaledToFit()
                        .overlay {
                            Rectangle()
                                .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
                                .allowsHitTesting(false)
                        }
                        .shadow(color: Color.black.opacity(0.55), radius: 24, x: 0, y: 8)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 64)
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
                            .foregroundStyle(.white.opacity(0.78))
                    }
                @unknown default:
                    EmptyView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .overlay(alignment: .top) {
            HStack {
                ShareLink(item: Self.sanitizedShareURL(item.url)) {
                    lightboxControlIcon("square.and.arrow.up", weight: .semibold)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Share image")

                Spacer(minLength: 0)

                Button {
                    dismiss()
                } label: {
                    lightboxControlIcon("xmark", weight: .bold)
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("Close image")
            }
            .padding(.horizontal, BuddiesTheme.Spacing.lg)
            .padding(.top, BuddiesTheme.Spacing.lg)
        }
        .safeAreaInset(edge: .bottom) {
            let caption = item.alt.trimmingCharacters(in: .whitespacesAndNewlines)
            if !caption.isEmpty {
                Text(caption)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.white.opacity(0.92))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, BuddiesTheme.Spacing.lg)
                    .padding(.vertical, BuddiesTheme.Spacing.sm)
                    .background(.ultraThinMaterial, in: Capsule())
                    .background(Color.black.opacity(0.45), in: Capsule())
                    .overlay {
                        Capsule()
                            .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
                    }
                    .environment(\.colorScheme, .dark)
                    .padding(.horizontal, BuddiesTheme.Spacing.lg)
                    .padding(.bottom, BuddiesTheme.Spacing.md)
            }
        }
        .preferredColorScheme(.dark)
        .presentationBackground(overlayBackdrop)
        #if os(macOS)
        .frame(minWidth: 640, minHeight: 480)
        #endif
    }

    private func lightboxControlIcon(_ systemName: String, weight: Font.Weight) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 14, weight: weight))
            .foregroundStyle(.white.opacity(0.9))
            .frame(width: 36, height: 36)
            .background(.ultraThinMaterial, in: Circle())
            .background(Color.white.opacity(0.08), in: Circle())
            .overlay {
                Circle()
                    .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
            }
            .shadow(color: Color.black.opacity(0.35), radius: 8, x: 0, y: 2)
            .environment(\.colorScheme, .dark)
            .contentShape(Circle())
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
