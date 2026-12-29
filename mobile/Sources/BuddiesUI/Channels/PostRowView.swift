import BuddiesCore
import BuddiesWire
import SwiftUI

/// Desktop-unified Slack/Channels post row (`ChannelBrowser.css`):
/// - Glowing rounded-square Buddy sigil (collapsed on continuation posts)
/// - Crisp `15pt` reading typography with zero divider clutter
/// - Reactions strip rendered only when reactions exist, with inline toggle errors
/// - Thread footer rendered strictly outside any message fold
/// - Quiet compact speak/reply/eye affordance (react/emoji picker/copy link/edit/retry in menu)
public struct PostRowView: View {
    private static let quickReactions = ["👍", "👀", "🔥", "✅", "❤️", "🎉"]

    private static let editedDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    private struct ReactionGroup: Identifiable {
        let emoji: String
        let count: Int
        let isOwnerActive: Bool

        var id: String { emoji }
    }

    @Environment(\.buddiesTheme) private var theme
    @Environment(\.openDestination) private var openDestination

    private let post: Post
    private let authorName: String
    private let authorBuddy: Buddy?
    private let isOwner: Bool
    private let isContinuation: Bool
    private let threadStat: ThreadStat?
    private let isInThread: Bool
    private let showsRequestBadge: Bool
    private let host: PostRowHost?
    private let resolveMediaURL: ((String) -> URL?)?
    private let isSpeaking: Bool
    private let onReply: (() -> Void)?
    private let onOpenThread: (() -> Void)?
    private let onReact: ((_ emoji: String, _ currentlyActive: Bool) -> Void)?
    private let onSpeak: (() -> Void)?
    private let onRetry: (() -> Void)?
    private let onEdit: (() -> Void)?
    private let onOpenImage: ((_ url: URL, _ alt: String) -> Void)?

    @State private var copyFeedback: String?
    @State private var copyResetTask: Task<Void, Never>?
    @State private var reactionError: String?
    @State private var showEmojiPicker = false
    @State private var showRetryModelSheet = false

    public init(
        post: Post,
        authorName: String,
        authorBuddy: Buddy?,
        isOwner: Bool,
        isContinuation: Bool = false,
        threadStat: ThreadStat? = nil,
        isInThread: Bool = false,
        showsRequestBadge: Bool = false,
        host: PostRowHost? = nil,
        resolveMediaURL: ((String) -> URL?)? = nil,
        isSpeaking: Bool = false,
        onReply: (() -> Void)? = nil,
        onOpenThread: (() -> Void)? = nil,
        onReact: ((_ emoji: String, _ currentlyActive: Bool) -> Void)? = nil,
        onSpeak: (() -> Void)? = nil,
        onRetry: (() -> Void)? = nil,
        onEdit: (() -> Void)? = nil,
        onOpenImage: ((_ url: URL, _ alt: String) -> Void)? = nil
    ) {
        self.post = post
        self.authorName = authorName
        self.authorBuddy = authorBuddy
        self.isOwner = isOwner
        self.isContinuation = isContinuation
        self.threadStat = threadStat
        self.isInThread = isInThread
        self.showsRequestBadge = showsRequestBadge
        self.host = host
        self.resolveMediaURL = resolveMediaURL
        self.isSpeaking = isSpeaking
        self.onReply = onReply
        self.onOpenThread = onOpenThread
        self.onReact = onReact
        self.onSpeak = onSpeak
        self.onRetry = onRetry
        self.onEdit = onEdit
        self.onOpenImage = onOpenImage
    }

    private var reactionGroups: [ReactionGroup] {
        guard let reactions = post.reactions, !reactions.isEmpty else { return [] }
        let ownerKey = Actor.owner.actorKey
        var order: [String] = []
        var counts: [String: Int] = [:]
        var ownerActive: Set<String> = []

        for reaction in reactions {
            if counts[reaction.emoji] == nil {
                order.append(reaction.emoji)
            }
            counts[reaction.emoji, default: 0] += 1
            if reaction.actorKey == ownerKey {
                ownerActive.insert(reaction.emoji)
            }
        }

        return order.map { emoji in
            ReactionGroup(
                emoji: emoji,
                count: counts[emoji] ?? 0,
                isOwnerActive: ownerActive.contains(emoji)
            )
        }
    }

