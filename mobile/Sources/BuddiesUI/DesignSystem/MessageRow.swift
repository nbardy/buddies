import BuddiesCore
import BuddiesWire
import SwiftUI

// Pattern: one-definition (docs/patterns.md#one-definition)
// Channels, Threads, Task comments, and DM/Conversations all render messages through this
// single flat Slack-style row chrome (36pt avatar column, 15pt bold header, flat body on the
// pane canvas with zero nested card boxes, and a quiet inline action footer).

/// Shared layout metrics for ``MessageRowView`` and aligned secondary rows (e.g. responding strips).
public enum MessageRowMetrics {
    public static let avatarSize: CGFloat = 36
    public static let columnSpacing: CGFloat = 12
    public static let horizontalPadding: CGFloat = 16
    public static let contentLeadingInset: CGFloat = horizontalPadding + avatarSize + columnSpacing
}

/// Unified flat message row shared by Channels (`PostRowView`) and DMs/Conversations
/// (`ConversationDetailView`). Keeps avatar alignment, header typography, continuation
/// indentation, and padding identical across every message surface.
public struct MessageRowView<
    Avatar: View,
    Header: View,
    BodyContent: View,
    Footer: View
>: View {
    private let isContinuation: Bool
    private let avatar: Avatar
    private let header: Header
    private let bodyContent: BodyContent
    private let footer: Footer

    public init(
        isContinuation: Bool = false,
        @ViewBuilder avatar: () -> Avatar,
        @ViewBuilder header: () -> Header,
        @ViewBuilder body: () -> BodyContent,
        @ViewBuilder footer: () -> Footer
    ) {
        self.isContinuation = isContinuation
        self.avatar = avatar()
        self.header = header()
        self.bodyContent = body()
        self.footer = footer()
    }

    public var body: some View {
        HStack(alignment: .top, spacing: MessageRowMetrics.columnSpacing) {
            if isContinuation {
                Color.clear
                    .frame(width: MessageRowMetrics.avatarSize, height: 1)
            } else {
                avatar
                    .frame(width: MessageRowMetrics.avatarSize, height: MessageRowMetrics.avatarSize)
                    .padding(.top, 2)
            }

            VStack(alignment: .leading, spacing: 5) {
                header
                bodyContent
                footer
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, MessageRowMetrics.horizontalPadding)
        .padding(.top, isContinuation ? 3 : 12)
        .padding(.bottom, isContinuation ? 3 : 5)
        .contentShape(Rectangle())
    }
}

extension MessageRowView where Footer == EmptyView {
    public init(
        isContinuation: Bool = false,
        @ViewBuilder avatar: () -> Avatar,
        @ViewBuilder header: () -> Header,
        @ViewBuilder body: () -> BodyContent
    ) {
        self.init(
            isContinuation: isContinuation,
            avatar: avatar,
            header: header,
            body: body,
            footer: { EmptyView() }
        )
    }
}

// MARK: - Unified Message Subcomponents

/// Standard 36pt message avatar, optionally tappable to open a Buddy's profile.
struct MessageAvatarView: View {
    @Environment(\.openDestination) private var openDestination

    let isOwner: Bool
    let buddy: Buddy?
    let fallbackId: String
    let fallbackName: String
    let tappableBuddyId: String?

    init(
        isOwner: Bool = false,
        buddy: Buddy? = nil,
        fallbackId: String,
        fallbackName: String,
        tappableBuddyId: String? = nil
    ) {
        self.isOwner = isOwner
        self.buddy = buddy
        self.fallbackId = fallbackId
        self.fallbackName = fallbackName
        self.tappableBuddyId = tappableBuddyId
    }

    var body: some View {
        let avatar = Group {
            if isOwner {
                AvatarView.owner(size: MessageRowMetrics.avatarSize)
            } else if let buddy {
                AvatarView(buddy: buddy, size: MessageRowMetrics.avatarSize)
            } else {
                AvatarView(
                    id: fallbackId,
                    name: fallbackName,
                    size: MessageRowMetrics.avatarSize
                )
            }
        }

        if !isOwner, let buddyId = tappableBuddyId {
            Button {
                Haptics.selection()
                openDestination(.buddy(id: buddyId))
            } label: {
                avatar
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open \(fallbackName)")
        } else {
            avatar
        }
    }
}

/// Standard 15pt bold author name, optionally tappable to open a Buddy's profile.
struct MessageAuthorLabel: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.openDestination) private var openDestination

    let name: String
    let tappableBuddyId: String?

    init(_ name: String, tappableBuddyId: String? = nil) {
        self.name = name
        self.tappableBuddyId = tappableBuddyId
    }

    var body: some View {
        let text = Text(name)
            .font(.subheadline.bold())
            .foregroundStyle(theme.textBright)
            .lineLimit(1)

        if let buddyId = tappableBuddyId {
            Button {
                Haptics.selection()
                openDestination(.buddy(id: buddyId))
            } label: {
                text
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens Buddy profile")
        } else {
            text
        }
    }
}

/// Quiet inline read-aloud toggle shared by Channel posts and DM replies.
struct MessageSpeakButton: View {
    @Environment(\.buddiesTheme) private var theme

    let isSpeaking: Bool
    let action: () -> Void

    var body: some View {
        Button {
            Haptics.impact(.light)
            action()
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
        .accessibilityLabel(isSpeaking ? "Stop reading aloud" : "Read aloud")
    }
}

/// Compact transient copy confirmation (`✓ Copied` / `✓ Link copied`).
struct MessageCopyFeedbackLabel: View {
    @Environment(\.buddiesTheme) private var theme
    let text: String

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "checkmark")
            Text(text)
        }
        .font(.caption2.weight(.semibold))
        .foregroundStyle(theme.success)
    }
}

