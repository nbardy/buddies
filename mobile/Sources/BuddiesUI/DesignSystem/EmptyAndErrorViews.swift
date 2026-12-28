import BuddiesCore
import BuddiesWire
import SwiftUI

// MARK: - Connection Banner

/// Compact top status banner displaying WebSocket connectivity issues.
/// Hidden automatically when `state == .connected`.
public struct ConnectionBannerView: View {
    @Environment(\.buddiesTheme) private var theme
    public let state: WebSocketConnectionState
    public let onReconnect: () -> Void

    public init(state: WebSocketConnectionState, onReconnect: @escaping () -> Void) {
        self.state = state
        self.onReconnect = onReconnect
    }

    public var body: some View {
        Group {
            if let presentation = Self.presentation(for: state) {
                HStack(spacing: BuddiesTheme.Spacing.sm) {
                    if presentation.showsSpinner {
                        ProgressView()
                            .controlSize(.small)
                            .tint(presentation.tint)
                    } else {
                        Image(systemName: presentation.icon)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(presentation.tint)
                    }

                    Text(presentation.message)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(BuddiesTheme.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: BuddiesTheme.Spacing.xs)

                    if let actionTitle = presentation.actionTitle {
                        Button {
                            Haptics.impact(.light)
                            onReconnect()
                        } label: {
                            Text(actionTitle)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(presentation.tint)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(presentation.tint.opacity(0.14), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, BuddiesTheme.Spacing.lg)
                .padding(.vertical, BuddiesTheme.Spacing.sm)
                .background(presentation.background)
                .overlay(alignment: .bottom) {
                    Rectangle()
                        .fill(BuddiesTheme.hairline)
                        .frame(height: 1)
                }
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.22), value: state)
    }

    private struct BannerPresentation {
        let icon: String
        let message: String
        let tint: Color
        let background: Color
        let showsSpinner: Bool
        let actionTitle: String?
    }

    private static func presentation(for state: WebSocketConnectionState) -> BannerPresentation? {
        switch state {
        case .connected:
            return nil
        case .connecting:
            return BannerPresentation(
                icon: "arrow.triangle.2.circlepath",
                message: "Connecting…",
                tint: BuddiesTheme.accent,
                background: BuddiesTheme.accentSoft,
                showsSpinner: true,
                actionTitle: nil
            )
        case .reconnecting(let attempt):
            let message = attempt > 1 ? "Reconnecting… (attempt \(attempt))" : "Reconnecting…"
            return BannerPresentation(
                icon: "arrow.triangle.2.circlepath",
                message: message,
                tint: BuddiesTheme.warning,
                background: BuddiesTheme.warning.opacity(0.13),
                showsSpinner: true,
                actionTitle: "Retry"
            )
        case .disconnected:
            return BannerPresentation(
                icon: "wifi.slash",
                message: "Disconnected from server",
                tint: BuddiesTheme.danger,
                background: BuddiesTheme.danger.opacity(0.12),
                showsSpinner: false,
                actionTitle: "Reconnect"
            )
        case .protocolOutdated(let serverVersion):
            return BannerPresentation(
                icon: "exclamationmark.triangle.fill",
                message: "App update required (server v\(serverVersion))",
                tint: BuddiesTheme.warning,
                background: BuddiesTheme.warning.opacity(0.14),
                showsSpinner: false,
                actionTitle: nil
            )
        case .authFailed:
            return BannerPresentation(
                icon: "lock.slash.fill",
                message: "Authentication failed — check your access key",
                tint: BuddiesTheme.danger,
                background: BuddiesTheme.danger.opacity(0.13),
                showsSpinner: false,
                actionTitle: "Reconnect"
            )
        }
    }
}

// MARK: - Empty State

/// Clean centered empty-state view with optional primary action button.
public struct EmptyStateView: View {
    @Environment(\.buddiesTheme) private var theme
    public let icon: String
    public let title: String
    public let message: String
    public let actionTitle: String?
    public let action: (() -> Void)?

    public init(
        icon: String,
        title: String,
        message: String,
        actionTitle: String? = nil,
        action: (() -> Void)? = nil
    ) {
        self.icon = icon
        self.title = title
        self.message = message
        self.actionTitle = actionTitle
        self.action = action
    }

    public var body: some View {
        VStack(spacing: BuddiesTheme.Spacing.md) {
            ZStack {
                Circle()
                    .fill(BuddiesTheme.accentSoft)
                    .frame(width: 60, height: 60)

                Image(systemName: icon)
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(BuddiesTheme.accent)
            }

            VStack(spacing: BuddiesTheme.Spacing.xs) {
                Text(title)
                    .font(BuddiesTheme.headlineFont)
                    .foregroundStyle(BuddiesTheme.textPrimary)
                    .multilineTextAlignment(.center)

                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(BuddiesTheme.textSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 300)
            }

            if let actionTitle, let action {
                Button {
                    Haptics.impact(.light)
                    action()
                } label: {
                    Text(actionTitle)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(theme.textOnAccent)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                        .background(theme.primary, in: Capsule())
                }
                .buttonStyle(.plain)
                .padding(.top, BuddiesTheme.Spacing.xs)
            }
        }
        .padding(BuddiesTheme.Spacing.xl)
        .frame(maxWidth: .infinity)
    }
}

// MARK: - Inline Error Card

/// Compact inline error message card with an optional retry action.
public struct InlineErrorCard: View {
    @Environment(\.buddiesTheme) private var theme
    public let message: String
    public let retryTitle: String
    public let onRetry: (() -> Void)?

    public init(
        message: String,
        retryTitle: String = "Retry",
        onRetry: (() -> Void)? = nil
    ) {
        self.message = message
        self.retryTitle = retryTitle
        self.onRetry = onRetry
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous)
        HStack(alignment: .center, spacing: BuddiesTheme.Spacing.md) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.title3)
                .foregroundStyle(BuddiesTheme.danger)

            Text(message)
                .font(.subheadline)
                .foregroundStyle(BuddiesTheme.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            if let onRetry {
                Button {
                    Haptics.impact(.light)
                    onRetry()
                } label: {
                    Text(retryTitle)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(BuddiesTheme.danger)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(BuddiesTheme.danger.opacity(0.14), in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(BuddiesTheme.Spacing.md)
        .background(BuddiesTheme.danger.opacity(0.08), in: shape)
        .overlay {
            shape.strokeBorder(BuddiesTheme.danger.opacity(0.24), lineWidth: 1)
        }
    }
}

// MARK: - Skeleton Loading Row

/// Shimmering placeholder row shown while channel or conversation feeds load.
public struct SkeletonRowView: View {
    @Environment(\.buddiesTheme) private var theme
    public let showsAvatar: Bool
    public let lineCount: Int

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shimmerPhase: CGFloat = -1

    public init(showsAvatar: Bool = true, lineCount: Int = 2) {
        self.showsAvatar = showsAvatar
        self.lineCount = max(1, min(lineCount, 4))
    }

    public var body: some View {
        HStack(alignment: .top, spacing: BuddiesTheme.Spacing.md) {
            if showsAvatar {
                Circle()
                    .fill(baseFill)
                    .frame(width: 36, height: 36)
            }

            VStack(alignment: .leading, spacing: 8) {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(baseFill)
                    .frame(width: 132, height: 12)

                if lineCount >= 2 {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(baseFill)
                        .frame(maxWidth: .infinity)
                        .frame(height: 11)
                }

                if lineCount >= 3 {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(baseFill)
                        .frame(width: 210, height: 11)
                }

                if lineCount >= 4 {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(baseFill)
                        .frame(width: 156, height: 11)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, BuddiesTheme.Spacing.sm)
        .overlay {
            if !reduceMotion {
                GeometryReader { proxy in
                    let width = max(proxy.size.width, 1)
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0.0),
                            .init(color: Color.white.opacity(0.28), location: 0.5),
                            .init(color: .clear, location: 1.0),
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(width: width * 0.7)
                    .offset(x: shimmerPhase * width * 1.4)
                }
                .mask {
                    skeletonMask
                }
                .allowsHitTesting(false)
            }
        }
        .onAppear {
            guard !reduceMotion else { return }
            shimmerPhase = -0.8
            withAnimation(.linear(duration: 1.35).repeatForever(autoreverses: false)) {
                shimmerPhase = 1.0
            }
        }
        .accessibilityHidden(true)
    }

    private var baseFill: Color {
        BuddiesTheme.textTertiary.opacity(0.18)
    }

    private var skeletonMask: some View {
        HStack(alignment: .top, spacing: BuddiesTheme.Spacing.md) {
            if showsAvatar {
                Circle().frame(width: 36, height: 36)
            }
            VStack(alignment: .leading, spacing: 8) {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .frame(width: 132, height: 12)
                if lineCount >= 2 {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .frame(maxWidth: .infinity)
                        .frame(height: 11)
                }
                if lineCount >= 3 {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .frame(width: 210, height: 11)
                }
                if lineCount >= 4 {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .frame(width: 156, height: 11)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, BuddiesTheme.Spacing.sm)
    }
}

// MARK: - Relative Timestamp

/// Compact self-updating timestamp label accepting `Date`, ISO-8601 strings, or epoch millis.
public struct RelativeTimestampText: View {
    @Environment(\.buddiesTheme) private var theme
    public enum Style: Sendable, Equatable {
        case compact
        case relative
    }

    public let date: Date?
    public let fallbackText: String
    public let style: Style

    public init(date: Date, style: Style = .compact) {
        self.date = date
        self.fallbackText = ""
        self.style = style
    }

    public init(isoString: String, style: Style = .compact) {
        self.date = BuddiesDateCoding.parseISO8601(isoString)
        self.fallbackText = isoString
        self.style = style
    }

    public init(epochMillis: Double, style: Style = .compact) {
        self.date = BuddiesDateCoding.parseEpochMillis(epochMillis)
        self.fallbackText = ""
        self.style = style
    }

    public var body: some View {
        if let date {
            TimelineView(.periodic(from: .now, by: 60)) { context in
                Text(Self.formatted(date, relativeTo: context.date, style: style))
                    .font(BuddiesTheme.captionFont)
                    .foregroundStyle(BuddiesTheme.textTertiary)
                    .monospacedDigit()
            }
        } else {
            Text(fallbackText)
                .font(BuddiesTheme.captionFont)
                .foregroundStyle(BuddiesTheme.textTertiary)
        }
    }

    /// Formats `date` relative to `now` in compact (`2m`, `3h`, `Dec 12`) or relative (`2m ago`) style.
    public nonisolated static func formatted(
        _ date: Date,
        relativeTo now: Date = .now,
        style: Style = .compact,
        calendar: Calendar = .current
    ) -> String {
        let elapsed = max(0, now.timeIntervalSince(date))

        if elapsed < 45 {
            return style == .compact ? "now" : "just now"
        }

        if elapsed < 3_600 {
            let minutes = max(1, Int(elapsed / 60))
            return style == .compact ? "\(minutes)m" : "\(minutes)m ago"
        }

        if elapsed < 86_400 {
            let hours = max(1, Int(elapsed / 3_600))
            return style == .compact ? "\(hours)h" : "\(hours)h ago"
        }

        if calendar.isDateInYesterday(date) {
            return "Yesterday"
        }

        if elapsed < 604_800 {
            let days = max(2, Int(elapsed / 86_400))
            if style == .relative {
                return "\(days)d ago"
            }
            let formatter = DateFormatter()
            formatter.calendar = calendar
            formatter.timeZone = calendar.timeZone
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "EEE"
            return formatter.string(from: date)
        }

        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
        formatter.dateFormat = sameYear ? "MMM d" : "MMM d, yyyy"
        return formatter.string(from: date)
    }
}
