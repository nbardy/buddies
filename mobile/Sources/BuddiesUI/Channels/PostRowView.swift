import BuddiesWire
import SwiftUI

/// Desktop-unified Slack/Channels post row (`ChannelBrowser.css`):
/// - Glowing rounded-square Buddy sigil (collapsed on continuation posts)
/// - Crisp `15pt` reading typography with zero divider clutter
/// - Reactions strip rendered only when reactions exist
/// - Thread footer rendered strictly outside any message fold
/// - Quiet compact speak/reply affordance (full react/edit/copy/retry in context menu)
public struct PostRowView: View {
    private static let quickReactions = ["👍", "👀", "🔥", "✅", "❤️", "🎉"]

    private struct ReactionGroup: Identifiable {
        let emoji: String
        let count: Int
        let isOwnerActive: Bool

        var id: String { emoji }
    }

    @Environment(\.buddiesTheme) private var theme

    private let post: Post
    private let authorName: String
    private let authorBuddy: Buddy?
    private let isOwner: Bool
    private let isContinuation: Bool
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
        isContinuation: Bool = false,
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
        self.isContinuation = isContinuation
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
                }

                // Message body (collapsible only in channel feeds, never hiding actions or thread footer)
                MarkdownContentView(
                    post.body,
                    collapsible: !isInThread,
                    resolveMediaURL: resolveMediaURL,
                    onOpenImage: onOpenImage
                )

                // Existing reactions strip (shown only when reactions exist — zero empty chrome)
                if !reactionGroups.isEmpty {
                    reactionsStrip
                }

                // Thread footer strictly outside any message fold (AGENTS.md / c262968)
                if !isInThread, let stat = threadStat, stat.replies > 0 {
                    threadFooter(stat: stat)
                }

                // Quiet, slim utility footer (Speak / Reply / Retry if failed)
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
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
        }
    }

    private var shouldShowQuietFooter: Bool {
        isSpeaking || isRequestFailed || (!isInThread && (threadStat?.replies ?? 0) == 0 && onReply != nil) || onSpeak != nil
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
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Text(authorName)
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(theme.textBright)
                .lineLimit(1)

            if let purpose = post.purpose, !purpose.isEmpty {
                Text(purpose)
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(theme.aiBright)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(theme.ai.opacity(0.14), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            }

            RelativeTimestampText(isoString: post.createdAt)

            if isEdited {
                Text("(edited)")
                    .font(.caption2)
                    .foregroundStyle(theme.textMuted)
            }

            if let badge = requestBadge(for: post.request) {
                Text(badge.label)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(badge.tint)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(badge.tint.opacity(0.15), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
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
                    .disabled(onReact == nil)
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

            if !isInThread, (threadStat?.replies ?? 0) == 0, let onReply {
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

            if isRequestFailed, let onRetry {
                Button {
                    Haptics.impact(.light)
                    onRetry()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.clockwise")
                        Text("Retry")
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(theme.danger)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(theme.dangerSoft, in: Capsule())
                }
                .buttonStyle(.plain)
            }

            if didCopy {
                HStack(spacing: 3) {
                    Image(systemName: "checkmark")
                    Text("Copied")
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

    private func requestBadge(for state: RequestState) -> (label: String, tint: Color)? {
        switch state {
        case .none:
            return nil
        case .awaiting:
            return ("Request", theme.warning)
        case .answered:
            return ("Answered", theme.success)
        case .failed:
            return ("Failed", theme.danger)
        case .cancelled:
            return ("Cancelled", theme.textMuted)
        case .unknown(let raw):
            return (raw.capitalized, theme.textSecondary)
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
