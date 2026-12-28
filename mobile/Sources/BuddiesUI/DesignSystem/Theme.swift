import BuddiesWire
import Foundation
import os
import SwiftUI

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

// MARK: - OKLCH Color Math (matches client/src/index.css & client/src/ui/tokens.css)

/// Linear/sRGB and OKLCH color utility matching CSS `color-mix(in oklch, ...)` and
/// `oklch(from var(--elev-base) calc(l + d) c h)` derivations used on desktop.
public struct OKLCHColor: Sendable, Equatable, Hashable {
    public let r: Double
    public let g: Double
    public let b: Double
    public let a: Double

    public init(r: Double, g: Double, b: Double, a: Double = 1.0) {
        self.r = Self.clamp01(r)
        self.g = Self.clamp01(g)
        self.b = Self.clamp01(b)
        self.a = Self.clamp01(a)
    }

    public init(hex: UInt32, alpha: Double = 1.0) {
        self.init(
            r: Double((hex >> 16) & 0xFF) / 255.0,
            g: Double((hex >> 8) & 0xFF) / 255.0,
            b: Double(hex & 0xFF) / 255.0,
            a: alpha
        )
    }

    public init?(hexString: String, alpha: Double = 1.0) {
        let cleaned = hexString
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
        guard cleaned.count == 6, let value = UInt32(cleaned, radix: 16) else {
            return nil
        }
        self.init(hex: value, alpha: alpha)
    }

    public static let black = OKLCHColor(r: 0, g: 0, b: 0)
    public static let white = OKLCHColor(r: 1, g: 1, b: 1)

    /// WCAG relative luminance in `0...1` (matches `hexLuminance` in `settingsStore.ts`).
    public var relativeLuminance: Double {
        0.2126 * Self.srgbToLinear(r)
            + 0.7152 * Self.srgbToLinear(g)
            + 0.0722 * Self.srgbToLinear(b)
    }

    public func withAlpha(_ alpha: Double) -> OKLCHColor {
        OKLCHColor(r: r, g: g, b: b, a: alpha)
    }

    public var color: Color {
        Color(.sRGB, red: r, green: g, blue: b, opacity: a)
    }

    // MARK: - OKLCH Conversion

    public var toOKLCH: (l: Double, c: Double, h: Double) {
        let lr = Self.srgbToLinear(r)
        let lg = Self.srgbToLinear(g)
        let lb = Self.srgbToLinear(b)

        let l_ = cbrt(0.4122214708 * lr + 0.5363325363 * lg + 0.0514459929 * lb)
        let m_ = cbrt(0.2119034982 * lr + 0.6806995451 * lg + 0.1073969566 * lb)
        let s_ = cbrt(0.0883024619 * lr + 0.2817188376 * lg + 0.6299787005 * lb)

        let L = 0.2104542553 * l_ + 0.7936177850 * m_ - 0.0040720468 * s_
        let A = 1.9779984951 * l_ - 2.4285922050 * m_ + 0.4505937099 * s_
        let B = 0.0259040371 * l_ + 0.7827717662 * m_ - 0.8086757660 * s_

        let C = sqrt(A * A + B * B)
        var H = atan2(B, A) * 180.0 / .pi
        if H < 0 { H += 360.0 }
        return (L, C, H)
    }

    public static func fromOKLCH(l: Double, c: Double, h: Double, alpha: Double = 1.0) -> OKLCHColor {
        let clampedL = clamp01(l)
        let clampedC = max(0.0, c)
        let rad = h * .pi / 180.0
        let A = clampedC * cos(rad)
        let B = clampedC * sin(rad)

        let l_ = clampedL + 0.3963377774 * A + 0.2158037573 * B
        let m_ = clampedL - 0.1055613458 * A - 0.0638541728 * B
        let s_ = clampedL - 0.0894841775 * A - 1.2914855480 * B

        let l3 = l_ * l_ * l_
        let m3 = m_ * m_ * m_
        let s3 = s_ * s_ * s_

        let lr = 4.0767416621 * l3 - 3.3077115913 * m3 + 0.2309699292 * s3
        let lg = -1.2684380046 * l3 + 2.6097574011 * m3 - 0.3413193965 * s3
        let lb = -0.0041960863 * l3 - 0.7034186147 * m3 + 1.7076147010 * s3

        return OKLCHColor(
            r: linearToSRGB(lr),
            g: linearToSRGB(lg),
            b: linearToSRGB(lb),
            a: alpha
        )
    }

