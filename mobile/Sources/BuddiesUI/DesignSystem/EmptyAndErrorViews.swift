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
            if let presentation = presentation(for: state) {
                let shape = RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous)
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
                        .foregroundStyle(theme.textBright)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .id(presentation.message)
                        .transition(.opacity)

                    Spacer(minLength: BuddiesTheme.Spacing.xs)

                    if let actionTitle = presentation.actionTitle {
                        Button {
                            Haptics.impact(.light)
                            onReconnect()
                        } label: {
                            Text(actionTitle)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(presentation.tint)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 5)
                                .background(presentation.tint.opacity(theme.isLight ? 0.14 : 0.18), in: Capsule())
                                .overlay {
                                    Capsule()
                                        .strokeBorder(presentation.tint.opacity(theme.isLight ? 0.28 : 0.34), lineWidth: 1)
                                }
                        }
                        .buttonStyle(.buddiesLift)
                    }
                }
                .padding(.horizontal, BuddiesTheme.Spacing.md)
                .padding(.vertical, 9)
                .background {
                    ZStack {
                        shape
                            .fill(.ultraThinMaterial)
                            .opacity(theme.isLight ? 0.72 : 0.36)
                        shape.fill(theme.elevSurface3.opacity(theme.isLight ? 0.56 : 0.74))
                        shape.fill(presentation.tint.opacity(theme.isLight ? 0.08 : 0.12))
                    }
                }
                .overlay {
                    shape.strokeBorder(
                        LinearGradient(
                            stops: [
                                .init(color: theme.specularTop, location: 0.0),
                                .init(color: presentation.tint.opacity(theme.isLight ? 0.26 : 0.32), location: 0.35),
                                .init(color: presentation.tint.opacity(theme.isLight ? 0.22 : 0.24), location: 1.0),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 1
                    )
                    .allowsHitTesting(false)
                }
                .shadow(
                    color: Color.black.opacity(theme.keyShadowOpacity * 0.58),
                    radius: 3,
                    x: 0,
                    y: 2
                )
                .shadow(
                    color: Color.black.opacity(theme.ambientShadowOpacity * 0.85),
                    radius: 10,
                    x: 0,
                    y: 4
                )
                .padding(.horizontal, BuddiesTheme.Spacing.md)
                .padding(.top, BuddiesTheme.Spacing.xs)
                .padding(.bottom, BuddiesTheme.Spacing.xs)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.32, dampingFraction: 0.86), value: state)
    }

    private struct BannerPresentation {
        let icon: String
        let message: String
        let tint: Color
        let showsSpinner: Bool
        let actionTitle: String?
    }

    private func presentation(for state: WebSocketConnectionState) -> BannerPresentation? {
        switch state {
        case .connected:
            return nil
        case .connecting:
            return BannerPresentation(
                icon: "arrow.triangle.2.circlepath",
                message: "Connecting…",
                tint: theme.primary,
                showsSpinner: true,
                actionTitle: nil
            )
        case .reconnecting(let attempt):
            let message = attempt > 1 ? "Reconnecting… (attempt \(attempt))" : "Reconnecting…"
            return BannerPresentation(
                icon: "arrow.triangle.2.circlepath",
                message: message,
                tint: theme.warning,
                showsSpinner: true,
                actionTitle: "Retry"
            )
        case .disconnected:
            return BannerPresentation(
                icon: "wifi.slash",
                message: "Disconnected from server",
                tint: theme.danger,
                showsSpinner: false,
                actionTitle: "Reconnect"
            )
        case .protocolOutdated(let serverVersion):
            return BannerPresentation(
                icon: "exclamationmark.triangle.fill",
                message: "App update required (server v\(serverVersion))",
                tint: theme.warning,
                showsSpinner: false,
                actionTitle: nil
            )
        case .authFailed:
            return BannerPresentation(
                icon: "lock.slash.fill",
                message: "Authentication failed — check your access key",
                tint: theme.danger,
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
        VStack(spacing: BuddiesTheme.Spacing.lg) {
            ZStack {
                Circle()
                    .fill(
                        LinearGradient(
                            colors: [
                                theme.primary.opacity(theme.isLight ? 0.18 : 0.24),
                                theme.elevSurface2,
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 64, height: 64)
                    .overlay {
                        Circle()
                            .strokeBorder(
                                LinearGradient(
                                    stops: [
                                        .init(color: theme.specularTop, location: 0.0),
                                        .init(color: theme.primary.opacity(theme.isLight ? 0.24 : 0.30), location: 0.45),
                                        .init(color: theme.borderSubtle, location: 1.0),
                                    ],
                                    startPoint: .top,
                                    endPoint: .bottom
                                ),
                                lineWidth: 1
                            )
                    }
                    .shadow(
                        color: theme.primary.opacity(theme.isLight ? 0.14 : 0.22),
                        radius: 12,
                        x: 0,
                        y: 4
                    )
                    .shadow(
                        color: Color.black.opacity(theme.keyShadowOpacity * 0.45),
                        radius: 3,
                        x: 0,
                        y: 1.5
                    )

                Image(systemName: icon)
                    .font(.system(size: 25, weight: .semibold))
                    .foregroundStyle(theme.isLight ? theme.primary : theme.primaryBright)
            }

            VStack(spacing: 6) {
                Text(title)
                    .font(BuddiesTheme.headlineFont)
                    .foregroundStyle(theme.textBright)
                    .multilineTextAlignment(.center)

                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(theme.textSecondary)
                    .lineSpacing(2)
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
                        .padding(.horizontal, 20)
                        .padding(.vertical, 10)
                        .background(
                            LinearGradient(
                                colors: [
                                    theme.isLight ? theme.primary : theme.primaryBright.opacity(0.92),
                                    theme.primary,
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            in: Capsule()
                        )
                        .overlay {
                            Capsule()
                                .strokeBorder(
                                    LinearGradient(
                                        stops: [
                                            .init(color: Color.white.opacity(theme.isLight ? 0.34 : 0.24), location: 0.0),
                                            .init(color: .clear, location: 0.55),
                                        ],
                                        startPoint: .top,
                                        endPoint: .bottom
                                    ),
                                    lineWidth: 1
                                )
                        }
                        .shadow(
                            color: theme.primary.opacity(theme.isLight ? 0.26 : 0.36),
                            radius: 8,
                            x: 0,
                            y: 3
                        )
                        .shadow(
                            color: Color.black.opacity(theme.keyShadowOpacity * 0.45),
                            radius: 2,
                            x: 0,
                            y: 1
                        )
                }
                .buttonStyle(.buddiesLift)
                .padding(.top, 2)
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
                .foregroundStyle(theme.danger)

            Text(message)
                .font(.subheadline)
                .foregroundStyle(theme.textEmphasis)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            if let onRetry {
                Button {
                    Haptics.impact(.light)
                    onRetry()
                } label: {
                    Text(retryTitle)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(theme.isLight ? theme.danger : theme.dangerBright)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(theme.danger.opacity(theme.isLight ? 0.12 : 0.18), in: Capsule())
                        .overlay {
                            Capsule()
                                .strokeBorder(theme.danger.opacity(theme.isLight ? 0.28 : 0.36), lineWidth: 1)
                        }
                }
                .buttonStyle(.buddiesLift)
            }
        }
        .padding(.leading, BuddiesTheme.Spacing.md + 3)
        .padding(.trailing, BuddiesTheme.Spacing.md)
        .padding(.vertical, BuddiesTheme.Spacing.md)
        .background {
            ZStack {
                shape.fill(theme.surfaceGradient(for: .level2))
                shape.fill(theme.danger.opacity(theme.isLight ? 0.08 : 0.11))
            }
        }
        .overlay(alignment: .leading) {
            // Left accent bar echoing desktop `.restart-recovery`
            Rectangle()
                .fill(theme.danger)
                .frame(width: 3)
        }
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(
                LinearGradient(
                    stops: [
                        .init(color: theme.specularTop.opacity(0.6), location: 0.0),
                        .init(color: theme.danger.opacity(theme.isLight ? 0.28 : 0.34), location: 0.35),
                        .init(color: theme.danger.opacity(theme.isLight ? 0.24 : 0.28), location: 1.0),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                ),
                lineWidth: 1
            )
            .allowsHitTesting(false)
        }
        .shadow(
            color: Color.black.opacity(theme.keyShadowOpacity * 0.42),
            radius: 2,
            x: 0,
            y: 1
        )
        .shadow(
            color: Color.black.opacity(theme.ambientShadowOpacity * 0.58),
            radius: 6,
            x: 0,
            y: 2.5
        )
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
        skeletonLayout(fill: baseFill)
            .overlay {
                if !reduceMotion {
                    GeometryReader { proxy in
                        let width = max(proxy.size.width, 1)
                        LinearGradient(
                            stops: [
                                .init(color: theme.textEmphasis.opacity(0.0), location: 0.0),
                                .init(color: theme.textEmphasis.opacity(0.08), location: 0.25),
                                .init(color: theme.textEmphasis.opacity(0.16), location: 0.5),
                                .init(color: theme.textEmphasis.opacity(0.08), location: 0.75),
                                .init(color: theme.textEmphasis.opacity(0.0), location: 1.0),
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        .frame(width: width * 0.75)
                        .offset(x: shimmerPhase * width * 1.45)
                    }
                    .mask {
                        skeletonLayout(fill: .white)
                    }
                    .allowsHitTesting(false)
                }
            }
            .onAppear {
                guard !reduceMotion else { return }
                shimmerPhase = -0.85
                withAnimation(.linear(duration: 1.45).repeatForever(autoreverses: false)) {
                    shimmerPhase = 1.05
                }
            }
            .accessibilityHidden(true)
    }

    private var baseFill: Color {
        theme.textEmphasis.opacity(0.08)
    }

    private func skeletonLayout(fill: Color) -> some View {
        HStack(alignment: .top, spacing: BuddiesTheme.Spacing.md) {
            if showsAvatar {
                Circle()
                    .fill(fill)
                    .frame(width: 36, height: 36)
            }

            VStack(alignment: .leading, spacing: 8) {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(fill)
                    .frame(width: 132, height: 12)

                if lineCount >= 2 {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(fill)
                        .frame(maxWidth: .infinity)
                        .frame(height: 11)
                }

                if lineCount >= 3 {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(fill)
                        .frame(width: 210, height: 11)
                }

                if lineCount >= 4 {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(fill)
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
                    .foregroundStyle(theme.textMuted)
                    .monospacedDigit()
            }
        } else {
            Text(fallbackText)
                .font(BuddiesTheme.captionFont)
                .foregroundStyle(theme.textMuted)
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
