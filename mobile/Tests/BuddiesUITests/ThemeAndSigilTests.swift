import BuddiesUI
import BuddiesWire
import Foundation
import SwiftUI
import Testing

@Suite("Desktop-Unified Palette16, OKLCH Elevation & Bioluminescent Sigils")
struct ThemeAndSigilTests {
    private static func lightness(of color: Color) -> Double {
        let resolved = color.resolve(in: EnvironmentValues())
        return OKLCHColor(
            r: Double(resolved.red),
            g: Double(resolved.green),
            b: Double(resolved.blue)
        ).toOKLCH.l
    }

    @Test("All 8 desktop built-in palettes exist and round-trip via JSON")
    func builtInPalettesRoundTrip() throws {
        #expect(Palette16.builtInOrder.count == 8)
        for key in Palette16.builtInOrder {
            let palette = try #require(Palette16.builtIn[key], "Missing built-in palette for \(key)")
            let data = try JSONEncoder().encode(palette)
            let decoded = try JSONDecoder().decode(Palette16.self, from: data)
            #expect(decoded == palette)
        }
        #expect(Palette16.dracula.bgCanvas == "#282a36")
        #expect(Palette16.solarized.bgCanvas == "#002b36")
    }

    @Test("OKLCH conversion round-trips accurately and detects polarity")
    func oklchRoundTripAndPolarity() {
        let draculaCanvas = OKLCHColor(hexString: Palette16.dracula.bgCanvas)!
        let (l, c, h) = draculaCanvas.toOKLCH
        let rebuilt = OKLCHColor.fromOKLCH(l: l, c: c, h: h)
        #expect(abs(draculaCanvas.r - rebuilt.r) < 0.01)
        #expect(abs(draculaCanvas.g - rebuilt.g) < 0.01)
        #expect(abs(draculaCanvas.b - rebuilt.b) < 0.01)

        // Dracula is dark (lum <= 0.18); light canvas is > 0.18
        #expect(draculaCanvas.relativeLuminance < 0.18)
        let lightCanvas = OKLCHColor(hexString: "#fdf6e3")!
        #expect(lightCanvas.relativeLuminance > 0.18)
    }

    @Test("OKLCH lift strictly brightens dark elevation steps while preserving hue")
    func oklchLiftPreservesHue() {
        let base = OKLCHColor(hexString: Palette16.dracula.bgCanvas)!
        let l0 = base.toOKLCH
        let l1 = base.liftedOKLCH(deltaL: 0.03).toOKLCH
        let l2 = base.liftedOKLCH(deltaL: 0.055).toOKLCH
        let l3 = base.liftedOKLCH(deltaL: 0.085).toOKLCH

        #expect(l1.l > l0.l)
        #expect(l2.l > l1.l)
        #expect(l3.l > l2.l)
        #expect(abs(l3.h - l0.h) < 1.5)
    }

    @Test("OKLCHColor.mixedOKLCH interpolates endpoints, midpoint, alpha, and shorter hue arc")
    func oklchMixedInterpolation() {
        let red = OKLCHColor.fromOKLCH(l: 0.6, c: 0.15, h: 350.0, alpha: 0.4)
        let orange = OKLCHColor.fromOKLCH(l: 0.8, c: 0.05, h: 10.0, alpha: 1.0)

        let fullSelf = red.mixedOKLCH(with: orange, selfWeight: 1.0)
        #expect(abs(fullSelf.r - red.r) < 0.01)
        #expect(abs(fullSelf.g - red.g) < 0.01)
        #expect(abs(fullSelf.b - red.b) < 0.01)
        #expect(abs(fullSelf.a - 0.4) < 0.001)

        let fullOther = red.mixedOKLCH(with: orange, selfWeight: 0.0)
        #expect(abs(fullOther.r - orange.r) < 0.01)
        #expect(abs(fullOther.g - orange.g) < 0.01)
        #expect(abs(fullOther.b - orange.b) < 0.01)
        #expect(abs(fullOther.a - 1.0) < 0.001)

        // Shorter arc between 350° and 10° passes through 0° (not 180°).
        let midpoint = red.mixedOKLCH(with: orange, selfWeight: 0.5)
        let midOKLCH = midpoint.toOKLCH
        #expect(abs(midOKLCH.l - 0.7) < 0.02)
        #expect(abs(midOKLCH.c - 0.10) < 0.02)
        #expect(midOKLCH.h < 15.0 || midOKLCH.h > 345.0)
        #expect(abs(midpoint.a - 0.7) < 0.001)

        // Mixing with an achromatic color preserves the chromatic hue.
        let tinted = red.mixedOKLCH(with: .white, selfWeight: 0.5).toOKLCH
        let redHue = red.toOKLCH.h
        let hueDelta = min(abs(tinted.h - redHue), 360.0 - abs(tinted.h - redHue))
        #expect(hueDelta < 3.0)
    }

