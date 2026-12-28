import SwiftUI

/// Soft, slowly drifting multi-stop aurora glow matching `.landing-aura` in
/// `client/src/components/buddies/ChannelLanding.css`.
///
/// Layered radial glows in violet, cobalt blue, rose, and cyan bloom softly behind
/// the Workspace Home and Onboarding heroes without overpowering foreground copy.
public struct AuroraBackgroundView: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var drift = false

    public var height: CGFloat

    public init(height: CGFloat = 340) {
        self.height = height
    }

    private var baseOpacity: Double {
        theme.isLight ? 0.24 : 0.44
    }

    public var body: some View {
        ZStack {
            // Primary aurora lobes (violet 300°, blue 240°, rose 350°)
            ZStack {
                radialLobe(
                    color: OKLCHColor.fromOKLCH(l: 0.62, c: 0.20, h: 300).color,
                    center: UnitPoint(x: 0.24, y: 0.36),
                    radius: height * 0.62
                )
                radialLobe(
                    color: OKLCHColor.fromOKLCH(l: 0.66, c: 0.16, h: 240).color,
                    center: UnitPoint(x: 0.78, y: 0.32),
                    radius: height * 0.58
                )
                radialLobe(
                    color: OKLCHColor.fromOKLCH(l: 0.70, c: 0.17, h: 350).color,
                    center: UnitPoint(x: 0.52, y: 0.68),
                    radius: height * 0.54
                )
            }
            .offset(
                x: reduceMotion ? 0 : (drift ? 14 : -14),
                y: reduceMotion ? 0 : (drift ? 8 : -4)
            )
            .scaleEffect(reduceMotion ? 1.0 : (drift ? 1.08 : 0.98))

            // Secondary counter-drifting lobes (cyan 200°, magenta 320°)
            ZStack {
                radialLobe(
                    color: OKLCHColor.fromOKLCH(l: 0.76, c: 0.13, h: 200).color,
                    center: UnitPoint(x: 0.66, y: 0.55),
                    radius: height * 0.46
                )
                radialLobe(
                    color: OKLCHColor.fromOKLCH(l: 0.68, c: 0.18, h: 320).color,
                    center: UnitPoint(x: 0.34, y: 0.24),
                    radius: height * 0.44
                )
            }
            .opacity(0.68)
            .offset(
                x: reduceMotion ? 0 : (drift ? -12 : 12),
                y: reduceMotion ? 0 : (drift ? -6 : 6)
            )
        }
        .frame(height: height)
        .blur(radius: 46)
        .opacity(baseOpacity)
        .mask(
            LinearGradient(
                stops: [
                    .init(color: .white, location: 0.0),
                    .init(color: .white.opacity(0.88), location: 0.55),
                    .init(color: .clear, location: 1.0),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        )
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 16).repeatForever(autoreverses: true)) {
                drift = true
            }
        }
    }

    private func radialLobe(color: Color, center: UnitPoint, radius: CGFloat) -> some View {
        RadialGradient(
            gradient: Gradient(stops: [
                .init(color: color, location: 0.0),
                .init(color: color.opacity(0.45), location: 0.42),
                .init(color: .clear, location: 1.0),
            ]),
            center: center,
            startRadius: 2,
            endRadius: radius
        )
    }
}