    /// Mixes `self` (weight `selfWeight`) with `other` (weight `1 - selfWeight`) in OKLCH space,
    /// matching CSS `color-mix(in oklch, self <pct>, other)`.
    public func mixedOKLCH(with other: OKLCHColor, selfWeight: Double) -> OKLCHColor {
        let w1 = Self.clamp01(selfWeight)
        let w2 = 1.0 - w1

        let c1 = self.toOKLCH
        let c2 = other.toOKLCH

        let L = c1.l * w1 + c2.l * w2
        let C = c1.c * w1 + c2.c * w2
        let H: Double
        if c1.c < 1e-4 {
            H = c2.h
        } else if c2.c < 1e-4 {
            H = c1.h
        } else {
            // Shorter-arc hue interpolation (CSS Color 4 default)
            var diff = c2.h - c1.h
            if diff > 180 { diff -= 360 }
            if diff < -180 { diff += 360 }
            var interp = c1.h + diff * w2
            if interp < 0 { interp += 360 }
            if interp >= 360 { interp -= 360 }
            H = interp
        }
        return Self.fromOKLCH(l: L, c: C, h: H, alpha: a * w1 + other.a * w2)
    }

    /// Lifts OKLCH lightness by `deltaL` while preserving hue and chroma — matching
    /// `oklch(from var(--elev-base) calc(l + deltaL) c h)` in `tokens.css`.
    public func liftedOKLCH(deltaL: Double, chromaScale: Double = 1.0) -> OKLCHColor {
        let (L, C, H) = toOKLCH
        return Self.fromOKLCH(
            l: Self.clamp01(L + deltaL),
            c: max(0.0, C * chromaScale),
            h: H,
            alpha: a
        )
    }

    private static func srgbToLinear(_ c: Double) -> Double {
        let x = clamp01(c)
        return x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4)
    }

    private static func linearToSRGB(_ c: Double) -> Double {
        let x = clamp01(c)
        return x <= 0.0031308 ? 12.92 * x : 1.055 * pow(x, 1.0 / 2.4) - 0.055
    }

    private static func clamp01(_ v: Double) -> Double {
        min(1.0, max(0.0, v))
    }
}

// MARK: - Pane Depth & Material 3 Elevation Tiers (matches client/src/ui/tokens.css)

/// Spatial depth tier of a screen pane:
/// `base` (rail / tab bar, lowest) < `center` (main channel/home canvas) < `raised` (thread / detail pane).
public enum BuddiesPaneTier: Sendable, Equatable {
    case base
    case center
    case raised
}

/// Material 3 elevation scale matching `--elev-0`..`--elev-5` in `client/src/ui/tokens.css`.
/// Every raised surface is perceptibly lighter (preserving palette hue in OKLCH) and casts a
/// restrained two-layer shadow (tight key + soft ambient).
public enum BuddiesElevation: Int, CaseIterable, Sendable, Equatable {
    case level0 = 0
    case level1 = 1
    case level2 = 2
    case level3 = 3
    case level4 = 4
    case level5 = 5

    public var keyShadowRadius: CGFloat {
        switch self {
        case .level0: 0
        case .level1: 2
        case .level2: 2.5
        case .level3: 3.5
        case .level4: 4
        case .level5: 5
        }
    }

    public var keyShadowY: CGFloat {
        switch self {
        case .level0: 0
        case .level1: 1
        case .level2: 1.5
        case .level3: 2
        case .level4: 2.5
        case .level5: 4
        }
    }

    public var ambientShadowRadius: CGFloat {
        switch self {
        case .level0: 0
        case .level1: 4
        case .level2: 7
        case .level3: 10
        case .level4: 13
        case .level5: 18
        }
    }

    public var ambientShadowY: CGFloat {
        switch self {
        case .level0: 0
        case .level1: 1.5
        case .level2: 3
        case .level3: 5
        case .level4: 7
        case .level5: 10
        }
    }
}

// MARK: - Resolved Two-Layer Palette Theme

/// Full derived token set computed from any desktop `Palette16`, matching `client/src/index.css`
/// and `client/src/ui/tokens.css`.
public struct ResolvedTheme: Sendable, Equatable {
    public let key: String
    public let palette: Palette16
    public let isLight: Bool

