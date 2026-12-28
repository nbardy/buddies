import BuddiesUI
import BuddiesWire
import Foundation
import Testing

@Suite("Desktop-Unified Palette16, OKLCH Elevation & Bioluminescent Sigils")
struct ThemeAndSigilTests {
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

    @Test("ResolvedTheme derives dark & light polarities and semantic provider colors")
    func resolvedThemePolarityAndProviders() {
        let darkTheme = ResolvedTheme(key: "dracula", palette: .dracula)
        #expect(!darkTheme.isLight)
        #expect(darkTheme.colorScheme == .dark)
        #expect(darkTheme.keyShadowOpacity == 0.42)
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
        #expect(lightTheme.keyShadowOpacity == 0.14)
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