/// Shared Copy + Read Aloud context-menu buttons for flat message rows.
struct MessageTextContextMenuItems: View {
    let text: String
    let isSpeaking: Bool
    let onCopy: () -> Void
    let onToggleSpeak: (() -> Void)?

    private var hasText: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        if hasText {
            Button(action: onCopy) {
                Label("Copy Text", systemImage: "doc.on.doc")
            }
            if let onToggleSpeak {
                Button(action: onToggleSpeak) {
                    Label(
                        isSpeaking ? "Stop Reading" : "Read Aloud",
                        systemImage: isSpeaking ? "speaker.slash" : "speaker.wave.2"
                    )
                }
            }
        }
    }
}

/// A post and a transcript entry get the same author, clock, and baseline.
struct MessageHeader<Metadata: View>: View {
    let name: String
    let buddyId: String?
    let time: RelativeTimestampText
    @ViewBuilder let metadata: Metadata

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            MessageAuthorLabel(name, tappableBuddyId: buddyId)
            time
            metadata
            Spacer(minLength: 0)
        }
    }
}

/// Keep buttons together at normal sizes and stack them before either title wraps.
struct MessageRetryActions<Actions: View>: View {
    @Environment(\.buddiesTheme) private var theme
    @ViewBuilder let actions: Actions

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: BuddiesTheme.Spacing.lg) { actions }
            VStack(alignment: .leading, spacing: 0) { actions }
        }
        .buttonStyle(.borderless)
        .fontWeight(.semibold)
        .tint(theme.primary)
    }
}

/// Activity is subordinate to the message it belongs to, including worker launches.
struct MessageActivity: View {
    @Environment(\.buddiesTheme) private var theme
    let title: String
    var expanded = false
    let action: () -> Void

    var body: some View {
        Button {
            Haptics.selection()
            action()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .font(.caption2.bold()).frame(width: 12)
                Text(title).font(.footnote).multilineTextAlignment(.leading)
            }
            .foregroundStyle(theme.textSecondary)
            .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Day separator

/// The feed clock uses the same date break across surfaces.
struct DaySeparatorView: View {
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
        HStack(spacing: 12) {
            HairlineDivider(thickness: 1)
            Text(label)
                .font(.caption.weight(.semibold))
                .foregroundStyle(theme.textSecondary)
                .fixedSize(horizontal: true, vertical: false)
            HairlineDivider(thickness: 1)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }
}