    // Structural raw colors
    public let rawCanvas: OKLCHColor
    public let rawSurface: OKLCHColor
    public let rawTextBright: OKLCHColor

    // Pane depth hierarchy (tokens.css)
    public let paneBase: Color
    public let paneCenter: Color
    public let paneRaised: Color

    // Elevation tonal surfaces (tokens.css: --elev-surface-1..5)
    public let elevSurface1: Color
    public let elevSurface2: Color
    public let elevSurface3: Color
    public let elevSurface4: Color
    public let elevSurface5: Color

    // Background elevation scale (index.css)
    public let bgDarkest: Color
    public let bgBase: Color
    public let bgContent: Color
    public let bgCard: Color
    public let bgPanel: Color
    public let bgHover: Color
    public let bgUserMessage: Color
    public let bgErrorMessage: Color
    public let codeBackground: Color

    // Landing translucent glass card surfaces (ChannelLanding.css)
    public let landingCard: Color
    public let landingCardHover: Color
    public let landingLine: Color

    // 4-tier border scale + specular highlight (index.css)
    public let borderSubtle: Color
    public let borderDefault: Color
    public let borderEmphasis: Color
    public let borderStrong: Color
    public let specularTop: Color

    // Shadow opacities (tokens.css)
    public let keyShadowOpacity: Double
    public let ambientShadowOpacity: Double

    // Text hierarchy (index.css)
    public let textMuted: Color
    public let textSecondary: Color
    public let textPrimary: Color
    public let textEmphasis: Color
    public let textBright: Color
    public let textOnAccent: Color

    // Semantic intent color families (index.css)
    public let primary: Color
    public let primaryBright: Color
    public let primarySoft: Color

    public let user: Color
    public let userBright: Color
    public let userSoft: Color

    public let ai: Color
    public let aiBright: Color
    public let aiSoft: Color

    public let success: Color
    public let successBright: Color
    public let successSoft: Color

    public let warning: Color
    public let warningBright: Color
    public let warningSoft: Color

    public let queue: Color
    public let queueBright: Color
    public let queueSoft: Color

    public let danger: Color
    public let dangerBright: Color
    public let dangerSoft: Color

    public let meta: Color
    public let metaSoft: Color

    public var colorScheme: ColorScheme {
        isLight ? .light : .dark
    }

