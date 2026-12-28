import BuddiesWire
import SwiftUI

/// Slack/iOS-native channel or thread post row with avatar, markdown body, emoji reactions,
/// always-visible compact action row (including 1-tap Kokoro Speak), and thread footer
/// rendered strictly outside any message fold.
public struct PostRowView: View {
    private static let quickReactions = ["👍", "👀", "🔥", "✅", "❤️", "🎉"]

    private struct ReactionGroup: Identifiable {
        let emoji: String
        let count: Int
        let isOwnerActive: Bool

        var id: String { emoji }
    }

    private let post: Post
    private let authorName: String
    private let authorBuddy: Buddy?
    private let isOwner: Bool
    private let threadStat: ThreadStat?
    private let isInThread: Bool
    private let resolveMediaURL: ((String) -> URL?)?
    private let isSpeaking: Bool
    private let onReply: (() -> Void)?
    private let onOpenThread: (() -> Void)?
    private let onReact: ((_ emoji: String, _ currentlyActive: Bool) -> Void)?
    private let onSpeak: (() -> Void)?
    private let onRetry: (() -> Void)?
    private let onEdit: (() -> Void)?
    private let onOpenImage: ((_ url: URL, _ alt: String) -> Void)?

    @State private var didCopy = false
    @State private var copyResetTask: Task<Void, Never>?

