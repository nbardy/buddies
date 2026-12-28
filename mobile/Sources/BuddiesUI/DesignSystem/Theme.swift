import SwiftUI

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Adaptive warm-neutral design system shared by the iOS and macOS Buddies UI.
public enum BuddiesTheme {
    // MARK: - Surfaces & Elevation

    /// Outermost warm-neutral canvas behind lists and feeds.
    public static let canvas = adaptive(
        light: 0xF7F6F3,
        dark: 0x111110
    )

    /// Primary card and row surface elevated one step above `canvas`.
    public static let surface = adaptive(
        light: 0xFFFFFF,
        dark: 0x1A1A18
    )

    /// Floating chrome, sheets, popovers, and mini-players.
    public static let elevated = adaptive(
        light: 0xFFFFFF,
        dark: 0x242421
    )

    /// Subtle hairline border and divider color.
    public static let hairline = adaptive(
        light: 0x181816,
        lightAlpha: 0.09,
        dark: 0xFFFFFF,
        darkAlpha: 0.11
    )

    /// Platform-native window/system background helper.
    public static var systemBackground: Color {
        #if os(iOS)
        Color(uiColor: .systemBackground)
        #elseif os(macOS)
        Color(nsColor: .windowBackgroundColor)
        #else
        canvas
        #endif
    }

    // MARK: - Brand & Semantic Colors

    /// Refined indigo accent for primary actions, active tabs, and focus rings.
    public static let accent = adaptive(
        light: 0x565AC2,
        dark: 0x858AEF
    )

    /// Soft tinted wash behind selected chips, badges, and active controls.
    public static let accentSoft = adaptive(
        light: 0x565AC2,
        lightAlpha: 0.12,
        dark: 0x858AEF,
        darkAlpha: 0.20
    )

    /// Primary body text.
    public static let textPrimary = adaptive(
        light: 0x181816,
        dark: 0xF2F1EC
    )

    /// Supporting text, subtitles, and metadata.
    public static let textSecondary = adaptive(
        light: 0x5F5D56,
        dark: 0xABA89E
    )

    /// Quiet timestamps, placeholders, and tertiary hints.
    public static let textTertiary = adaptive(
        light: 0x8A877E,
        dark: 0x7A776E
    )

    /// Positive/connected/streaming status color.
    public static let success = adaptive(
        light: 0x2B7A50,
        dark: 0x4EBC80
    )

    /// Queued, reconnecting, or caution status color.
    public static let warning = adaptive(
        light: 0xAD6F0E,
        dark: 0xE8AA3B
    )

    /// Errors, destructive actions, and failed connections.
    public static let danger = adaptive(
        light: 0xC43931,
        dark: 0xF06A62
    )

    /// Monospaced code block and inline code chip background.
    public static let codeBackground = adaptive(
        light: 0xEFEDE7,
        dark: 0x151513
    )

    /// Background highlight behind `@mention` pills and inline Buddy tags.
    public static let mentionBackground = adaptive(
        light: 0x565AC2,
        lightAlpha: 0.13,
        dark: 0x858AEF,
        darkAlpha: 0.22
    )

    // MARK: - Typography

    public static let titleFont = Font.system(.title2, design: .default, weight: .semibold)
    public static let headlineFont = Font.system(.headline, design: .default, weight: .semibold)
    public static let bodyFont = Font.system(.body, design: .default, weight: .regular)
    public static let captionFont = Font.system(.caption, design: .default, weight: .medium)
    public static let monoFont = Font.system(.footnote, design: .monospaced, weight: .regular)

    // MARK: - Spacing

    public enum Spacing {
        public static let xs: CGFloat = 4
        public static let sm: CGFloat = 8
        public static let md: CGFloat = 12
        public static let lg: CGFloat = 16
        public static let xl: CGFloat = 24
    }

    // MARK: - Corner Radii

    public enum Radius {
        public static let sm: CGFloat = 8
        public static let md: CGFloat = 12
        public static let lg: CGFloat = 16
        public static let pill: CGFloat = 999
    }

    // MARK: - Adaptive Color Construction