    public init(key: String = Palette16.defaultKey, palette: Palette16) {
        self.key = key
        self.palette = palette

        let bgCanvas = OKLCHColor(hexString: palette.bgCanvas) ?? OKLCHColor(hex: 0x282A36)
        let bgSurface = OKLCHColor(hexString: palette.bgSurface) ?? OKLCHColor(hex: 0x44475A)
        let tMuted = OKLCHColor(hexString: palette.textMuted) ?? OKLCHColor(hex: 0x6272A4)
        let tSubtle = OKLCHColor(hexString: palette.textSubtle) ?? OKLCHColor(hex: 0xBFBFBF)
        let tBody = OKLCHColor(hexString: palette.textBody) ?? OKLCHColor(hex: 0xF8F8F2)
        let tBright = OKLCHColor(hexString: palette.textBright) ?? OKLCHColor(hex: 0xFFFFFF)

        let cPrimary = OKLCHColor(hexString: palette.primary) ?? OKLCHColor(hex: 0xBD93F9)
        let cUser = OKLCHColor(hexString: palette.user) ?? OKLCHColor(hex: 0x8BE9FD)
        let cAI = OKLCHColor(hexString: palette.ai) ?? OKLCHColor(hex: 0x8BE9FD)
        let cSuccess = OKLCHColor(hexString: palette.success) ?? OKLCHColor(hex: 0x50FA7B)
        let cWarning = OKLCHColor(hexString: palette.warning) ?? OKLCHColor(hex: 0xF1FA8C)
        let cQueue = OKLCHColor(hexString: palette.queue) ?? OKLCHColor(hex: 0xFFB86C)
        let cDanger = OKLCHColor(hexString: palette.danger) ?? OKLCHColor(hex: 0xFF5555)
        let cMeta = OKLCHColor(hexString: palette.meta) ?? OKLCHColor(hex: 0xFF79C6)

        self.rawCanvas = bgCanvas
        self.rawSurface = bgSurface
        self.rawTextBright = tBright

        let lightMode = bgCanvas.relativeLuminance > 0.18
        self.isLight = lightMode

        let poleBgDeep: OKLCHColor = lightMode ? .white : .black
        let poleFgPop: OKLCHColor = lightMode ? .black : .white

        // Background elevation scale (index.css)
        let darkest = bgCanvas.mixedOKLCH(with: poleBgDeep, selfWeight: 0.70)
        let base = bgCanvas.mixedOKLCH(with: poleBgDeep, selfWeight: 0.85)
        let raised2 = bgCanvas.mixedOKLCH(with: bgSurface, selfWeight: 0.85)
        let raised4 = bgSurface.mixedOKLCH(with: tMuted, selfWeight: 0.80)

        self.bgDarkest = darkest.color
        self.bgBase = base.color
        self.bgContent = bgCanvas.color
        self.bgCard = raised2.color
        self.bgPanel = bgSurface.color
        self.bgHover = raised4.color

        // Panes + Material 3 tonal surfaces (tokens.css)
        if lightMode {
            self.paneBase = bgCanvas.mixedOKLCH(with: bgSurface, selfWeight: 0.45).color
            self.paneCenter = bgCanvas.color
            self.paneRaised = bgCanvas.mixedOKLCH(with: .white, selfWeight: 0.50).color

            self.elevSurface1 = bgCanvas.mixedOKLCH(with: .white, selfWeight: 0.82).color
            self.elevSurface2 = bgCanvas.mixedOKLCH(with: .white, selfWeight: 0.64).color
            self.elevSurface3 = bgCanvas.mixedOKLCH(with: .white, selfWeight: 0.46).color
            self.elevSurface4 = bgCanvas.mixedOKLCH(with: .white, selfWeight: 0.28).color
            self.elevSurface5 = bgCanvas.mixedOKLCH(with: .white, selfWeight: 0.10).color

            self.keyShadowOpacity = 0.14
            self.ambientShadowOpacity = 0.07
            self.specularTop = Color.white.opacity(0.65)
            self.landingCard = Color.white.opacity(0.55)
            self.landingCardHover = Color.white.opacity(0.75)
        } else {
            self.paneBase = base.color
            self.paneCenter = bgCanvas.color
            self.paneRaised = bgCanvas.liftedOKLCH(deltaL: 0.04).color

            self.elevSurface1 = bgCanvas.liftedOKLCH(deltaL: 0.03).color
            self.elevSurface2 = bgCanvas.liftedOKLCH(deltaL: 0.055).color
            self.elevSurface3 = bgCanvas.liftedOKLCH(deltaL: 0.085).color
            self.elevSurface4 = bgCanvas.liftedOKLCH(deltaL: 0.09).color
            self.elevSurface5 = bgCanvas.liftedOKLCH(deltaL: 0.095).color

            self.keyShadowOpacity = 0.42
            self.ambientShadowOpacity = 0.24
            self.specularTop = Color.white.opacity(0.085)
            self.landingCard = tBright.withAlpha(0.045).color
            self.landingCardHover = tBright.withAlpha(0.075).color
        }

        // Message & code tints (index.css / ChannelContent.css)
        self.bgUserMessage = cUser.mixedOKLCH(with: bgCanvas, selfWeight: 0.12).color
        self.bgErrorMessage = cDanger.mixedOKLCH(with: bgCanvas, selfWeight: 0.10).color
        self.codeBackground = lightMode
            ? bgCanvas.mixedOKLCH(with: bgSurface, selfWeight: 0.35).color
            : bgCanvas.liftedOKLCH(deltaL: 0.038).color

        // Borders (index.css / ChannelLanding.css)
        self.borderSubtle = tBright.withAlpha(lightMode ? 0.11 : 0.10).color
        self.borderDefault = tBright.withAlpha(lightMode ? 0.18 : 0.18).color
        self.borderEmphasis = tBright.withAlpha(lightMode ? 0.28 : 0.28).color
        self.borderStrong = tBright.withAlpha(lightMode ? 0.42 : 0.42).color
        self.landingLine = tBright.withAlpha(lightMode ? 0.12 : 0.10).color

        // Text hierarchy (index.css)
        self.textMuted = tMuted.color
        self.textSecondary = tSubtle.color
        self.textPrimary = tBody.color
        self.textEmphasis = tBright.color
        self.textBright = tBright.mixedOKLCH(with: poleFgPop, selfWeight: 0.70).color
        self.textOnAccent = bgCanvas.mixedOKLCH(with: poleBgDeep, selfWeight: 0.80).color

        // Accents (index.css)
        self.primary = cPrimary.color
        self.primaryBright = cPrimary.mixedOKLCH(with: poleFgPop, selfWeight: 0.75).color
        self.primarySoft = cPrimary.withAlpha(lightMode ? 0.16 : 0.22).color

        self.user = cUser.color
        self.userBright = cUser.mixedOKLCH(with: poleFgPop, selfWeight: 0.75).color
        self.userSoft = cUser.withAlpha(lightMode ? 0.16 : 0.20).color

        self.ai = cAI.color
        self.aiBright = cAI.mixedOKLCH(with: poleFgPop, selfWeight: 0.75).color
        self.aiSoft = cAI.withAlpha(lightMode ? 0.16 : 0.22).color

        self.success = cSuccess.color
        self.successBright = cSuccess.mixedOKLCH(with: poleFgPop, selfWeight: 0.75).color
        self.successSoft = cSuccess.withAlpha(lightMode ? 0.16 : 0.20).color

        self.warning = cWarning.color
        self.warningBright = cWarning.mixedOKLCH(with: poleFgPop, selfWeight: 0.75).color
        self.warningSoft = cWarning.withAlpha(lightMode ? 0.16 : 0.20).color

        self.queue = cQueue.color
        self.queueBright = cQueue.mixedOKLCH(with: poleFgPop, selfWeight: 0.75).color
        self.queueSoft = cQueue.withAlpha(lightMode ? 0.16 : 0.20).color

        self.danger = cDanger.color
        self.dangerBright = cDanger.mixedOKLCH(with: poleFgPop, selfWeight: 0.75).color
        self.dangerSoft = cDanger.withAlpha(lightMode ? 0.14 : 0.20).color

        self.meta = cMeta.color
        self.metaSoft = cMeta.withAlpha(lightMode ? 0.16 : 0.20).color
    }