    @Test("All 8 built-in palettes maintain strict elevSurface1..5 lightness ordering")
    func allBuiltInPalettesElevationOrdering() throws {
        for key in Palette16.builtInOrder {
            let palette = try #require(Palette16.builtIn[key], "Missing built-in palette for \(key)")
            let theme = ResolvedTheme(key: key, palette: palette)
            #expect(!theme.isLight, "Expected built-in palette \(key) to be dark")

            let l0 = Self.lightness(of: theme.paneCenter)
            let l1 = Self.lightness(of: theme.elevSurface1)
            let l2 = Self.lightness(of: theme.elevSurface2)
            let l3 = Self.lightness(of: theme.elevSurface3)
            let l4 = Self.lightness(of: theme.elevSurface4)
            let l5 = Self.lightness(of: theme.elevSurface5)

            #expect(l0 < l1, "\(key): expected paneCenter < elevSurface1 (\(l0) vs \(l1))")
            #expect(l1 < l2, "\(key): expected elevSurface1 < elevSurface2 (\(l1) vs \(l2))")
            #expect(l2 < l3, "\(key): expected elevSurface2 < elevSurface3 (\(l2) vs \(l3))")
            #expect(l3 < l4, "\(key): expected elevSurface3 < elevSurface4 (\(l3) vs \(l4))")
            #expect(l4 < l5, "\(key): expected elevSurface4 < elevSurface5 (\(l4) vs \(l5))")
        }

        // Verify light-polarity elevation ordering also increases monotonically toward white.
        var lightPalette = Palette16.solarized
        lightPalette.bgCanvas = "#fdf6e3"
        lightPalette.bgSurface = "#eee8d5"
        let lightTheme = ResolvedTheme(key: "solarized_light", palette: lightPalette)
        #expect(lightTheme.isLight)
        let ls = [
            Self.lightness(of: lightTheme.paneCenter),
            Self.lightness(of: lightTheme.elevSurface1),
            Self.lightness(of: lightTheme.elevSurface2),
            Self.lightness(of: lightTheme.elevSurface3),
            Self.lightness(of: lightTheme.elevSurface4),
            Self.lightness(of: lightTheme.elevSurface5),
        ]
        for idx in 0..<(ls.count - 1) {
            #expect(ls[idx] < ls[idx + 1], "light: expected level \(idx) < level \(idx + 1) (\(ls[idx]) vs \(ls[idx + 1]))")
        }
    }

    @Test("ResolvedTheme derives dark & light polarities and semantic provider colors")
    func resolvedThemePolarityAndProviders() {
        let darkTheme = ResolvedTheme(key: "dracula", palette: .dracula)
        #expect(!darkTheme.isLight)
        #expect(darkTheme.colorScheme == .dark)
        #expect(darkTheme.keyShadowOpacity >= 0.40)
        #expect(darkTheme.providerColor(for: "claude") == darkTheme.primary)
        #expect(darkTheme.providerColor(for: "codex") == darkTheme.meta)
        #expect(darkTheme.providerColor(for: "opencode") == darkTheme.success)
        #expect(darkTheme.providerColor(for: "gemini") == darkTheme.userBright)

        var lightPalette = Palette16.solarized
        lightPalette.bgCanvas = "#fdf6e3"
        lightPalette.bgSurface = "#eee8d5"
        let lightTheme = ResolvedTheme(key: "solarized_light", palette: lightPalette)
        #expect(lightTheme.isLight)
        #expect(lightTheme.colorScheme == .light)
        #expect(lightTheme.keyShadowOpacity <= 0.20)
        #expect(darkTheme.keyShadowOpacity > lightTheme.keyShadowOpacity)
    }

    @Test("SigilRenderer produces deterministic CGImages for Buddy and Workspace kinds")
    func sigilRendererDeterminism() throws {
        let h1 = SigilRenderer.hash32("Buddies UI Engineer")
        let h2 = SigilRenderer.hash32("Buddies UI Engineer")
        let h3 = SigilRenderer.hash32("Project Lead")
        #expect(h1 == h2)
        #expect(h1 != h3)

        let buddyImg = try #require(SigilRenderer.render(name: "Buddies UI Engineer", kind: .buddy, pixelSize: 64))
        #expect(buddyImg.width == 64)
        #expect(buddyImg.height == 64)

        let wsImg = try #require(SigilRenderer.render(name: "wave_sim", kind: .workspace, pixelSize: 64))
        #expect(wsImg.width == 64)
        #expect(wsImg.height == 64)
    }
}
