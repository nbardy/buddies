import SwiftUI

/// Soft, slowly drifting multi-stop aurora glow matching `.landing-aura` in
/// `client/src/components/buddies/ChannelLanding.css`.
///
/// Layered radial glows harmonize gently with the active `Palette16` accents on both
/// dark themes (Dracula, Solarized Dark, Tokyo Night, Catppuccin) and light themes,
/// using smooth Gaussian-like radial falloff to eliminate banding.
public struct AuroraBackgroundView: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var drift = false

    public var height: CGFloat

    public init(height: CGFloat = 340) {
        self.height = height
    }

    private var baseOpacity: Double {
        theme.isLight ? 0.28 : 0.48
    }

    private var blurRadius: CGFloat {
        max(42, min(64, height * 0.165))
    }

    /// Harmonizes each classic aurora hue with the active palette's accents so the glow
    /// feels native to Solarized Dark, Dracula, Tokyo Night, Catppuccin, and light themes.
    private var lobeColors: (violet: Color, cobalt: Color, rose: Color, cyan: Color, magenta: Color) {
        if theme.isLight {
            let violet = OKLCHColor.fromOKLCH(l: 0.78, c: 0.14, h: 300)
                .mixedOKLCH(with: theme.rawPrimary, selfWeight: 0.66)
                .liftedOKLCH(deltaL: 0.08, chromaScale: 0.85)
            let cobalt = OKLCHColor.fromOKLCH(l: 0.80, c: 0.12, h: 240)
                .mixedOKLCH(with: theme.rawUser, selfWeight: 0.66)
                .liftedOKLCH(deltaL: 0.08, chromaScale: 0.85)
            let rose = OKLCHColor.fromOKLCH(l: 0.82, c: 0.13, h: 350)
                .mixedOKLCH(with: theme.rawMeta, selfWeight: 0.72)
                .liftedOKLCH(deltaL: 0.06, chromaScale: 0.82)
            let cyan = OKLCHColor.fromOKLCH(l: 0.84, c: 0.11, h: 198)
                .mixedOKLCH(with: theme.rawAI, selfWeight: 0.65)
                .liftedOKLCH(deltaL: 0.07, chromaScale: 0.82)
            let magenta = OKLCHColor.fromOKLCH(l: 0.80, c: 0.13, h: 322)
                .mixedOKLCH(with: theme.rawPrimary, selfWeight: 0.74)
                .liftedOKLCH(deltaL: 0.07, chromaScale: 0.82)
            return (violet.color, cobalt.color, rose.color, cyan.color, magenta.color)
        } else {
            let violet = OKLCHColor.fromOKLCH(l: 0.60, c: 0.21, h: 300)
                .mixedOKLCH(with: theme.rawPrimary, selfWeight: 0.62)
            let cobalt = OKLCHColor.fromOKLCH(l: 0.64, c: 0.17, h: 240)
                .mixedOKLCH(with: theme.rawUser, selfWeight: 0.62)
            let rose = OKLCHColor.fromOKLCH(l: 0.68, c: 0.18, h: 350)
                .mixedOKLCH(with: theme.rawMeta, selfWeight: 0.70)
            let cyan = OKLCHColor.fromOKLCH(l: 0.74, c: 0.14, h: 200)
                .mixedOKLCH(with: theme.rawAI, selfWeight: 0.58)
            let magenta = OKLCHColor.fromOKLCH(l: 0.66, c: 0.19, h: 320)
                .mixedOKLCH(with: theme.rawMeta, selfWeight: 0.72)
            return (violet.color, cobalt.color, rose.color, cyan.color, magenta.color)
        }
    }

    public var body: some View {
        let colors = lobeColors

        ZStack {
            // Primary aurora lobes (violet, cobalt, rose)
            ZStack {
                radialLobe(
                    color: colors.violet,
                    center: UnitPoint(x: 0.22, y: 0.36),
                    radius: height * 0.68
                )
                radialLobe(
                    color: colors.cobalt,
                    center: UnitPoint(x: 0.78, y: 0.30),
                    radius: height * 0.64
                )
                radialLobe(
                    color: colors.rose,
                    center: UnitPoint(x: 0.50, y: 0.66),
                    radius: height * 0.58
                )
            }
            .offset(
                x: reduceMotion ? 0 : (drift ? 16 : -16),
                y: reduceMotion ? 0 : (drift ? 10 : -6)
            )
            .rotationEffect(.degrees(reduceMotion ? 0 : (drift ? 3.5 : -3.5)))
            .scaleEffect(reduceMotion ? 1.0 : (drift ? 1.10 : 0.98))

            // Secondary counter-drifting lobes (cyan, magenta)
            ZStack {
                radialLobe(
                    color: colors.cyan,
                    center: UnitPoint(x: 0.65, y: 0.54),
                    radius: height * 0.52
                )
                radialLobe(
                    color: colors.magenta,
                    center: UnitPoint(x: 0.34, y: 0.22),
                    radius: height * 0.48
                )
            }
            .opacity(theme.isLight ? 0.64 : 0.72)
            .offset(
                x: reduceMotion ? 0 : (drift ? -14 : 14),
                y: reduceMotion ? 0 : (drift ? -8 : 8)
            )
            .rotationEffect(.degrees(reduceMotion ? 0 : (drift ? -4.0 : 3.0)))
        }
        .frame(maxWidth: .infinity)
        .frame(height: height)
        .blur(radius: blurRadius)
        .opacity(baseOpacity)
        .mask(
            LinearGradient(
                stops: [
                    .init(color: .white, location: 0.0),
                    .init(color: .white.opacity(0.92), location: 0.48),
                    .init(color: .white.opacity(0.38), location: 0.78),
                    .init(color: .clear, location: 1.0),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        )
        .compositingGroup()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 18).repeatForever(autoreverses: true)) {
                drift = true
            }
        }
    }

    /// Multi-stop Gaussian-like falloff prevents grey midpoint banding across wide gamuts.
    private func radialLobe(color: Color, center: UnitPoint, radius: CGFloat) -> some View {
        RadialGradient(
            gradient: Gradient(stops: [
                .init(color: color, location: 0.0),
                .init(color: color.opacity(0.64), location: 0.24),
                .init(color: color.opacity(0.28), location: 0.50),
                .init(color: color.opacity(0.08), location: 0.76),
                .init(color: color.opacity(0.0), location: 1.0),
            ]),
            center: center,
            startRadius: 2,
            endRadius: radius
        )
    }
}
