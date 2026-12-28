import BuddiesWire
import CoreGraphics
import Foundation
import SwiftUI

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Visual silhouette for ``AvatarView``.
/// Desktop Buddies uses crisp `8px` rounded-square sigils (`squircle`); `.circle` remains supported.
public enum AvatarShape: Sendable, Equatable {
    case circle
    case squircle
}

/// Optional status indicator dot overlaid on an ``AvatarView``.
public enum AvatarStatus: Sendable, Equatable {
    case idle
    case running
    case streaming
    case queued
    case error

    /// Maps a wire `RunState` directly to its avatar badge status.
    public static func from(_ runState: RunState) -> AvatarStatus {
        switch runState {
        case .idle: .idle
        case .queued: .queued
        case .running: .running
        case .streaming: .streaming
        }
    }

    public var color: Color {
        switch self {
        case .idle: BuddiesTheme.textTertiary
        case .running: BuddiesTheme.accent
        case .streaming: BuddiesTheme.success
        case .queued: BuddiesTheme.warning
        case .error: BuddiesTheme.danger
        }
    }

    public var accessibilityLabel: String {
        switch self {
        case .idle: "Idle"
        case .running: "Running"
        case .streaming: "Streaming"
        case .queued: "Queued"
        case .error: "Error"
        }
    }
}

// MARK: - Deterministic Bioluminescent Sigil Renderer (Port of desktop sigil/{genome,emblem,render}.ts)

/// Generates cached bioluminescent superformula kernel sigils and patterned silhouette
/// workspace emblems matching desktop's `BuddySigil` and `WorkspaceEmblem`
/// (`client/src/components/buddies/sigil/{genome,emblem,render}.ts`).
public enum SigilRenderer {
    public enum Kind: String, Sendable {
        case buddy
        case workspace
    }

    private final class ImageBox: NSObject {
        let image: CGImage
        init(_ image: CGImage) { self.image = image }
    }

    private nonisolated(unsafe) static let cache: NSCache<NSString, ImageBox> = {
        let c = NSCache<NSString, ImageBox>()
        c.countLimit = 256
        return c
    }()

    // Desktop constants (genome.ts / emblem.ts)
    private nonisolated static let latentDim = 32
    private nonisolated static let namedRows = 80
    private nonisolated static let cppnWeightCount = 6 * 8 + 9 * 8 + 9 + 8
    private nonisolated static let sigilDecoderRows = namedRows + cppnWeightCount
    private nonisolated static let emblemDecoderRows = 16
    private nonisolated static let lutSize = 256
    private nonisolated static let radialLutSize = 512
    private nonisolated static let emblemEdgeOpacity: Float = 0.10

    // Fixed seeded random projection decoders matching desktop's exact seeds and layout.
    private nonisolated static let sigilDecoder: [Double] = buildDecoder(
        seed: hash32("buddy-sigil-decoder-v2"),
        rows: sigilDecoderRows
    )
    private nonisolated static let emblemDecoder: [Double] = buildDecoder(
        seed: hash32("workspace-emblem-decoder-v1"),
        rows: emblemDecoderRows
    )

    private nonisolated static func buildDecoder(seed: UInt32, rows: Int) -> [Double] {
        var rng = GaussianStream(seed: seed)
        let scale = 1.0 / Double(latentDim).squareRoot()
        var weights = [Double](repeating: 0, count: rows * latentDim)
        for i in 0..<weights.count {
            weights[i] = rng.next() * scale
        }
        return weights
    }

    /// Renders (or returns cached) a crisp glowing sigil image for `seedName`.
    public nonisolated static func render(name: String, kind: Kind = .buddy, pixelSize: Int = 96) -> CGImage? {
        let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = "\(kind.rawValue):\(pixelSize):\(normalized)" as NSString
        if let hit = cache.object(forKey: key) {
            return hit.image
        }

        let image = renderFresh(name: normalized.isEmpty ? "buddy" : normalized, kind: kind, pixelSize: pixelSize)
        if let image {
            cache.setObject(ImageBox(image), forKey: key)
        }
        return image
    }

    /// Desktop's exact `hash32` from `client/src/components/buddies/sigil/genome.ts`.
    public nonisolated static func hash32(_ text: String) -> UInt32 {
        var h1: UInt32 = 0xDEADBEEF
        var h2: UInt32 = 0x41C6CE57
        for unit in text.utf16 {
            let c = UInt32(unit)
            h1 = (h1 ^ c) &* 2_654_435_761
            h2 = (h2 ^ c) &* 1_597_334_677
        }
        h1 = ((h1 ^ (h1 >> 16)) &* 2_246_822_507) ^ ((h2 ^ (h2 >> 13)) &* 3_266_489_909)
        return h1
    }

    // MARK: - Genome Types

    private struct BasisMix {
        let cppn: Float
        let rings: Float
        let noise: Float
        let bands: Float
    }

    private struct PaletteParams {
        let hue: Double
        let spread: Double
        let curve: Double
        let chroma: Double
        let chromaMid: Double
        let lightLow: Double
        let lightHigh: Double
        let polarity: Double
    }

    private struct FieldUniforms {
        var frameZoom: Float
        let frameCenterX: Float
        let frameCenterY: Float
        let frameCos: Float
        let frameSin: Float

        let symOrder: Float
        let symK0: Float
        let symBlend: Float
        let symAmount: Float
        let symMirror: Float

        let warpAmount: Float
        let warpFreq: Float
        let warpOffsetX: Float
        let warpOffsetY: Float

        let outerMix: BasisMix
        let ringsFreq: Float
        let ringsPhase: Float
        let ringsCX: Float
        let ringsCY: Float

        let bandsFreq: Float
        let bandsCos: Float
        let bandsSin: Float
        let noiseFreq: Float
        let gain: Float

        let postAmount: Float
        let postLevels: Float
        let postSoftness: Float

        let contourWidth: Float
        let contourCount: Float
        let contourInk: Double

        let maskAspect: Float
        let maskInvAspect: Float
        let maskExponent: Float
        let maskRadius: Float
        let maskSoftness: Float
        let maskWarp: Float
        let maskWarpFreq: Float
        let maskWarpPhase: Float
        let profileAngle: Float
        let profileBias: Float

        let innerFill: Double
        let innerFillTone: Double
        let innerStrength: Float
        let innerZoom: Float
        let innerOffsetX: Float
        let innerOffsetY: Float
        let innerCos: Float
        let innerSin: Float
        let innerMix: BasisMix

        let grain: Float
        let vignette: Float
        let grainSeed: Float