    public func surface(for elevation: BuddiesElevation) -> Color {
        switch elevation {
        case .level0: paneCenter
        case .level1: elevSurface1
        case .level2: elevSurface2
        case .level3: elevSurface3
        case .level4: elevSurface4
        case .level5: elevSurface5
        }
    }

    public func paneColor(for tier: BuddiesPaneTier) -> Color {
        switch tier {
        case .base: paneBase
        case .center: paneCenter
        case .raised: paneRaised
        }
    }

    /// Semantic provider badge color matching `client/src/App.css` `.provider-badge.*`.
    public func providerColor(for providerId: String) -> Color {
        switch providerId.lowercased() {
        case "claude", "worker":
            return primary
        case "codex":
            return meta
        case "opencode":
            return success
        case "gemini":
            return userBright
        default:
            return primary
        }
    }

    /// Accent tones for deterministic initial avatars (`.avatar-initial` in `BuddySigil.tsx`).
    public var initialAvatarTones: [OKLCHColor] {
        [
            OKLCHColor(hexString: palette.user) ?? OKLCHColor(hex: 0x8BE9FD),
            OKLCHColor(hexString: palette.ai) ?? OKLCHColor(hex: 0x2AA198),
            OKLCHColor(hexString: palette.primary) ?? OKLCHColor(hex: 0xBD93F9),
            OKLCHColor(hexString: palette.warning) ?? OKLCHColor(hex: 0xF1FA8C),
            OKLCHColor(hexString: palette.queue) ?? OKLCHColor(hex: 0xFFB86C),
            OKLCHColor(hexString: palette.meta) ?? OKLCHColor(hex: 0xFF79C6),
            OKLCHColor(hexString: palette.success) ?? OKLCHColor(hex: 0x50FA7B),
        ]
    }
}

// MARK: - Environment Key

private struct BuddiesThemeEnvironmentKey: EnvironmentKey {
    static let defaultValue = ResolvedTheme(key: Palette16.defaultKey, palette: .dracula)
}

extension EnvironmentValues {
    public var buddiesTheme: ResolvedTheme {
        get { self[BuddiesThemeEnvironmentKey.self] }
        set { self[BuddiesThemeEnvironmentKey.self] = newValue }
    }
}

// MARK: - Unified BuddiesTheme Facade