    /// Web (`ChannelPostContent.tsx` `EditedMark`) keys the edited marker strictly off `editedAt`.
    private var isEdited: Bool {
        guard let editedAt = post.editedAt else { return false }
        return !editedAt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var editedTooltip: String {
        if let date = post.editedDate {
            return "Edited \(Self.editedDateFormatter.string(from: date))"
        }
        return post.editedAt.map { "Edited \($0)" } ?? "Edited"
    }

    private var purposeLabel: String? {
        PostPurposeLabel.classify(post.purpose).text
    }

    private var showBroadcastMeta: Bool {
        post.broadcast && post.rootId != nil && !isInThread
    }

    private var failureKind: PostFailure.Kind {
        PostFailure.kind(for: post)
    }

    private var isRetryableFailure: Bool {
        switch failureKind {
        case .replyFailed(let retryable): retryable
        case .requestFailed: onRetry != nil || host != nil
        case .none: false
        }
    }

    private var isConversationAvailable: Bool {
        guard let conversationId = post.conversationId else { return false }
        return host?.isConversationAvailable(conversationId) ?? true
    }

    private var isThreadResponding: Bool {
        guard !isInThread, let host else { return false }
        return host.isThreadResponding(channelId: post.channelId, rootId: post.id)
    }

    private var canReact: Bool {
        onReact != nil || host != nil
    }

    private var canEdit: Bool {
        // Never allow editing a clipped Threads preview, or Save would overwrite the whole post.
        isOwner && post.clippedFrom == nil && onEdit != nil
    }

    private var retrySeedConfig: ConversationConfig {
        host?.resolvedSeedConfig(for: post, authorBuddy: authorBuddy) ?? .defaultConfig()
    }

    private var retryStatusHint: String? {
        guard let host else { return nil }
        let rootId = post.rootId ?? post.id
        switch host.seats(for: rootId) {
        case .failed(let message):
            return "Could not load thread seat (\(message)); seeded with default."
        case .idle, .loading, .loaded:
            return nil
        }
    }

    public var body: some View {
        HStack(alignment: .top, spacing: 12) {
            if isContinuation {
                Color.clear
                    .frame(width: 36, height: 1)
            } else {
                avatarView
                    .padding(.top, 2)
            }

            VStack(alignment: .leading, spacing: 5) {
                if !isContinuation {
                    headerRow
                } else if isEdited || showBroadcastMeta || purposeLabel != nil {
                    continuationMetaRow
                }

                postBodyContent

                if !post.evidence.isEmpty {
                    PostEvidenceList(evidence: post.evidence)
                }

                // Existing reactions strip (shown only when reactions exist — zero empty chrome)
                if !reactionGroups.isEmpty {
                    reactionsStrip
                }

                if let reactionError {
                    InlineErrorCard(message: reactionError, retryTitle: "Dismiss") {
                        self.reactionError = nil
                    }
                }

                // Thread footer strictly outside any message fold (AGENTS.md / c262968)
                if !isInThread, let stat = threadStat, stat.replies > 0 {
                    threadFooter(stat: stat)
                } else if !isInThread, isThreadResponding, onOpenThread != nil {
                    openThreadFooter
                }

                // Quiet, slim utility footer (Speak / Reply / Eye / Copy feedback)
                if shouldShowQuietFooter {
                    quietActionFooter
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 16)
        .padding(.top, isContinuation ? 3 : 12)
        .padding(.bottom, isContinuation ? 3 : 5)
        .contentShape(Rectangle())
        .contextMenu {
            contextMenuItems
        }
        .sheet(isPresented: $showEmojiPicker) {
            EmojiPickerSheet(usage: EmojiUsageStore.shared.counts) { emoji in
                triggerReaction(emoji: emoji, currentlyActive: isOwnerReacted(emoji))
            }
        }
        .sheet(isPresented: $showRetryModelSheet) {
            if let host {
                ModelConfigSheet(
                    title: "Retry with model",
                    initial: retrySeedConfig,
                    providers: host.catalog?.providers ?? [],
                    status: retryStatusHint
                ) { config in
                    try await host.retryReply(post: post, config: config)
                }
            }
        }
        .task(id: retrySeatLoadKey) {
            guard isRetryableFailure, let host else { return }
            let rootId = post.rootId ?? post.id
            if case .idle = host.seats(for: rootId) {
                host.loadSeats(rootId: rootId)
            }
        }
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
        }
    }

    private var retrySeatLoadKey: String? {
        guard isRetryableFailure, host != nil else { return nil }
        return post.rootId ?? post.id
    }

    private var shouldShowQuietFooter: Bool {
        isSpeaking
            || copyFeedback != nil
            || (post.conversationId != nil && isConversationAvailable)
            || (!isInThread && (threadStat?.replies ?? 0) == 0 && !isThreadResponding && onReply != nil)
            || onSpeak != nil
    }

    // MARK: - Body Content

    @ViewBuilder
    private var postBodyContent: some View {
        if let workerParentRunId = post.workerParentRunId {
            WorkersStartedCard(
                parentRunId: workerParentRunId,
                label: post.body,
                statuses: post.workerStatuses
            )
        } else {
            switch failureKind {
            case .replyFailed(let retryable):
                ReplyStatusCard(
                    heading: "Couldn’t reply",
                    message: PostFailure.detailMessage(from: post.body),
                    isPending: host?.isRetryPending(for: post) ?? false,
                    isRetryable: retryable,
                    canRetryDirectly: directRetryAction != nil,
                    canPickModel: host != nil,
                    onRetry: directRetryAction,
                    onPickModel: openRetryModelPicker
                )
            case .requestFailed:
                MarkdownContentView(
                    post.body,
                    collapsible: !isInThread,
                    resolveMediaURL: resolveMediaURL,
                    onOpenImage: onOpenImage
                )
                ReplyStatusCard(
                    heading: "Couldn’t reply",
                    message: "This request failed to complete.",
                    isPending: host?.isRetryPending(for: post) ?? false,
                    isRetryable: directRetryAction != nil || host != nil,
                    canRetryDirectly: directRetryAction != nil,
                    canPickModel: host != nil,
                    onRetry: directRetryAction,
                    onPickModel: openRetryModelPicker
                )
            case .none:
                MarkdownContentView(
                    post.body,
                    collapsible: !isInThread,
                    resolveMediaURL: resolveMediaURL,
                    onOpenImage: onOpenImage
                )
            }
        }
    }

    private var directRetryAction: (() async throws -> Void)? {
        if let host {
            guard let seed = host.resolvedSeedConfig(for: post, authorBuddy: authorBuddy) else {
                return nil
            }
            return {
                try await host.retryReply(post: post, config: seed)
            }
        }
        if let onRetry {
            return {
                onRetry()
            }
        }
        return nil
    }

    // MARK: - Avatar & Header

    @ViewBuilder
    private var avatarView: some View {
        let content = Group {
            if isOwner {
                AvatarView.owner(size: 36)
            } else if let authorBuddy {
                AvatarView(buddy: authorBuddy, size: 36)
            } else {
                AvatarView(
                    id: post.author.actorKey,
                    name: authorName,
                    size: 36
                )
            }
        }
        if !isOwner, let buddyId = post.author.buddyId {
            Button {
                Haptics.selection()
                openDestination(.buddy(id: buddyId))
            } label: {
                content
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open \(authorName)")
        } else {
            content
        }
    }

    private var headerRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            if !isOwner, let buddyId = post.author.buddyId {
                Button {
                    Haptics.selection()
                    openDestination(.buddy(id: buddyId))
                } label: {
                    Text(authorName)
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(theme.textBright)
                        .lineLimit(1)
                }
                .buttonStyle(.plain)
                .accessibilityHint("Opens Buddy profile")
            } else {
                Text(authorName)
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(theme.textBright)
                    .lineLimit(1)
            }

            if let conversationId = post.conversationId {
                instanceTag(conversationId: conversationId)
            }

            RelativeTimestampText(isoString: post.createdAt)

            if isEdited {
                editedMark
            }

            if showBroadcastMeta {
                broadcastMetaButton
            }

            if let purposeLabel {
                purposePill(purposeLabel)
            }

            if showsRequestBadge, let badge = PostRequestBadge.from(post.request) {
                let tint = requestTint(for: badge)
                Text(badge.label)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(tint)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(tint.opacity(0.15), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            }

            Spacer(minLength: 0)
        }
    }

    private var continuationMetaRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            if isEdited {
                editedMark
            }
            if showBroadcastMeta {
                broadcastMetaButton
            }
            if let purposeLabel {
                purposePill(purposeLabel)
            }
            Spacer(minLength: 0)
        }
    }