        let w1a: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>)
        let w1b: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>)
        let w2a: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>)
        let w2b: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>)
        let w3a: SIMD4<Float>
        let w3b: SIMD4<Float>
        let w3bias: Float
        let act0: SIMD4<Float>
        let act1: SIMD4<Float>
        let act0Swz: SIMD4<Float>
        let act1Swz: SIMD4<Float>
        let actFreq: Float
    }

    private struct DecodedSigil {
        let palette: PaletteParams
        let bgL: Double
        let bgC: Double
        let bgH: Double
        var uniforms: FieldUniforms
    }

    private struct KernelParams {
        let lobes: Double
        let n1: Double
        let n2: Double
        let n3: Double
        let scale0: Double
        let scale1: Double
        let radius: Float
        let softness: Float
        let cosRot: Float
        let sinRot: Float
        let warp: Float
        let warpFreq: Float
        let warpPhase: Float
    }

    private struct DecodedEmblem {
        let field: DecodedSigil
        let groundL: Double
        let groundC: Double
        let groundH: Double
        let kernel: KernelParams
    }

    // MARK: - Genome Decoding (exact match to genome.ts & emblem.ts)

    private nonisolated static func project(_ decoder: [Double], _ z: [Double], rows: Int) -> [Double] {
        var out = [Double](repeating: 0, count: rows)
        for r in 0..<rows {
            let base = r * latentDim
            var sum = 0.0
            for i in 0..<latentDim {
                sum += decoder[base + i] * z[i]
            }
            out[r] = sum
        }
        return out
    }

    private nonisolated static func latent(prefix: String, name: String) -> [Double] {
        var rng = GaussianStream(seed: hash32(prefix + name))
        var z = [Double](repeating: 0, count: latentDim)
        for i in 0..<latentDim {
            z[i] = rng.next()
        }
        return z
    }

    private nonisolated static func basisMix(geometric: Double, take: () -> Double) -> BasisMix {
        let t0 = take()
        let t1 = take()
        let t2 = take()
        let t3 = take()
        let cppn = exp(-1.2 * geometric + 0.8 * t0)
        let rings = exp(1.0 * geometric + 0.8 * t1 - 0.3)
        let noise = exp(-0.6 * geometric + 0.8 * t2 - 1.6)
        let bands = exp(0.8 * geometric + 0.8 * t3 - 0.6)
        let total = cppn + rings + noise + bands
        return BasisMix(
            cppn: Float(cppn / total),
            rings: Float(rings / total),
            noise: Float(noise / total),
            bands: Float(bands / total)
        )
    }

    private nonisolated static func decodeGenome(z: [Double], seed: UInt32) -> DecodedSigil {
        let projected = project(sigilDecoder, z, rows: sigilDecoderRows)
        var cursor = 0
        func take() -> Double {
            let v = projected[cursor]
            cursor += 1
            return v
        }

        let geometric = tanh(z[2])
        let busy = z[3]
        let luminous = z[4]
        let strokey = z[5]

        var hue = (atan2(z[1], z[0]) * 180.0 / .pi).truncatingRemainder(dividingBy: 360.0)
        if hue < 0 { hue += 360.0 }

        let chroma = lerp(0.08, 0.21, sig(0.9 * luminous + 0.6 * take()))
        let lightLow = lerp(0.42, 0.58, sig(take()))
        let spread = 200.0 * tanh(0.7 * take())
        let curve = 0.6 * tanh(take())
        let chromaMid = lerp(-0.4, 0.8, sig(take()))
        let lightHigh = min(0.96, lightLow + lerp(0.35, 0.6, sig(take() + 0.5 * luminous)))
        let polarity = sig(4.0 * take() - 4.5)

        let bgDark = lerp(0.13, 0.24, sig(take()))
        let bgLight = lerp(0.86, 0.95, sig(take()))
        let bgL = lerp(bgDark, bgLight, polarity)
        let bgC = chroma * lerp(0.2, 0.8, sig(take()))
        let bgH = hue + 40.0 * tanh(take())

        let frameZoom = Float(lerp(0.5, 1.3, sig(0.9 * busy + 0.6 * take())))
        let frameCX = Float(0.25 * tanh(take()))
        let frameCY = Float(0.25 * tanh(take()))
        let frameRot = .pi * tanh(take())

        let symOrder = lerp(1.0, 8.0, sig(take()))
        let symK0 = floor(symOrder)
        let symBlend = smoothstep(0.35, 0.65, symOrder - symK0)
        let symAmount = Float(sig(1.6 * geometric + 0.8 * take() - 0.2))
        let symMirror = Float(sig(1.2 * take()))

        let warpAmount = Float(lerp(0.0, 0.6, sig(-1.8 * geometric + 0.8 * take() - 0.8)))
        let warpFreq = Float(lerp(0.3, 1.1, sig(take())))
        let warpOX = Float(10.0 * take())
        let warpOY = Float(10.0 * take())

        let outerMix = basisMix(geometric: geometric, take: take)

        let ringsFreq = Float(lerp(2.0, 9.0, sig(0.8 * busy + 0.6 * take())))
        let ringsPhase = Float(.pi * take())
        let ringsCX = Float(0.5 * tanh(take()))
        let ringsCY = Float(0.5 * tanh(take()))

        let bandsFreq = Float(lerp(1.5, 6.0, sig(0.8 * busy + 0.6 * take())))
        let bandsAngle = .pi * take()
        let noiseFreq = Float(lerp(0.3, 1.2, sig(0.7 * busy + 0.6 * take())))
        let gain = Float(lerp(1.2, 4.0, sig(take())))

        let postAmount = Float(sig(2.0 * geometric + 0.8 * take() + 0.3))
        let postLevels = Float(lerp(2.0, 7.0, sig(0.8 * busy + 0.6 * take())))
        let postSoftness = Float(lerp(0.0, 0.25, sig(-1.5 * geometric + take() - 1.0)))

        let contourWidth = Float(max(0.0, lerp(-1.5, 3.0, sig(take()))))
        let contourCount = Float(lerp(2.0, 6.0, sig(0.7 * busy + 0.6 * take())))
        let contourInk = sig(1.5 * take())

        let maskRadius = Float(lerp(0.5, 0.7, sig(take())))
        let maskKernel = sig(1.2 * take())
        let maskSoftness = Float(lerp(0.002, 0.012, sig(-geometric + take() - 1.0)))
        let maskWarp = Float(lerp(0.06, 0.38, sig(-0.6 * geometric + take())))
        let maskWarpFreq = Float(lerp(0.9, 2.4, sig(take())))
        let maskWarpPhase = Float(10.0 * take())
        let profileAngle = Float(.pi * tanh(take()))
        let profileBias = Float(sig(1.5 * take() + 0.5))

        let maskAspect = Float(lerp(0.72, 1.3, maskKernel))
        let maskExponent = Float(lerp(6.0, 2.0, maskKernel))

        let innerFill = lerp(0.0, 0.6, sig(1.3 * take() - 1.0))
        let innerFillTone = lerp(0.0, 0.35, sig(1.5 * take()))
        let innerStrength = Float(lerp(0.05, 0.2, sig(take())))
        let innerZoom = Float(lerp(0.6, 1.6, sig(take())))
        let innerRot = .pi * tanh(take())
        let innerOX = Float(2.0 * take())
        let innerOY = Float(2.0 * take())
        let innerMix = basisMix(geometric: -geometric, take: take)

        let grain = Float(lerp(0.0, 0.05, sig(take() - 0.5)))
        let vignette = Float(lerp(0.0, 0.35, sig(take())))

        // Strokes rows are consumed for ordering parity (unused for pixel pass).
        _ = strokey
        cursor = namedRows

        let layer1Scale = 1.1 * (1.0 + 0.3 * tanh(busy))
        var l1 = [Float](repeating: 0, count: 48)
        for i in 0..<48 { l1[i] = Float(take() * layer1Scale) }
        var l2 = [Float](repeating: 0, count: 72)
        for i in 0..<72 { l2[i] = Float(take() * 1.2) }
        var outW = [Float](repeating: 0, count: 9)
        for i in 0..<9 { outW[i] = Float(take() * 1.5) }
        var act = [Float](repeating: 0, count: 8)
        for i in 0..<8 { act[i] = Float(sig(1.5 * take())) }
        let actFreq = Float(lerp(0.8, 2.0, sig(z[6])))

        @inline(__always) func v4(_ arr: [Float], _ off: Int) -> SIMD4<Float> {
            SIMD4<Float>(arr[off], arr[off + 1], arr[off + 2], arr[off + 3])
        }

        let act0 = v4(act, 0)
        let act1 = v4(act, 4)

        let uniforms = FieldUniforms(
            frameZoom: frameZoom,
            frameCenterX: frameCX,
            frameCenterY: frameCY,
            frameCos: Float(cos(frameRot)),
            frameSin: Float(sin(frameRot)),
            symOrder: Float(symOrder),
            symK0: Float(symK0),
            symBlend: Float(symBlend),
            symAmount: symAmount,
            symMirror: symMirror,
            warpAmount: warpAmount,
            warpFreq: warpFreq,
            warpOffsetX: warpOX,
            warpOffsetY: warpOY,
            outerMix: outerMix,
            ringsFreq: ringsFreq,
            ringsPhase: ringsPhase,
            ringsCX: ringsCX,
            ringsCY: ringsCY,
            bandsFreq: bandsFreq,
            bandsCos: Float(cos(bandsAngle)),
            bandsSin: Float(sin(bandsAngle)),
            noiseFreq: noiseFreq,
            gain: gain,
            postAmount: postAmount,
            postLevels: postLevels,
            postSoftness: postSoftness,
            contourWidth: contourWidth,
            contourCount: contourCount,
            contourInk: contourInk,
            maskAspect: maskAspect,
            maskInvAspect: 1.0 / maskAspect,
            maskExponent: maskExponent,
            maskRadius: maskRadius,
            maskSoftness: maskSoftness,
            maskWarp: maskWarp,
            maskWarpFreq: maskWarpFreq,
            maskWarpPhase: maskWarpPhase,
            profileAngle: profileAngle,
            profileBias: profileBias,
            innerFill: innerFill,
            innerFillTone: innerFillTone,
            innerStrength: innerStrength,
            innerZoom: innerZoom,
            innerOffsetX: innerOX,
            innerOffsetY: innerOY,
            innerCos: Float(cos(innerRot)),
            innerSin: Float(sin(innerRot)),
            innerMix: innerMix,
            grain: grain,
            vignette: vignette,
            grainSeed: Float(seed % 1000),
            w1a: (v4(l1, 0), v4(l1, 8), v4(l1, 16), v4(l1, 24), v4(l1, 32), v4(l1, 40)),
            w1b: (v4(l1, 4), v4(l1, 12), v4(l1, 20), v4(l1, 28), v4(l1, 36), v4(l1, 44)),
            w2a: (
                v4(l2, 0), v4(l2, 8), v4(l2, 16), v4(l2, 24), v4(l2, 32),
                v4(l2, 40), v4(l2, 48), v4(l2, 56), v4(l2, 64)
            ),
            w2b: (
                v4(l2, 4), v4(l2, 12), v4(l2, 20), v4(l2, 28), v4(l2, 36),
                v4(l2, 44), v4(l2, 52), v4(l2, 60), v4(l2, 68)
            ),
            w3a: v4(outW, 0),
            w3b: v4(outW, 4),
            w3bias: outW[8],
            act0: act0,
            act1: act1,
            act0Swz: SIMD4<Float>(act0.w, act0.z, act0.y, act0.x),
            act1Swz: SIMD4<Float>(act1.w, act1.z, act1.y, act1.x),
            actFreq: actFreq
        )

        let palette = PaletteParams(
            hue: hue,
            spread: spread,
            curve: curve,
            chroma: chroma,
            chromaMid: chromaMid,
            lightLow: lightLow,
            lightHigh: lightHigh,
            polarity: polarity
        )

        return DecodedSigil(palette: palette, bgL: bgL, bgC: bgC, bgH: bgH, uniforms: uniforms)
    }

    private nonisolated static func decodeEmblem(z: [Double], seed: UInt32) -> DecodedEmblem {
        let projected = project(emblemDecoder, z, rows: emblemDecoderRows)
        var cursor = 0
        func take() -> Double {
            let v = projected[cursor]
            cursor += 1
            return v
        }

        var base = decodeGenome(z: z, seed: seed)
        let lightLow = lerp(0.5, 0.64, sig(take()))
        let lightHigh = min(0.97, lightLow + lerp(0.25, 0.4, sig(take())))
        let groundL = lerp(0.13, 0.19, sig(take()))
        let groundC = base.palette.chroma * lerp(0.2, 0.45, sig(take()))
        let groundH = base.palette.hue + 30.0 * tanh(take())

        let lobes = lerp(2.6, 8.4, sig(1.1 * take()))
        let n1 = lerp(0.45, 4.0, sig(take()))
        let n2 = lerp(0.8, 4.5, sig(take()))
        let n3 = lerp(0.8, 4.5, sig(take()))
        let m0 = floor(lobes)
        let scale0 = 1.0 / max(maxSuperformulaRadius(m: m0, n1: n1, n2: n2, n3: n3), 1e-4)
        let scale1 = 1.0 / max(maxSuperformulaRadius(m: m0 + 1.0, n1: n1, n2: n2, n3: n3), 1e-4)
        let radius = Float(lerp(0.52, 0.70, sig(take())))
        let softness = Float(lerp(0.05, 0.14, sig(take())))
        let rotation = .pi * tanh(take())
        let warp = Float(lerp(0.05, 0.24, sig(take())))
        let warpFreq = Float(lerp(0.9, 2.2, sig(take())))
        let warpPhase = Float(10.0 * take())

        base.uniforms.frameZoom *= 1.8

        let palette = PaletteParams(
            hue: base.palette.hue,
            spread: base.palette.spread,
            curve: base.palette.curve,
            chroma: base.palette.chroma,
            chromaMid: base.palette.chromaMid,
            lightLow: lightLow,
            lightHigh: lightHigh,
            polarity: 0.0
        )

        let field = DecodedSigil(
            palette: palette,
            bgL: base.bgL,
            bgC: base.bgC,
            bgH: base.bgH,
            uniforms: base.uniforms
        )

        let kernel = KernelParams(
            lobes: lobes,
            n1: n1,
            n2: n2,
            n3: n3,
            scale0: scale0,
            scale1: scale1,
            radius: radius,
            softness: softness,
            cosRot: Float(cos(rotation)),
            sinRot: Float(sin(rotation)),
            warp: warp,
            warpFreq: warpFreq,
            warpPhase: warpPhase
        )

        return DecodedEmblem(field: field, groundL: groundL, groundC: groundC, groundH: groundH, kernel: kernel)
    }

    // MARK: - Palette LUT

    private nonisolated static func paletteRgb(_ p: PaletteParams, t: Double) -> (Float, Float, Float) {
        let hue = p.hue + p.spread * (t - 0.5) + p.curve * 60.0 * sin(.pi * t)
        let lightness = p.lightLow + (p.lightHigh - p.lightLow) * t
        let l = lightness + (1.15 - 2.0 * lightness) * p.polarity
        let c = max(0.0, p.chroma * (1.0 + p.chromaMid * sin(.pi * t)))
        let rgb = OKLCHColor.fromOKLCH(l: l, c: c, h: hue)
        return (Float(rgb.r), Float(rgb.g), Float(rgb.b))
    }

    private nonisolated static func buildPaletteLUT(_ p: PaletteParams) -> [(Float, Float, Float)] {
        var lut = [(Float, Float, Float)](repeating: (0, 0, 0), count: lutSize)
        let inv = 1.0 / Double(lutSize - 1)
        for i in 0..<lutSize {
            lut[i] = paletteRgb(p, t: Double(i) * inv)
        }
        return lut
    }

    @inline(__always)
    private nonisolated static func sampleLUT(_ lut: [(Float, Float, Float)], _ t: Float) -> (Float, Float, Float) {
        let tc = min(1.0, max(0.0, t)) * Float(lutSize - 1)
        let i0 = Int(tc)
        let i1 = min(lutSize - 1, i0 + 1)
        let f = tc - Float(i0)
        let c0 = lut[i0]
        let c1 = lut[i1]
        return (
            c0.0 + (c1.0 - c0.0) * f,
            c0.1 + (c1.1 - c0.1) * f,
            c0.2 + (c1.2 - c0.2) * f
        )
    }

    // MARK: - Fast Shader Primitives (NEON SIMD4 + GLSL parity)

    @inline(__always)
    private nonisolated static func fract(_ x: Float) -> Float {
        x - floor(x)
    }

    @inline(__always)
    private nonisolated static func glMod(_ x: Float, _ y: Float) -> Float {
        x - y * floor(x / y)
    }

    @inline(__always)
    private nonisolated static func shaderHash(_ px: Float, _ py: Float) -> Float {
        var x = fract(px * 123.34)
        var y = fract(py * 456.21)
        let d = x * (x + 45.32) + y * (y + 45.32)
        x += d
        y += d
        return fract(x * y)
    }

    @inline(__always)
    private nonisolated static func latticeHash(_ ix: Int32, _ iy: Int32) -> Float {
        // Fast integer hash for value noise (identical visual smoothness, ~3x faster on ARM64 than float fract hash).
        var h = (ix &* 374_761_393) &+ (iy &* 668_265_263)
        h = (h ^ (h >> 13)) &* 1_274_126_177
        h = h ^ (h >> 16)
        return Float(UInt32(bitPattern: h) & 0x00FF_FFFF) * (1.0 / 16_777_216.0)
    }

    @inline(__always)
    private nonisolated static func vnoise(_ px: Float, _ py: Float) -> Float {
        let fx0 = floor(px)
        let fy0 = floor(py)
        let ix = Int32(fx0)
        let iy = Int32(fy0)
        let fx = px - fx0
        let fy = py - fy0
        let ux = fx * fx * (3.0 - 2.0 * fx)
        let uy = fy * fy * (3.0 - 2.0 * fy)
        let h00 = latticeHash(ix, iy)
        let h10 = latticeHash(ix &+ 1, iy)
        let h01 = latticeHash(ix, iy &+ 1)
        let h11 = latticeHash(ix &+ 1, iy &+ 1)
        let nx0 = h00 + (h10 - h00) * ux
        let nx1 = h01 + (h11 - h01) * ux
        return nx0 + (nx1 - nx0) * uy
    }

    @inline(__always)
    private nonisolated static func fbm(_ px0: Float, _ py0: Float, octaves: Int = 4) -> Float {
        var px = px0
        var py = py0
        var s: Float = 0.0
        var a: Float = 0.5
        var norm: Float = 0.0
        for _ in 0..<octaves {
            s += a * vnoise(px, py)
            norm += a
            px = px * 2.03 + 17.1
            py = py * 2.03 + 9.3
            a *= 0.5
        }
        return s / norm
    }

    @inline(__always)
    private nonisolated static func radialNoise(theta: Float, frequency: Float, phase: Float) -> Float {
        var cx = cosf(theta) * frequency + phase
        var cy = sinf(theta) * frequency + phase
        var s: Float = 0.0
        var a: Float = 0.5
        for _ in 0..<3 {
            s += a * vnoise(cx, cy)
            cx = cx * 2.1 + 7.3
            cy = cy * 2.1 + 7.3
            a *= 0.45
        }
        return (s / 0.7) * 2.0 - 1.0
    }

    @inline(__always)
    private nonisolated static func fastTanh(_ x: Float) -> Float {
        let c = min(3.0, max(-3.0, x))
        let c2 = c * c
        return c * (27.0 + c2) / (27.0 + 9.0 * c2)
    }

    @inline(__always)
    private nonisolated static func fastTanh4(_ x: SIMD4<Float>) -> SIMD4<Float> {
        let lo = SIMD4<Float>(repeating: -3.0)
        let hi = SIMD4<Float>(repeating: 3.0)
        let c = x.clamped(lowerBound: lo, upperBound: hi)
        let c2 = c * c
        return c * (SIMD4<Float>(repeating: 27.0) + c2) / (SIMD4<Float>(repeating: 27.0) + SIMD4<Float>(repeating: 9.0) * c2)
    }

    /// Vectorized minimax sine over `SIMD4<Float>` (max error < 0.0003 across all inputs).
    @inline(__always)
    private nonisolated static func fastSin4(_ x: SIMD4<Float>) -> SIMD4<Float> {
        let invTwoPi = SIMD4<Float>(repeating: 0.15915494)
        let twoPi = SIMD4<Float>(repeating: 6.2831853)
        let pi = SIMD4<Float>(repeating: 3.1415927)
        let halfPi = SIMD4<Float>(repeating: 1.5707964)
        var t = x - twoPi * (x * invTwoPi + SIMD4<Float>(repeating: 0.5)).rounded(.down)
        // Fold [π/2, π] and [-π, -π/2] into [-π/2, π/2].
        let hiMask = t .> halfPi
        let loMask = t .< -halfPi
        t.replace(with: pi - t, where: hiMask)
        t.replace(with: -pi - t, where: loMask)
        let t2 = t * t
        // Minimax odd polynomial on [-π/2, π/2].
        return t * (SIMD4<Float>(repeating: 1.0) + t2 * (
            SIMD4<Float>(repeating: -0.16666655) + t2 * (
                SIMD4<Float>(repeating: 0.00833216) + t2 * SIMD4<Float>(repeating: -0.00019515)
            )
        ))
    }

    @inline(__always)
    private nonisolated static func act4(_ u: SIMD4<Float>, _ m: SIMD4<Float>, _ freq: Float) -> SIMD4<Float> {
        let s = fastSin4(u * freq)
        let th = fastTanh4(u)
        return s + (th - s) * m
    }

    @inline(__always)
    private nonisolated static func superellipse(_ px: Float, _ py: Float, _ invAspect: Float, _ aspect: Float, _ n: Float) -> Float {
        let ax = abs(px * invAspect) + 1e-6
        let ay = abs(py * aspect) + 1e-6
        return powf(powf(ax, n) + powf(ay, n), 1.0 / n)
    }

    @inline(__always)
    private nonisolated static func evalCPPN(
        _ u: FieldUniforms,
        px: Float,
        py: Float,
        r: Float,
        d: Float,
        noise: Float
    ) -> Float {
        let nIn = (noise * 2.0 - 1.0) * 0.5
        var ha = u.w1a.5
        ha += u.w1a.0 * px
        ha += u.w1a.1 * py
        ha += u.w1a.2 * r
        ha += u.w1a.3 * d
        ha += u.w1a.4 * nIn

        var hb = u.w1b.5
        hb += u.w1b.0 * px
        hb += u.w1b.1 * py
        hb += u.w1b.2 * r
        hb += u.w1b.3 * d
        hb += u.w1b.4 * nIn

        ha = act4(ha, u.act0, u.actFreq)
        hb = act4(hb, u.act1, u.actFreq)

        var ga = u.w2a.8
        ga += u.w2a.0 * ha.x
        ga += u.w2a.1 * ha.y
        ga += u.w2a.2 * ha.z
        ga += u.w2a.3 * ha.w
        ga += u.w2a.4 * hb.x
        ga += u.w2a.5 * hb.y
        ga += u.w2a.6 * hb.z
        ga += u.w2a.7 * hb.w

        var gb = u.w2b.8
        gb += u.w2b.0 * ha.x
        gb += u.w2b.1 * ha.y
        gb += u.w2b.2 * ha.z
        gb += u.w2b.3 * ha.w
        gb += u.w2b.4 * hb.x
        gb += u.w2b.5 * hb.y
        gb += u.w2b.6 * hb.z
        gb += u.w2b.7 * hb.w

        ga = act4(ga, u.act0Swz, u.actFreq)
        gb = act4(gb, u.act1Swz, u.actFreq)

        let pA = ga * u.w3a
        let pB = gb * u.w3b
        let dot: Float = (pA.x + pA.y) + (pA.z + pA.w) + (pB.x + pB.y) + (pB.z + pB.w) + u.w3bias
        return fastTanh(dot)
    }

    @inline(__always)
    private nonisolated static func foldPoint(_ px: Float, _ py: Float, k: Float, mirror: Float) -> (Float, Float) {
        let seg: Float = 6.2831853 / k
        let halfSeg = seg * 0.5
        let a = atan2f(py, px)
        var af = glMod(a + halfSeg, seg) - halfSeg
        af = af + (abs(af) - af) * mirror
        let len = (px * px + py * py).squareRoot()
        return (len * cosf(af), len * sinf(af))
    }

    @inline(__always)
    private nonisolated static func evalField(_ u: FieldUniforms, _ px0: Float, _ py0: Float, k: Float, mix: BasisMix) -> Float {
        var px = px0
        var py = py0
        if u.symAmount > 0.001 {
            let folded = foldPoint(px0, py0, k: k, mirror: u.symMirror)
            px = px0 + (folded.0 - px0) * u.symAmount
            py = py0 + (folded.1 - py0) * u.symAmount
        }
        if u.warpAmount > 0.001 {
            let wx = fbm(px * u.warpFreq + u.warpOffsetX, py * u.warpFreq + u.warpOffsetY, octaves: 3) - 0.5
            let wy = fbm(px * u.warpFreq + u.warpOffsetY + 5.2, py * u.warpFreq + u.warpOffsetX + 5.2, octaves: 3) - 0.5
            let scale = u.warpAmount * 2.0
            px += scale * wx
            py += scale * wy
        }

        let needNoise = mix.noise > 0.005 || mix.cppn > 0.005
        let n: Float = needNoise ? fbm(px * u.noiseFreq + 3.7, py * u.noiseFreq + 3.7, octaves: 4) : 0.5

        var f: Float = 0.0
        if mix.cppn > 0.005 {
            let r = (px * px + py * py).squareRoot()
            let d = superellipse(px, py, u.maskInvAspect, u.maskAspect, u.maskExponent)
            f += mix.cppn * evalCPPN(u, px: px, py: py, r: r, d: d, noise: n)
        }
        if mix.rings > 0.005 {
            let dx = px - u.ringsCX
            let dy = py - u.ringsCY
            f += mix.rings * sinf((dx * dx + dy * dy).squareRoot() * u.ringsFreq + u.ringsPhase)
        }
        if mix.noise > 0.005 {
            f += mix.noise * (n * 2.0 - 1.0) * 1.6
        }
        if mix.bands > 0.005 {
            f += mix.bands * sinf((px * u.bandsCos + py * u.bandsSin) * u.bandsFreq)
        }
        return 0.5 + 0.5 * fastTanh(u.gain * f)
    }

    @inline(__always)
    private nonisolated static func evalFieldAt(_ u: FieldUniforms, _ px: Float, _ py: Float, mix: BasisMix) -> Float {
        if u.symAmount <= 0.001 || u.symBlend <= 0.001 {
            return evalField(u, px, py, k: u.symK0, mix: mix)
        }
        if u.symBlend >= 0.999 {
            return evalField(u, px, py, k: u.symK0 + 1.0, mix: mix)
        }
        let f0 = evalField(u, px, py, k: u.symK0, mix: mix)
        let f1 = evalField(u, px, py, k: u.symK0 + 1.0, mix: mix)
        return f0 + (f1 - f0) * u.symBlend
    }

    @inline(__always)
    private nonisolated static func patternColor(
        t: Float,
        fw: Float,
        u: FieldUniforms,
        lut: [(Float, Float, Float)],
        ink: (Float, Float, Float),
        contourScale: Float
    ) -> (Float, Float, Float) {
        let px = t * u.postLevels
        let soft = max(u.postSoftness, fw * u.postLevels)
        let fp = fract(px)
        let stepped = (floor(px) + smoothstepF(0.5 - soft, 0.5 + soft, fp)) / u.postLevels
        let tq = min(1.0, max(0.0, t + (stepped - t) * u.postAmount))
        var col = sampleLUT(lut, tq)

        let cw = u.contourWidth * contourScale
        if cw > 0.01 && fw < 0.35 {
            let cx = t * u.contourCount
            let fc = fract(cx)
            let distPx = min(fc, 1.0 - fc) / max(fw * u.contourCount, 1e-5)
            // Fade contours out across atan2 symmetry fold discontinuities to avoid 1px diagonal cracks.
            let jumpFade = 1.0 - smoothstepF(0.18, 0.35, fw)
            let line = (1.0 - min(1.0, max(0.0, distPx - cw * 0.5))) * jumpFade
            col = (
                col.0 + (ink.0 - col.0) * line,
                col.1 + (ink.1 - col.1) * line,
                col.2 + (ink.2 - col.2) * line
            )
        }
        return col
    }

    // MARK: - Angular LUT Builders (replaces per-pixel pow/trig/radialNoise)

    private nonisolated static func buildKernelRadiusLUT(_ k: KernelParams) -> [Float] {
        var lut = [Float](repeating: 0, count: radialLutSize)
        let m0 = floor(k.lobes)
        let blend = smoothstep(0.35, 0.65, k.lobes - m0)
        let twoPi = Float.pi * 2.0
        for i in 0..<radialLutSize {
            let theta = (Float(i) / Float(radialLutSize)) * twoPi - Float.pi
            let r0 = superformula(theta: Double(theta), m: m0, n1: k.n1, n2: k.n2, n3: k.n3) * k.scale0
            let r1 = superformula(theta: Double(theta), m: m0 + 1.0, n1: k.n1, n2: k.n2, n3: k.n3) * k.scale1
            let r = Float(r0 + (r1 - r0) * blend)
            let wobble = 1.0 + k.warp * radialNoise(theta: theta, frequency: k.warpFreq, phase: k.warpPhase)
            lut[i] = max(1e-3, k.radius * r * wobble)
        }
        return lut
    }

    private nonisolated static func buildMaskRadiusLUT(_ u: FieldUniforms) -> [Float] {
        var lut = [Float](repeating: 0, count: radialLutSize)
        let twoPi = Float.pi * 2.0
        for i in 0..<radialLutSize {
            let theta = (Float(i) / Float(radialLutSize)) * twoPi - Float.pi
            let side = smoothstepF(-0.3, 1.0, cosf(theta - u.profileAngle))
            let weight = 1.0 + (side - 1.0) * u.profileBias
            let rn = radialNoise(theta: theta, frequency: u.maskWarpFreq, phase: u.maskWarpPhase)
            lut[i] = u.maskRadius * (1.0 + u.maskWarp * weight * rn)
        }
        return lut
    }

    @inline(__always)
    private nonisolated static func sampleRadialLUT(_ lut: [Float], theta: Float) -> Float {
        let twoPi: Float = 6.2831853
        let norm = (theta + Float.pi) * (Float(radialLutSize) / twoPi)
        let i0 = Int(floor(norm)) & (radialLutSize - 1)
        let i1 = (i0 + 1) & (radialLutSize - 1)
        let f = norm - floor(norm)
        return lut[i0] + (lut[i1] - lut[i0]) * f
    }

    // MARK: - Main Renderer

    private nonisolated static func renderFresh(name: String, kind: Kind, pixelSize: Int) -> CGImage? {
        let n = max(32, min(pixelSize, 192))
        let count = n * n
        let invHalf: Float = 2.0 / Float(n)
        let contourScale = Float(n) / 288.0

        var pixels = [UInt8](repeating: 255, count: count * 4)

        if kind == .buddy {
            // Desktop swapped styles on 2026-09-30: Buddies use the glowing superformula kernel (emblem.ts).
            let z = latent(prefix: "workspace-latent:", name: name)
            let emblem = decodeEmblem(z: z, seed: hash32("workspace:\(name)"))
            let u = emblem.field.uniforms
            let lut = buildPaletteLUT(emblem.field.palette)
            let ink = paletteRgb(emblem.field.palette, t: 1.0)
            let gRGB = OKLCHColor.fromOKLCH(l: emblem.groundL, c: emblem.groundC, h: emblem.groundH)
            let ground = (Float(gRGB.r), Float(gRGB.g), Float(gRGB.b))
            let kernelLUT = buildKernelRadiusLUT(emblem.kernel)
            let k = emblem.kernel

            var fieldBuf = [Float](repeating: 0, count: count)
            for y in 0..<n {
                let qy = 1.0 - (Float(y) + 0.5) * invHalf
                let rowOff = y * n
                for x in 0..<n {
                    let qx = (Float(x) + 0.5) * invHalf - 1.0
                    let dx = (qx - u.frameCenterX) * u.frameZoom
                    let dy = (qy - u.frameCenterY) * u.frameZoom
                    let px = u.frameCos * dx - u.frameSin * dy
                    let py = u.frameSin * dx + u.frameCos * dy
                    fieldBuf[rowOff + x] = evalFieldAt(u, px, py, mix: u.outerMix)
                }
            }

            let grainScale = u.grain
            let grainSeed = u.grainSeed
            for y in 0..<n {
                let qy = 1.0 - (Float(y) + 0.5) * invHalf
                let rowOff = y * n
                let yNext = min(n - 1, y + 1) * n
                let yPrev = max(0, y - 1) * n
                for x in 0..<n {
                    let qx = (Float(x) + 0.5) * invHalf - 1.0
                    let idx = rowOff + x
                    let t = fieldBuf[idx]

                    // Finite-difference fwidth(t) matching WebGL derivative AA.
                    let xNext = min(n - 1, x + 1)
                    let xPrev = max(0, x - 1)
                    let dtDx = abs(fieldBuf[rowOff + xNext] - fieldBuf[rowOff + xPrev]) * (xNext > xPrev ? 0.5 : 1.0)
                    let dtDy = abs(fieldBuf[yNext + x] - fieldBuf[yPrev + x]) * (yNext > yPrev ? 0.5 : 1.0)
                    let fw = dtDx + dtDy

                    let pat = patternColor(t: t, fw: fw, u: u, lut: lut, ink: ink, contourScale: contourScale)

                    let kx = k.cosRot * qx - k.sinRot * qy
                    let ky = k.sinRot * qx + k.cosRot * qy
                    let lenQ = (qx * qx + qy * qy).squareRoot()
                    let kRad = sampleRadialLUT(kernelLUT, theta: atan2f(ky, kx))
                    let d = lenQ / kRad

                    let core = 1.0 - smoothstepF(1.0 - k.softness, 1.0 + k.softness, d)
                    let heart = 1.0 - 0.3 * smoothstepF(0.0, 1.0, d)
                    let glow = 0.4 * expf(-4.0 * max(d - 1.0, 0.0))
                    let halo = emblemEdgeOpacity * (1.0 - smoothstepF(0.35, 1.4, lenQ))
                    let mixF = max(core * heart, max(glow, halo))

                    let grain = grainScale > 0.0005 ? (shaderHash(Float(x) + grainSeed, Float(y) + grainSeed) - 0.5) * grainScale : 0.0
                    let rr = ground.0 + (pat.0 - ground.0) * mixF + grain
                    let rg = ground.1 + (pat.1 - ground.1) * mixF + grain
                    let rb = ground.2 + (pat.2 - ground.2) * mixF + grain

                    let pIdx = idx * 4
                    pixels[pIdx] = toByte(rr)
                    pixels[pIdx + 1] = toByte(rg)
                    pixels[pIdx + 2] = toByte(rb)
                    pixels[pIdx + 3] = 255
                }
            }
        } else {
            // Workspaces use desktop's patterned surround around a crisp dark organic silhouette (genome.ts).
            let z = latent(prefix: "sigil-latent:", name: name)
            let seed = hash32("sigil:\(name)")
            let sigil = decodeGenome(z: z, seed: seed)
            let u = sigil.uniforms
            let lut = buildPaletteLUT(sigil.palette)
            let bgOK = OKLCHColor.fromOKLCH(l: sigil.bgL, c: sigil.bgC, h: sigil.bgH)
            let bg = (Float(bgOK.r), Float(bgOK.g), Float(bgOK.b))
            let ink = u.contourInk > 0.5 ? paletteRgb(sigil.palette, t: 1.0) : bg
            let tone = paletteRgb(sigil.palette, t: u.innerFillTone)
            let fillMix = Float(u.innerFill)
            let fill = (
                bg.0 + (tone.0 - bg.0) * fillMix,
                bg.1 + (tone.1 - bg.1) * fillMix,
                bg.2 + (tone.2 - bg.2) * fillMix
            )
            let maskLUT = buildMaskRadiusLUT(u)

            var fieldBuf = [Float](repeating: 0, count: count)
            var distBuf = [Float](repeating: 0, count: count)
            for y in 0..<n {
                let qy = 1.0 - (Float(y) + 0.5) * invHalf
                let rowOff = y * n
                for x in 0..<n {
                    let qx = (Float(x) + 0.5) * invHalf - 1.0
                    let dx = (qx - u.frameCenterX) * u.frameZoom
                    let dy = (qy - u.frameCenterY) * u.frameZoom
                    let px = u.frameCos * dx - u.frameSin * dy
                    let py = u.frameSin * dx + u.frameCos * dy
                    fieldBuf[rowOff + x] = evalFieldAt(u, px, py, mix: u.outerMix)
                    distBuf[rowOff + x] = superellipse(qx, qy, u.maskInvAspect, u.maskAspect, u.maskExponent)
                }
            }

            let grainScale = u.grain
            let grainSeed = u.grainSeed
            let vignetteScale = u.vignette * 0.35
            for y in 0..<n {
                let qy = 1.0 - (Float(y) + 0.5) * invHalf
                let rowOff = y * n
                let yNext = min(n - 1, y + 1) * n
                let yPrev = max(0, y - 1) * n
                for x in 0..<n {
                    let qx = (Float(x) + 0.5) * invHalf - 1.0
                    let idx = rowOff + x
                    let t = fieldBuf[idx]

                    let xNext = min(n - 1, x + 1)
                    let xPrev = max(0, x - 1)
                    let dtDx = abs(fieldBuf[rowOff + xNext] - fieldBuf[rowOff + xPrev]) * (xNext > xPrev ? 0.5 : 1.0)
                    let dtDy = abs(fieldBuf[yNext + x] - fieldBuf[yPrev + x]) * (yNext > yPrev ? 0.5 : 1.0)
                    let fw = dtDx + dtDy

                    var col = patternColor(t: t, fw: fw, u: u, lut: lut, ink: ink, contourScale: contourScale)

                    // Profile-biased organic superellipse silhouette with exact AA.
                    let d = distBuf[idx]
                    let ddDx = abs(distBuf[rowOff + xNext] - distBuf[rowOff + xPrev]) * (xNext > xPrev ? 0.5 : 1.0)
                    let ddDy = abs(distBuf[yNext + x] - distBuf[yPrev + x]) * (yNext > yPrev ? 0.5 : 1.0)
                    let aa = ddDx + ddDy
                    let rad = sampleRadialLUT(maskLUT, theta: atan2f(qy, qx))
                    let figure = 1.0 - smoothstepF(rad - u.maskSoftness - aa, rad + u.maskSoftness + aa, d)

                    if figure > 0.002 {
                        var sil = fill
                        if u.innerStrength > 0.005 {
                            let idx_ = (qx - u.innerOffsetX) * u.innerZoom
                            let idy_ = (qy - u.innerOffsetY) * u.innerZoom
                            let ipx = u.innerCos * idx_ - u.innerSin * idy_
                            let ipy = u.innerSin * idx_ + u.innerCos * idy_
                            let it = evalFieldAt(u, ipx, ipy, mix: u.innerMix)
                            let innerPat = sampleLUT(lut, it)
                            sil = (
                                fill.0 + (innerPat.0 - fill.0) * u.innerStrength,
                                fill.1 + (innerPat.1 - fill.1) * u.innerStrength,
                                fill.2 + (innerPat.2 - fill.2) * u.innerStrength
                            )
                        }
                        col = (
                            col.0 + (sil.0 - col.0) * figure,
                            col.1 + (sil.1 - col.1) * figure,
                            col.2 + (sil.2 - col.2) * figure
                        )
                    }

                    let vig = 1.0 - vignetteScale * (qx * qx + qy * qy)
                    let grain = grainScale > 0.0005 ? (shaderHash(Float(x) + grainSeed, Float(y) + grainSeed) - 0.5) * grainScale : 0.0
                    let pIdx = idx * 4
                    pixels[pIdx] = toByte(col.0 * vig + grain)
                    pixels[pIdx + 1] = toByte(col.1 * vig + grain)
                    pixels[pIdx + 2] = toByte(col.2 * vig + grain)
                    pixels[pIdx + 3] = 255
                }
            }
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(
            width: n,
            height: n,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: n * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    @inline(__always)
    private nonisolated static func toByte(_ v: Float) -> UInt8 {
        UInt8(min(255, max(0, Int((v * 255.0).rounded()))))
    }

    @inline(__always)
    private nonisolated static func sig(_ x: Double) -> Double {
        1.0 / (1.0 + exp(-x))
    }

    @inline(__always)
    private nonisolated static func lerp(_ lo: Double, _ hi: Double, _ t: Double) -> Double {
        lo + (hi - lo) * t
    }

    private nonisolated static func superformula(theta: Double, m: Double, n1: Double, n2: Double, n3: Double) -> Double {
        let a = pow(abs(cos(m * theta / 4.0)), n2)
        let b = pow(abs(sin(m * theta / 4.0)), n3)
        return pow(a + b + 1e-6, -1.0 / n1)
    }

    private nonisolated static func maxSuperformulaRadius(m: Double, n1: Double, n2: Double, n3: Double) -> Double {
        var maxR = 0.0
        let steps = 720
        let twoPi = 2.0 * Double.pi
        for i in 0..<steps {
            let theta = (Double(i) / Double(steps)) * twoPi
            maxR = max(maxR, superformula(theta: theta, m: m, n1: n1, n2: n2, n3: n3))
        }
        return maxR
    }

    @inline(__always)
    private nonisolated static func smoothstep(_ edge0: Double, _ edge1: Double, _ x: Double) -> Double {
        let t = min(1.0, max(0.0, (x - edge0) / max(edge1 - edge0, 1e-6)))
        return t * t * (3.0 - 2.0 * t)
    }

    @inline(__always)
    private nonisolated static func smoothstepF(_ edge0: Float, _ edge1: Float, _ x: Float) -> Float {
        let t = min(1.0, max(0.0, (x - edge0) / max(edge1 - edge0, 1e-6)))
        return t * t * (3.0 - 2.0 * t)
    }

    private struct Mulberry32 {
        var state: UInt32
        init(seed: UInt32) { self.state = seed }
        mutating func nextUnit() -> Double {
            state = state &+ 0x6D2B79F5
            var t = (state ^ (state >> 15)) &* (1 | state)
            t = (t &+ ((t ^ (t >> 7)) &* (61 | t))) ^ t
            return Double(t ^ (t >> 14)) / 4_294_967_296.0
        }
    }

    private struct GaussianStream {
        var uniform: Mulberry32
        init(seed: UInt32) { self.uniform = Mulberry32(seed: seed) }
        mutating func next() -> Double {
            let u1 = uniform.nextUnit()
            let u2 = uniform.nextUnit()
            return sqrt(-2.0 * log(1.0 - u1)) * cos(2.0 * .pi * u2)
        }
    }
}

// MARK: - Workspace Emblem View

/// Rounded-square glowing workspace emblem matching desktop's `WorkspaceEmblem`.
public struct WorkspaceEmblemView: View {
    public let name: String
    public let size: CGFloat

    public init(name: String, size: CGFloat = 28) {
        self.name = name
        self.size = size
    }

    public var body: some View {
        let cornerRadius = max(6, size * 0.26)
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let px = Int(max(56, min(144, (size * 2.5).rounded())))

        Group {
            if let cg = SigilRenderer.render(name: name, kind: .workspace, pixelSize: px) {
                Image(decorative: cg, scale: 2.0)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFill()
            } else {
                shape.fill(BuddiesTheme.elevated)
            }
        }
        .frame(width: size, height: size)
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(
                LinearGradient(
                    colors: [Color.white.opacity(0.22), Color.white.opacity(0.08)],
                    startPoint: .top,
                    endPoint: .bottom
                ),
                lineWidth: 0.75
            )
        }
        .shadow(color: Color.black.opacity(0.32), radius: 4, x: 0, y: 2)
        .accessibilityHidden(true)
    }
}

// MARK: - Buddy & Owner Avatar View

/// Desktop-unified avatar:
/// - **Buddies** render as glowing bioluminescent superformula sigils in rounded dark squares (`BuddySigil.tsx`).
/// - **Owner** renders as a crisp palette-tinted rounded-square initial (`.avatar-initial`).
/// - Supports optional live status dot and pulse ring.
public struct AvatarView: View {
    public let id: String
    public let name: String
    public let size: CGFloat
    public let shape: AvatarShape
    public let status: AvatarStatus?
    public let isActive: Bool
    public let isOwner: Bool
    public let useSigil: Bool

    @Environment(\.buddiesTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isPulsing = false

    public init(
        id: String,
        name: String,
        size: CGFloat = 36,
        shape: AvatarShape = .squircle,
        status: AvatarStatus? = nil,
        isActive: Bool = false,
        useSigil: Bool = true
    ) {
        self.id = id
        self.name = name
        self.size = size
        self.shape = shape
        self.status = status
        self.isActive = isActive
        self.isOwner = false
        self.useSigil = useSigil
    }

    /// Convenience initializer for a workspace `Buddy`.
    public init(
        buddy: Buddy,
        size: CGFloat = 36,
        shape: AvatarShape = .squircle,
        status: AvatarStatus? = nil,
        isActive: Bool = false
    ) {
        self.init(
            id: buddy.id,
            name: buddy.name,
            size: size,
            shape: shape,
            status: status,
            isActive: isActive,
            useSigil: true
        )
    }

    private init(ownerSize: CGFloat, shape: AvatarShape) {
        self.id = "owner"
        self.name = "You"
        self.size = ownerSize
        self.shape = shape
        self.status = nil
        self.isActive = false
        self.isOwner = true
        self.useSigil = false
    }

    /// Standard avatar representing the signed-in owner (desktop `.avatar-initial`).
    public static func owner(size: CGFloat = 32, shape: AvatarShape = .squircle) -> AvatarView {
        AvatarView(ownerSize: size, shape: shape)
    }

    private var cornerRadius: CGFloat {
        max(5, size * 0.23)
    }

    public var body: some View {
        let seedName = name.isEmpty ? id : name
        let badgeSize = max(8, round(size * 0.28))

        ZStack {
            if isActive {
                pulseRing(color: status?.color ?? theme.primary)
            }

            avatarGraphic(seedName: seedName)
                .frame(width: size, height: size)
        }
        .overlay(alignment: .bottomTrailing) {
            if let status {
                Circle()
                    .fill(status.color)
                    .frame(width: badgeSize, height: badgeSize)
                    .overlay {
                        Circle()
                            .strokeBorder(theme.paneCenter, lineWidth: max(1.5, size * 0.055))
                    }
                    .offset(x: badgeSize * 0.16, y: badgeSize * 0.16)
                    .accessibilityLabel(status.accessibilityLabel)
            }
        }
        .onAppear {
            updatePulseState()
        }
        .onChange(of: isActive) { _, _ in
            updatePulseState()
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityTitle)
    }

    @ViewBuilder
    private func avatarGraphic(seedName: String) -> some View {
        if useSigil && !isOwner {
            let px = Int(max(48, min(144, (size * 2.5).rounded())))
            if let cg = SigilRenderer.render(name: seedName, kind: .buddy, pixelSize: px) {
                sigilClipped(Image(decorative: cg, scale: 2.0).resizable().interpolation(.high).scaledToFill())
            } else {
                initialAvatarFill(seedName: seedName)
            }
        } else {
            initialAvatarFill(seedName: seedName)
        }
    }

    @ViewBuilder
    private func sigilClipped<Content: View>(_ content: Content) -> some View {
        let shadowRadius = max(2, size * 0.08)
        let shadowY = max(1, size * 0.04)
        switch shape {
        case .circle:
            content
                .clipShape(Circle())
                .overlay {
                    Circle().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75)
                }
                .shadow(color: Color.black.opacity(0.28), radius: shadowRadius, x: 0, y: shadowY)
        case .squircle:
            let rect = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            content
                .clipShape(rect)
                .overlay {
                    rect.strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75)
                }
                .shadow(color: Color.black.opacity(0.28), radius: shadowRadius, x: 0, y: shadowY)
        }
    }

    @ViewBuilder
    private func initialAvatarFill(seedName: String) -> some View {
        // Matches desktop `.avatar-initial`: letter tinted from one palette accent over canvas.
        let tones = theme.initialAvatarTones
        let toneIndex = Int(SigilRenderer.hash32(seedName) % UInt32(max(1, tones.count)))
        let tone = isOwner
            ? (OKLCHColor(hexString: theme.palette.primary) ?? tones[0])
            : tones[toneIndex]

        let bg = tone.mixedOKLCH(with: theme.rawCanvas, selfWeight: theme.isLight ? 0.22 : 0.28).color
        let fg = tone.mixedOKLCH(with: theme.isLight ? .black : .white, selfWeight: 0.68).color

        let displayInitials = isOwner ? "Y" : Self.initials(for: seedName)
        let fontSize = size * (displayInitials.count > 1 ? 0.36 : 0.44)
        let label = Text(displayInitials)
            .font(.system(size: fontSize, weight: .bold, design: .default))
            .foregroundStyle(fg)
            .minimumScaleFactor(0.6)
            .lineLimit(1)

        switch shape {
        case .circle:
            Circle()
                .fill(bg)
                .overlay(label)
                .overlay {
                    Circle().strokeBorder(tone.withAlpha(0.28).color, lineWidth: 0.75)
                }
        case .squircle:
            let rect = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            rect
                .fill(bg)
                .overlay(label)
                .overlay {
                    rect.strokeBorder(tone.withAlpha(0.28).color, lineWidth: 0.75)
                }
        }
    }

    @ViewBuilder
    private func pulseRing(color: Color) -> some View {
        let strokeWidth = max(1.5, size * 0.055)
        let padding = size * 0.14

        Group {
            switch shape {
            case .circle:
                Circle()
                    .strokeBorder(color, lineWidth: strokeWidth)
            case .squircle:
                RoundedRectangle(cornerRadius: cornerRadius + 2, style: .continuous)
                    .strokeBorder(color, lineWidth: strokeWidth)
            }
        }
        .frame(width: size + padding, height: size + padding)
        .scaleEffect(reduceMotion ? 1.0 : (isPulsing ? 1.24 : 0.96))
        .opacity(reduceMotion ? 0.65 : (isPulsing ? 0.0 : 0.62))
        .allowsHitTesting(false)
    }

    private func updatePulseState() {
        guard isActive, !reduceMotion else {
            isPulsing = false
            return
        }
        isPulsing = false
        withAnimation(.easeOut(duration: 1.45).repeatForever(autoreverses: false)) {
            isPulsing = true
        }
    }

    private var accessibilityTitle: String {
        if let status {
            return "\(name), \(status.accessibilityLabel)"
        }
        return name
    }

    // MARK: - Deterministic Hashing & Palette (preserved public API)

    /// Returns a stable, pleasing OKLCH-derived color from `key`.
    public nonisolated static func color(for key: String) -> Color {
        let hash = fnv1a64(key.lowercased())
        let hue = Double(hash % 3600) / 10.0
        let chroma = 0.13 + (Double((hash >> 16) % 100) / 100.0) * 0.06
        return OKLCHColor.fromOKLCH(l: 0.64, c: chroma, h: hue).color
    }

    /// Computes crisp 1–2 letter uppercase initials from a display name.
    public nonisolated static func initials(for name: String) -> String {
        let tokens = name
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split { $0.isWhitespace || $0 == "-" || $0 == "_" }
            .filter { !$0.isEmpty }

        guard let first = tokens.first else {
            return "?"
        }

        if tokens.count >= 2, let last = tokens.last,
           let c1 = first.first, let c2 = last.first {
            return String([c1, c2]).uppercased()
        }

        return String(first.prefix(1)).uppercased()
    }

    /// Stable process-independent FNV-1a 64-bit hash (unlike Swift's randomized `Hasher`).
    private nonisolated static func fnv1a64(_ string: String) -> UInt64 {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in string.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x0000_0100_0000_01B3
        }
        return hash
    }
}