/// Desktop-unified design system tokens shared across iOS and macOS Buddies UI.
///
/// Reads from the active server-synced `ResolvedTheme` (updated live by `RootTabView`),
/// so all views stay visually unified with desktop's active `Palette16`, OKLCH surface
/// elevation scale, and Material 3 depth system.
public enum BuddiesTheme {
    private static let activeLock = OSAllocatedUnfairLock<ResolvedTheme>(
        initialState: ResolvedTheme(key: Palette16.defaultKey, palette: .dracula)
    )

    /// Thread-safe snapshot of the active server-synced theme.
    public static var active: ResolvedTheme {
        activeLock.withLock { $0 }
    }

    public static func apply(key: String, palette: Palette16) {
        let next = ResolvedTheme(key: key, palette: palette)
        activeLock.withLock { current in
            if current != next {
                current = next
            }
        }
    }

    // MARK: - Pane & Surface Tokens

    public static var paneBase: Color { active.paneBase }
    public static var paneCenter: Color { active.paneCenter }
    public static var paneRaised: Color { active.paneRaised }

    public static var canvas: Color { active.paneCenter }
    public static var surface: Color { active.elevSurface1 }
    public static var elevated: Color { active.elevSurface2 }
    public static var elevatedHigh: Color { active.elevSurface3 }
    public static var popover: Color { active.elevSurface4 }
    public static var dialog: Color { active.elevSurface5 }

    public static var landingCard: Color { active.landingCard }
    public static var landingLine: Color { active.landingLine }

    public static var hairline: Color { active.borderSubtle }
    public static var borderDefault: Color { active.borderDefault }
    public static var borderEmphasis: Color { active.borderEmphasis }
    public static var borderStrong: Color { active.borderStrong }
    public static var specularTop: Color { active.specularTop }

    public static var systemBackground: Color { active.paneCenter }

    // MARK: - Semantic Brand & Text Colors

    public static var accent: Color { active.primary }
    public static var accentBright: Color { active.primaryBright }
    public static var accentSoft: Color { active.primarySoft }
    public static var textOnAccent: Color { active.textOnAccent }

    public static var userAccent: Color { active.user }
    public static var userAccentSoft: Color { active.userSoft }
    public static var aiAccent: Color { active.ai }
    public static var aiAccentSoft: Color { active.aiSoft }
    public static var metaAccent: Color { active.meta }
    public static var queueAccent: Color { active.queue }

    public static var textPrimary: Color { active.textPrimary }
    public static var textBright: Color { active.textBright }
    public static var textEmphasis: Color { active.textEmphasis }
    public static var textSecondary: Color { active.textSecondary }
    public static var textTertiary: Color { active.textMuted }

    public static var success: Color { active.success }
    public static var successSoft: Color { active.successSoft }
    public static var warning: Color { active.warning }
    public static var warningSoft: Color { active.warningSoft }
    public static var danger: Color { active.danger }
    public static var dangerSoft: Color { active.dangerSoft }

    public static var bgUserMessage: Color { active.bgUserMessage }
    public static var codeBackground: Color { active.codeBackground }
    public static var mentionBackground: Color { active.userSoft }

    // MARK: - Typography (matches desktop tokens.css reading & display scale)

    public static let heroFont = Font.system(size: 30, weight: .heavy, design: .default)
    public static let titleFont = Font.system(.title2, design: .default, weight: .bold)
    public static let headlineFont = Font.system(size: 16, weight: .bold, design: .default)
    public static let postBodyFont = Font.system(size: 15, weight: .regular, design: .default)
    public static let bodyFont = Font.system(.body, design: .default, weight: .regular)
    public static let captionFont = Font.system(size: 12, weight: .medium, design: .default)
    public static let sectionLabelFont = Font.system(size: 11, weight: .semibold, design: .monospaced)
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
        public static let xs: CGFloat = 6
        public static let sm: CGFloat = 8
        public static let md: CGFloat = 12
        public static let lg: CGFloat = 14
        public static let xl: CGFloat = 18
        public static let pill: CGFloat = 999
    }
}

// MARK: - Material 3 Surface, Elevation & Glass Modifiers

private struct BuddiesElevationModifier: ViewModifier {
    @Environment(\.buddiesTheme) private var theme
    let level: BuddiesElevation
    let cornerRadius: CGFloat
    let showBorder: Bool
    let borderOverride: Color?
    let specularTop: Bool

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let fill = theme.surface(for: level)
        let border = borderOverride ?? (level.rawValue >= 3 ? theme.borderDefault : theme.borderSubtle)