    private var editedMark: some View {
        Text("· edited")
            .font(.caption2)
            .foregroundStyle(theme.textMuted)
            .help(editedTooltip)
            .accessibilityLabel(editedTooltip)
    }

    private var broadcastMetaButton: some View {
        Button {
            Haptics.selection()
            onOpenThread?()
        } label: {
            Text("replied to a thread")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(theme.textMuted)
                .underline(onOpenThread != nil)
        }
        .buttonStyle(.plain)
        .disabled(onOpenThread == nil)
    }

    private func purposePill(_ label: String) -> some View {
        Text(label)
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(theme.aiBright)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(theme.ai.opacity(0.14), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
    }

    @ViewBuilder
    private func instanceTag(conversationId: String) -> some View {
        let label = "conv \(String(conversationId.prefix(8)))"
        let tooltip = host?.conversationTooltip(for: conversationId) ?? "Open conversation \(String(conversationId.prefix(8)))"
        if isConversationAvailable {
            Button {
                Haptics.selection()
                openDestination(.conversation(id: conversationId))
            } label: {
                Text(label)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(theme.textMuted)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(theme.elevSurface1, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            }
            .buttonStyle(.plain)
            .help(tooltip)
            .accessibilityLabel(tooltip)
        } else {
            Text(label)
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(theme.textMuted.opacity(0.75))
                .padding(.horizontal, 5)
                .padding(.vertical, 1.5)
                .background(theme.elevSurface1.opacity(0.6), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                .help(tooltip)
        }
    }

    // MARK: - Reactions

    private var reactionsStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(reactionGroups) { group in
                    Button {
                        guard canReact else { return }
                        Haptics.selection()
                        triggerReaction(emoji: group.emoji, currentlyActive: group.isOwnerActive)
                    } label: {
                        HStack(spacing: 4) {
                            Text(group.emoji)
                                .font(.caption)
                            Text("\(group.count)")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(group.isOwnerActive ? theme.textBright : theme.textSecondary)
                                .monospacedDigit()
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .background(
                            group.isOwnerActive ? theme.bgHover : Color.clear,
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(
                                    group.isOwnerActive ? theme.borderEmphasis : theme.borderSubtle,
                                    lineWidth: 1
                                )
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(!canReact)
                    .accessibilityLabel("\(group.emoji) reaction, \(group.count)")
                }
            }
            .padding(.top, 2)
        }
    }

    // MARK: - Quiet Action Footer (Matches mobile-channels.css slim footer)

    private var quietActionFooter: some View {
        HStack(spacing: 14) {
            if let onSpeak {
                Button {
                    Haptics.impact(.light)
                    onSpeak()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: isSpeaking ? "waveform" : "speaker.wave.2")
                            .symbolEffect(.variableColor, isActive: isSpeaking)
                        if isSpeaking {
                            Text("Speaking")
                                .font(.caption2.weight(.semibold))
                        }
                    }
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(isSpeaking ? theme.primary : theme.textMuted.opacity(0.85))
                    .padding(.vertical, 2)
                    .padding(.horizontal, isSpeaking ? 7 : 0)
                    .background(isSpeaking ? theme.primarySoft : Color.clear, in: Capsule())
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isSpeaking ? "Stop reading aloud" : "Read aloud with Kokoro")
            }

            if let conversationId = post.conversationId, isConversationAvailable {
                Button {
                    Haptics.selection()
                    openDestination(.conversation(id: conversationId))
                } label: {
                    Image(systemName: "eye")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(theme.textMuted.opacity(0.85))
                        .padding(.vertical, 2)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open the conversation")
            }

            if !isInThread, (threadStat?.replies ?? 0) == 0, !isThreadResponding, let onReply {
                Button {
                    Haptics.impact(.light)
                    onReply()
                } label: {
                    Text("Reply")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(theme.textMuted.opacity(0.85))
                        .padding(.vertical, 2)
                }
                .buttonStyle(.plain)
            }

            if let copyFeedback {
                HStack(spacing: 3) {
                    Image(systemName: "checkmark")
                    Text(copyFeedback)
                }
                .font(.caption2.weight(.semibold))
                .foregroundStyle(theme.success)
            }

            Spacer(minLength: 0)
        }
        .padding(.top, 1)
    }

    // MARK: - Thread Footer

    private func threadFooter(stat: ThreadStat) -> some View {
        Button {
            Haptics.selection()
            onOpenThread?()
        } label: {
            HStack(spacing: 7) {
                Text(stat.replies == 1 ? "1 reply" : "\(stat.replies) replies")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(theme.user)
                    .monospacedDigit()

                Text("·")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(theme.textMuted.opacity(0.75))

                RelativeTimestampText(isoString: stat.lastReplyAt)
                    .foregroundStyle(theme.textMuted)

                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(theme.textMuted)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .buddiesElevation(.level1, cornerRadius: 8, showBorder: true, borderColor: theme.borderSubtle)
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(onOpenThread == nil)
        .padding(.top, 3)
    }

    private var openThreadFooter: some View {
        Button {
            Haptics.selection()
            onOpenThread?()
        } label: {
            HStack(spacing: 6) {
                Text("Open thread")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(theme.user)
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(theme.textMuted)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .buddiesElevation(.level1, cornerRadius: 8, showBorder: true, borderColor: theme.borderSubtle)
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .padding(.top, 3)
    }

    // MARK: - Context Menu

    @ViewBuilder
    private var contextMenuItems: some View {
        Button {
            copyText(post.body, feedback: "Copied")
        } label: {
            Label("Copy Text", systemImage: "doc.on.doc")
        }

        if let host {
            Button {
                copyText(host.permalink(for: post), feedback: "Link copied")
            } label: {
                Label("Copy Link", systemImage: "link")
            }
        }

        if let conversationId = post.conversationId, isConversationAvailable {
            Button {
                openDestination(.conversation(id: conversationId))
            } label: {
                Label("Open Conversation", systemImage: "eye")
            }
        }

        if let onSpeak {
            Button {
                onSpeak()
            } label: {
                Label(
                    isSpeaking ? "Stop Reading" : "Read Aloud",
                    systemImage: isSpeaking ? "speaker.slash" : "speaker.wave.2"
                )
            }
        }

        if let onOpenThread {
            Button {
                onOpenThread()
            } label: {
                Label("Reply in Thread", systemImage: "bubble.left.and.text.bubble.right")
            }
        } else if let onReply {
            Button {
                onReply()
            } label: {
                Label("Reply", systemImage: "arrowshape.turn.up.left")
            }
        }

        if canReact {
            Menu("Quick React") {
                ForEach(Self.quickReactions, id: \.self) { emoji in
                    let active = isOwnerReacted(emoji)
                    Button {
                        triggerReaction(emoji: emoji, currentlyActive: active)
                    } label: {
                        HStack {
                            Text(emoji)
                            if active {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }

            Button {
                showEmojiPicker = true
            } label: {
                Label("Add Reaction…", systemImage: "face.smiling")
            }
        }

        if isRetryableFailure {
            if host != nil {
                Button {
                    openRetryModelPicker()
                } label: {
                    Label("Retry with model…", systemImage: "arrow.clockwise")
                }
            } else if let onRetry {
                Button {
                    onRetry()
                } label: {
                    Label("Retry", systemImage: "arrow.clockwise")
                }
            }
        }

        if canEdit, let onEdit {
            Button {
                onEdit()
            } label: {
                Label("Edit", systemImage: "pencil")
            }
        }
    }

    // MARK: - Helpers

    private func openRetryModelPicker() {
        guard let host else { return }
        let rootId = post.rootId ?? post.id
        if case .idle = host.seats(for: rootId) { host.loadSeats(rootId: rootId) }
        if case .failed = host.seats(for: rootId) { host.loadSeats(rootId: rootId) }
        showRetryModelSheet = true
    }

    private func isOwnerReacted(_ emoji: String) -> Bool {
        let ownerKey = Actor.owner.actorKey
        return post.reactions?.contains { $0.emoji == emoji && $0.actorKey == ownerKey } ?? false
    }

    private func triggerReaction(emoji: String, currentlyActive: Bool) {
        reactionError = nil
        if let host {
            Task {
                do {
                    try await host.toggleReaction(post: post, emoji: emoji, currentlyActive: currentlyActive)
                    if !currentlyActive {
                        EmojiUsageStore.shared.recordUse(emoji)
                    }
                } catch {
                    reactionError = error.localizedDescription
                }
            }
        } else if let onReact {
            if !currentlyActive {
                EmojiUsageStore.shared.recordUse(emoji)
            }
            onReact(emoji, currentlyActive)
        }
    }

    private func copyText(_ text: String, feedback: String) {
        ClipboardHelper.copy(text)
        Haptics.notification(.success)
        copyFeedback = feedback
        copyResetTask?.cancel()
        copyResetTask = Task {
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            copyFeedback = nil
        }
    }

    private func requestTint(for badge: PostRequestBadge) -> Color {
        switch badge {
        case .awaiting: theme.warning
        case .answered: theme.success
        case .failed: theme.danger
        case .cancelled: theme.textMuted
        case .unknown: theme.textSecondary
        }
    }
}

// MARK: - Elevated Day Separator Pill (Matches desktop .channel-browser-day)

/// Centered elevated date pill over a subtle hairline rule (`--elev-surface-1` + `--elev-1`),
/// matching desktop's `.channel-browser-day` in `ChannelBrowser.css`.
struct ChannelDaySeparator: View {
    @Environment(\.buddiesTheme) private var theme
    let date: Date

    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "EEEE, MMMM d"
        return f
    }()

    private var label: String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return "Today" }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        return Self.formatter.string(from: date)
    }

    var body: some View {
        ZStack {
            Rectangle()
                .fill(theme.borderSubtle)
                .frame(height: 1)

            Text(label)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(theme.textSecondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .buddiesElevation(.level1, cornerRadius: BuddiesTheme.Radius.pill)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}