    public init(
        post: Post,
        authorName: String,
        authorBuddy: Buddy?,
        isOwner: Bool,
        threadStat: ThreadStat? = nil,
        isInThread: Bool = false,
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
        self.threadStat = threadStat
        self.isInThread = isInThread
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

    private var isEdited: Bool {
        (post.editRevision ?? 0) > 1
    }

    private var isRequestFailed: Bool {
        if case .failed = post.request { return true }
        return false
    }

    public var body: some View {
        HStack(alignment: .top, spacing: BuddiesTheme.Spacing.md) {
            avatarView

            VStack(alignment: .leading, spacing: 6) {
                headerRow

                // Message body (collapsible only in channel feeds, never hiding actions or thread footer)
                MarkdownContentView(
                    post.body,
                    collapsible: !isInThread,
                    resolveMediaURL: resolveMediaURL,
                    onOpenImage: onOpenImage
                )

                // Interactive emoji reactions strip
                if !reactionGroups.isEmpty || onReact != nil {
                    reactionsStrip
                }

                // Always-visible compact action row (outside any message fold)
                actionRow

                // Thread footer strictly outside any message fold (AGENTS.md / c262968)
                if !isInThread, let stat = threadStat, stat.replies > 0 {
                    threadFooter(stat: stat)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, BuddiesTheme.Spacing.lg)
        .padding(.vertical, BuddiesTheme.Spacing.md)
        .contentShape(Rectangle())
        .contextMenu {
            contextMenuItems
        }
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
        }
    }

    // MARK: - Avatar & Header

    @ViewBuilder
    private var avatarView: some View {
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

    private var headerRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(authorName)
                .font(.subheadline.weight(.bold))
                .foregroundStyle(BuddiesTheme.textPrimary)
                .lineLimit(1)

            RelativeTimestampText(isoString: post.createdAt)

            if isEdited {
                Text("(edited)")
                    .font(.caption2)
                    .foregroundStyle(BuddiesTheme.textTertiary)
            }

            if let badge = Self.requestBadge(for: post.request) {
                Text(badge.label)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(badge.tint)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(badge.tint.opacity(0.13), in: Capsule())
            }

            Spacer(minLength: 0)
        }
    }

    // MARK: - Reactions

    private var reactionsStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(reactionGroups) { group in
                    Button {
                        guard let onReact else { return }
                        Haptics.selection()
                        onReact(group.emoji, group.isOwnerActive)
                    } label: {
                        HStack(spacing: 4) {
                            Text(group.emoji)
                                .font(.caption)
                            Text("\(group.count)")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(group.isOwnerActive ? BuddiesTheme.accent : BuddiesTheme.textSecondary)
                                .monospacedDigit()
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            group.isOwnerActive ? BuddiesTheme.accentSoft : BuddiesTheme.codeBackground,
                            in: Capsule()
                        )
                        .overlay {
                            Capsule()
                                .strokeBorder(
                                    group.isOwnerActive ? BuddiesTheme.accent.opacity(0.45) : BuddiesTheme.hairline,
                                    lineWidth: 1
                                )
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(onReact == nil)
                    .accessibilityLabel("\(group.emoji) reaction, \(group.count)")
                }

                if let onReact {
                    Menu {
                        ForEach(Self.quickReactions, id: \.self) { emoji in
                            let currentlyActive = isOwnerReacted(emoji)
                            Button {
                                Haptics.selection()
                                onReact(emoji, currentlyActive)
                            } label: {
                                HStack {
                                    Text(emoji)
                                    if currentlyActive {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    } label: {
                        Image(systemName: "face.smiling")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(BuddiesTheme.textSecondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(BuddiesTheme.codeBackground, in: Capsule())
                            .overlay {
                                Capsule().strokeBorder(BuddiesTheme.hairline, lineWidth: 1)
                            }
                    }
                    .accessibilityLabel("Add reaction")
                }
            }
            .padding(.vertical, 1)
        }
    }

    // MARK: - Action Row

    private var actionRow: some View {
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
                    .font(.caption.weight(.medium))
                    .foregroundStyle(isSpeaking ? BuddiesTheme.accent : BuddiesTheme.textTertiary)
                    .padding(.vertical, 3)
                    .padding(.horizontal, isSpeaking ? 7 : 2)
                    .background(isSpeaking ? BuddiesTheme.accentSoft : Color.clear, in: Capsule())
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isSpeaking ? "Stop reading aloud" : "Read aloud with Kokoro")
            }

            if let onReply {
                actionButton(icon: "arrowshape.turn.up.left", label: "Reply") {
                    onReply()
                }
            }

            if !isInThread, let onOpenThread, (threadStat?.replies ?? 0) == 0 {
                actionButton(icon: "bubble.left.and.text.bubble.right", label: "Thread") {
                    onOpenThread()
                }
            }

            Button(action: copyPostBody) {
                HStack(spacing: 3) {
                    Image(systemName: didCopy ? "checkmark" : "doc.on.doc")
                    if didCopy {
                        Text("Copied")
                            .font(.caption2.weight(.medium))
                    }
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(didCopy ? BuddiesTheme.success : BuddiesTheme.textTertiary)
                .padding(.vertical, 3)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(didCopy ? "Copied" : "Copy message")

            if isRequestFailed, let onRetry {
                actionButton(
                    icon: "arrow.clockwise",
                    label: "Retry",
                    tint: BuddiesTheme.danger
                ) {
                    onRetry()
                }
            }

            if isOwner, let onEdit {
                actionButton(icon: "pencil", label: "Edit") {
                    onEdit()
                }
            }

            Spacer(minLength: 0)
        }
        .padding(.top, 2)
    }

    private func actionButton(
        icon: String,
        label: String,
        tint: Color = BuddiesTheme.textTertiary,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            Haptics.impact(.light)
            action()
        } label: {
            HStack(spacing: 3) {
                Image(systemName: icon)
                Text(label)
                    .font(.caption2.weight(.medium))
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(tint)
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    // MARK: - Thread Footer

    private func threadFooter(stat: ThreadStat) -> some View {
        Button {
            Haptics.selection()
            onOpenThread?()
        } label: {
            HStack(spacing: BuddiesTheme.Spacing.sm) {
                Image(systemName: "bubble.left.and.text.bubble.right.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(BuddiesTheme.accent)

                Text(stat.replies == 1 ? "1 reply" : "\(stat.replies) replies")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(BuddiesTheme.accent)

                Text("· Last reply")
                    .font(.caption)
                    .foregroundStyle(BuddiesTheme.textSecondary)

                RelativeTimestampText(isoString: stat.lastReplyAt)

                Spacer(minLength: 4)

                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(BuddiesTheme.textTertiary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(BuddiesTheme.accentSoft.opacity(0.65), in: RoundedRectangle(cornerRadius: BuddiesTheme.Radius.sm, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: BuddiesTheme.Radius.sm, style: .continuous)
                    .strokeBorder(BuddiesTheme.accent.opacity(0.2), lineWidth: 1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(onOpenThread == nil)
        .padding(.top, 2)
    }

    // MARK: - Context Menu

    @ViewBuilder
    private var contextMenuItems: some View {
        Button {
            copyPostBody()
        } label: {
            Label("Copy Text", systemImage: "doc.on.doc")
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

        if let onReact {
            Menu("Quick React") {
                ForEach(Self.quickReactions, id: \.self) { emoji in
                    let active = isOwnerReacted(emoji)
                    Button {
                        onReact(emoji, active)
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
        }

        if isRequestFailed, let onRetry {
            Button {
                onRetry()
            } label: {
                Label("Retry", systemImage: "arrow.clockwise")
            }
        }

        if isOwner, let onEdit {
            Button {
                onEdit()
            } label: {
                Label("Edit", systemImage: "pencil")
            }
        }
    }

    // MARK: - Helpers

    private func isOwnerReacted(_ emoji: String) -> Bool {
        let ownerKey = Actor.owner.actorKey
        return post.reactions?.contains { $0.emoji == emoji && $0.actorKey == ownerKey } ?? false
    }

    private func copyPostBody() {
        ClipboardHelper.copy(post.body)
        Haptics.notification(.success)
        didCopy = true
        copyResetTask?.cancel()
        copyResetTask = Task {
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            didCopy = false
        }
    }

    private static func requestBadge(for state: RequestState) -> (label: String, tint: Color)? {
        switch state {
        case .none:
            return nil
        case .awaiting:
            return ("Request", BuddiesTheme.warning)
        case .answered:
            return ("Answered", BuddiesTheme.success)
        case .failed:
            return ("Failed", BuddiesTheme.danger)
        case .cancelled:
            return ("Cancelled", BuddiesTheme.textTertiary)
        case .unknown(let raw):
            return (raw.capitalized, BuddiesTheme.textSecondary)
        }
    }
}