        content
            .background(fill, in: shape)
            .overlay {
                if specularTop && level != .level0 {
                    shape
                        .strokeBorder(
                            LinearGradient(
                                stops: [
                                    .init(color: theme.specularTop, location: 0.0),
                                    .init(color: .clear, location: 0.24),
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 1
                        )
                        .allowsHitTesting(false)
                }
            }
            .overlay {
                if showBorder {
                    shape.strokeBorder(border, lineWidth: 1)
                        .allowsHitTesting(false)
                }
            }
            .shadow(
                color: level == .level0 ? .clear : Color.black.opacity(theme.keyShadowOpacity),
                radius: level.keyShadowRadius,
                x: 0,
                y: level.keyShadowY
            )
            .shadow(
                color: level == .level0 ? .clear : Color.black.opacity(theme.ambientShadowOpacity),
                radius: level.ambientShadowRadius,
                x: 0,
                y: level.ambientShadowY
            )
    }
}

private struct BuddiesGlassCardModifier: ViewModifier {
    @Environment(\.buddiesTheme) private var theme
    let cornerRadius: CGFloat

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .background(theme.landingCard, in: shape)
            .overlay {
                shape
                    .strokeBorder(
                        LinearGradient(
                            stops: [
                                .init(color: theme.specularTop, location: 0.0),
                                .init(color: theme.landingLine, location: 0.35),
                                .init(color: theme.landingLine, location: 1.0),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 1
                    )
                    .allowsHitTesting(false)
            }
            .shadow(
                color: Color.black.opacity(theme.ambientShadowOpacity * 0.7),
                radius: 8,
                x: 0,
                y: 3
            )
    }
}

private struct BuddiesChromeStyleModifier: ViewModifier {
    @Environment(\.buddiesTheme) private var theme
    let tier: BuddiesPaneTier

    func body(content: Content) -> some View {
        let bg = theme.paneColor(for: tier)
        #if os(iOS)
        content
            .background(bg)
            .toolbarBackground(theme.paneBase, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbarColorScheme(theme.colorScheme, for: .navigationBar)
        #else
        content
            .background(bg)
        #endif
    }
}

extension View {
    /// Applies desktop's Material 3 elevation tier: OKLCH-lifted tonal surface, hairline border,
    /// optional top specular sheen, and two-layer key + ambient shadow.
    public func buddiesElevation(
        _ level: BuddiesElevation,
        cornerRadius: CGFloat = BuddiesTheme.Radius.md,
        showBorder: Bool = true,
        borderColor: Color? = nil,
        specularTop: Bool = false
    ) -> some View {
        modifier(
            BuddiesElevationModifier(
                level: level,
                cornerRadius: cornerRadius,
                showBorder: showBorder,
                borderOverride: borderColor,
                specularTop: specularTop
            )
        )
    }

    /// Applies desktop's translucent landing glass card surface (`.landing-card` in `ChannelLanding.css`).
    public func buddiesGlassCard(
        cornerRadius: CGFloat = BuddiesTheme.Radius.lg
    ) -> some View {
        modifier(BuddiesGlassCardModifier(cornerRadius: cornerRadius))
    }

    /// Applies a resting Material 3 level-1 surface (`--elev-surface-1` + `--elev-1` + hairline).
    public func buddiesSurface(
        cornerRadius: CGFloat = BuddiesTheme.Radius.md,
        showBorder: Bool = true
    ) -> some View {
        buddiesElevation(.level1, cornerRadius: cornerRadius, showBorder: showBorder, specularTop: false)
    }

    /// Applies a floating elevated Material 3 level-3 card (`--elev-surface-3` + `--elev-3` + top sheen).
    public func buddiesElevatedCard(
        cornerRadius: CGFloat = BuddiesTheme.Radius.lg
    ) -> some View {
        buddiesElevation(.level3, cornerRadius: cornerRadius, showBorder: true, specularTop: true)
    }

    /// Applies desktop's 3-tier pane background + matching navigation bar chrome.
    public func buddiesPane(_ tier: BuddiesPaneTier) -> some View {
        modifier(BuddiesChromeStyleModifier(tier: tier))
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