    static func adaptive(
        light: UInt32,
        lightAlpha: Double = 1.0,
        dark: UInt32,
        darkAlpha: Double = 1.0
    ) -> Color {
        #if os(iOS)
        Color(
            uiColor: UIColor { traits in
                if traits.userInterfaceStyle == .dark {
                    return uiColor(hex: dark, alpha: darkAlpha)
                }
                return uiColor(hex: light, alpha: lightAlpha)
            }
        )
        #elseif os(macOS)
        Color(
            nsColor: NSColor(name: nil) { appearance in
                let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                if isDark {
                    return nsColor(hex: dark, alpha: darkAlpha)
                }
                return nsColor(hex: light, alpha: lightAlpha)
            }
        )
        #else
        Color(
            red: Double((light >> 16) & 0xFF) / 255.0,
            green: Double((light >> 8) & 0xFF) / 255.0,
            blue: Double(light & 0xFF) / 255.0,
            opacity: lightAlpha
        )
        #endif
    }

    #if os(iOS)
    private static func uiColor(hex: UInt32, alpha: Double) -> UIColor {
        UIColor(
            red: CGFloat((hex >> 16) & 0xFF) / 255.0,
            green: CGFloat((hex >> 8) & 0xFF) / 255.0,
            blue: CGFloat(hex & 0xFF) / 255.0,
            alpha: CGFloat(alpha)
        )
    }
    #elseif os(macOS)
    private static func nsColor(hex: UInt32, alpha: Double) -> NSColor {
        NSColor(
            srgbRed: CGFloat((hex >> 16) & 0xFF) / 255.0,
            green: CGFloat((hex >> 8) & 0xFF) / 255.0,
            blue: CGFloat(hex & 0xFF) / 255.0,
            alpha: CGFloat(alpha)
        )
    }
    #endif
}

// MARK: - Surface & Card Modifiers

private struct BuddiesSurfaceModifier: ViewModifier {
    let cornerRadius: CGFloat
    let showBorder: Bool

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .background(BuddiesTheme.surface, in: shape)
            .overlay {
                if showBorder {
                    shape.strokeBorder(BuddiesTheme.hairline, lineWidth: 1)
                }
            }
    }
}

private struct BuddiesElevatedCardModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    let cornerRadius: CGFloat

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let shadowOpacity = colorScheme == .dark ? 0.42 : 0.08
        let ambientOpacity = colorScheme == .dark ? 0.24 : 0.04
        content
            .background(BuddiesTheme.elevated, in: shape)
            .overlay {
                shape.strokeBorder(BuddiesTheme.hairline, lineWidth: 1)
            }
            .shadow(color: Color.black.opacity(ambientOpacity), radius: 2, x: 0, y: 1)
            .shadow(color: Color.black.opacity(shadowOpacity), radius: 14, x: 0, y: 6)
    }
}

extension View {
    /// Applies a crisp flat Buddies surface background with an optional hairline border.
    public func buddiesSurface(
        cornerRadius: CGFloat = BuddiesTheme.Radius.md,
        showBorder: Bool = true
    ) -> some View {
        modifier(BuddiesSurfaceModifier(cornerRadius: cornerRadius, showBorder: showBorder))
    }

    /// Applies an elevated floating card background, hairline border, and soft adaptive shadow.
    public func buddiesElevatedCard(
        cornerRadius: CGFloat = BuddiesTheme.Radius.lg
    ) -> some View {
        modifier(BuddiesElevatedCardModifier(cornerRadius: cornerRadius))
    }
}

// MARK: - Cross-Platform Haptics

/// Lightweight tactile feedback helper (UIKit generators on iOS, no-op on macOS).
@MainActor
public enum Haptics {
    public enum ImpactStyle: Sendable {
        case light
        case medium
        case soft
        case rigid
    }

    public enum NotificationType: Sendable {
        case success
        case warning
        case error
    }

    public static func impact(_ style: ImpactStyle = .light) {
        #if os(iOS)
        let uiStyle: UIImpactFeedbackGenerator.FeedbackStyle
        switch style {
        case .light: uiStyle = .light
        case .medium: uiStyle = .medium
        case .soft: uiStyle = .soft
        case .rigid: uiStyle = .rigid
        }
        let generator = UIImpactFeedbackGenerator(style: uiStyle)
        generator.impactOccurred()
        #endif
    }

    public static func selection() {
        #if os(iOS)
        let generator = UISelectionFeedbackGenerator()
        generator.selectionChanged()
        #endif
    }

    public static func notification(_ type: NotificationType) {
        #if os(iOS)
        let uiType: UINotificationFeedbackGenerator.FeedbackType
        switch type {
        case .success: uiType = .success
        case .warning: uiType = .warning
        case .error: uiType = .error
        }
        let generator = UINotificationFeedbackGenerator()
        generator.notificationOccurred(uiType)
        #endif
    }
}
