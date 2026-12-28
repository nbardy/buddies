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

// MARK: - Deterministic Bioluminescent Sigil Renderer (Port of desktop sigil/emblem.ts)

/// Generates cached bioluminescent superformula kernel sigils matching desktop's
/// `BuddySigil` and `WorkspaceEmblem` (`client/src/components/buddies/sigil/emblem.ts`).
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

    private nonisolated static func renderFresh(name: String, kind: Kind, pixelSize: Int) -> CGImage? {
        let n = max(32, min(pixelSize, 192))
        let prefix = kind == .buddy ? "workspace-latent:" : "sigil-latent:"
        let seed = hash32(prefix + name)
        var rng = Mulberry32(seed: seed)

        // Derive coherent genome parameters in OKLCH (matching emblem.ts & genome.ts).
        let baseHue = rng.nextUnit() * 360.0
        let spread = (rng.nextUnit() * 2.0 - 1.0) * 140.0
        let chroma = 0.13 + rng.nextUnit() * 0.09
        let lightLow = 0.52 + rng.nextUnit() * 0.12
        let lightHigh = min(0.96, lightLow + 0.28 + rng.nextUnit() * 0.14)

        let groundL = 0.14 + rng.nextUnit() * 0.05
        let groundC = chroma * (0.24 + rng.nextUnit() * 0.24)
        let groundH = baseHue + (rng.nextUnit() * 2.0 - 1.0) * 28.0
        let groundRGB = OKLCHColor.fromOKLCH(l: groundL, c: groundC, h: groundH)

        // Superformula kernel shape (lobes, pinch/round exponents, rotation, wobble).
        let lobes = 3.0 + rng.nextUnit() * 5.0
        let m0 = floor(lobes)
        let mBlend = smoothstep(0.35, 0.65, lobes - m0)
        let n1 = 0.65 + rng.nextUnit() * 3.0
        let n2 = 0.9 + rng.nextUnit() * 3.2
        let n3 = 0.9 + rng.nextUnit() * 3.2
        let maxR0 = maxSuperformulaRadius(m: m0, n1: n1, n2: n2, n3: n3)
        let maxR1 = maxSuperformulaRadius(m: m0 + 1.0, n1: n1, n2: n2, n3: n3)
        let scale0 = 1.0 / max(maxR0, 1e-4)
        let scale1 = 1.0 / max(maxR1, 1e-4)

        let kernelRadiusBase = 0.56 + rng.nextUnit() * 0.16
        let softness = 0.08 + rng.nextUnit() * 0.10
        let rotation = rng.nextUnit() * .pi * 2.0
        let cosRot = cos(rotation)
        let sinRot = sin(rotation)

        // Internal organic wave/ring field inside the kernel.
        let freq1 = 2.6 + rng.nextUnit() * 3.8
        let freq2 = 2.0 + rng.nextUnit() * 3.4
        let phase1 = rng.nextUnit() * .pi * 2.0
        let phase2 = rng.nextUnit() * .pi * 2.0
        let ringFreq = 4.2 + rng.nextUnit() * 4.5
        let warpAmp = 0.14 + rng.nextUnit() * 0.22
        let warpFreq = 1.8 + rng.nextUnit() * 1.6
        let wobbleAmp = 0.06 + rng.nextUnit() * 0.14
        let wobblePhase = rng.nextUnit() * .pi * 2.0

        // Precompute 128-entry OKLCH palette LUT for fast rendering.
        let lutCount = 128
        var lutR = [Double](repeating: 0, count: lutCount)
        var lutG = [Double](repeating: 0, count: lutCount)
        var lutB = [Double](repeating: 0, count: lutCount)
        for i in 0..<lutCount {
            let t = Double(i) / Double(lutCount - 1)
            let hue = baseHue + spread * (t - 0.5) + 28.0 * sin(.pi * t)
            let l = lightLow + (lightHigh - lightLow) * t
            let c = chroma * (0.85 + 0.35 * sin(.pi * t))
            let rgb = OKLCHColor.fromOKLCH(l: l, c: c, h: hue)
            lutR[i] = rgb.r
            lutG[i] = rgb.g
            lutB[i] = rgb.b
        }

        var pixels = [UInt8](repeating: 255, count: n * n * 4)
        let invHalf = 2.0 / Double(n)

        for y in 0..<n {
            let qy = (Double(y) + 0.5) * invHalf - 1.0
            for x in 0..<n {
                let qx = (Double(x) + 0.5) * invHalf - 1.0
                let lenQ = sqrt(qx * qx + qy * qy)

                // Rotate coordinate into kernel frame
                let kx = cosRot * qx - sinRot * qy
                let ky = sinRot * qx + cosRot * qy
                let theta = atan2(ky, kx)

                // Superformula kernel boundary
                let r0 = superformula(theta: theta, m: m0, n1: n1, n2: n2, n3: n3) * scale0
                let r1 = superformula(theta: theta, m: m0 + 1.0, n1: n1, n2: n2, n3: n3) * scale1
                let wobble = 1.0 + wobbleAmp * sin(theta * 3.0 + wobblePhase) * cos(theta * 2.0 - wobblePhase * 0.5)
                let kRadius = max(1e-3, kernelRadiusBase * (r0 + (r1 - r0) * mBlend) * wobble)
                let d = lenQ / kRadius

                // Organic warped internal pattern field t ∈ [0, 1]
                let wx = kx + warpAmp * sin(ky * warpFreq + phase1)
                let wy = ky + warpAmp * cos(kx * warpFreq + phase2)
                let rings = sin(sqrt(wx * wx + wy * wy) * ringFreq + phase1)
                let waves = sin(wx * freq1 + phase2) * cos(wy * freq2 - phase1)
                let field = 0.5 + 0.5 * tanh(1.65 * (0.55 * rings + 0.45 * waves))

                let lutIdx = min(lutCount - 1, max(0, Int(field * Double(lutCount - 1))))
                let pr = lutR[lutIdx]
                let pg = lutG[lutIdx]
                let pb = lutB[lutIdx]

                // Mix ground with glowing kernel, heart highlight, exponential rim glow, and soft edge halo.
                let mixFactor: Double
                if kind == .buddy {
                    let core = 1.0 - smoothstep(1.0 - softness, 1.0 + softness, d)
                    let heart = 1.0 - 0.25 * smoothstep(0.0, 1.0, d)
                    let glow = 0.44 * exp(-3.8 * max(d - 1.0, 0.0))
                    let halo = 0.14 * (1.0 - smoothstep(0.30, 1.38, lenQ))
                    mixFactor = min(1.0, max(core * heart, max(glow, halo)))
                } else {
                    // Workspace emblem: luminous patterned surround with crisp dark center silhouette
                    let silhouette = 1.0 - smoothstep(0.55 - softness * 0.6, 0.55 + softness * 0.6, d)
                    let vignette = 1.0 - 0.28 * min(1.0, lenQ * lenQ)
                    mixFactor = min(1.0, max(0.08, (1.0 - silhouette * 0.78) * vignette))
                }

                let rr = groundRGB.r + (pr - groundRGB.r) * mixFactor
                let rg = groundRGB.g + (pg - groundRGB.g) * mixFactor
                let rb = groundRGB.b + (pb - groundRGB.b) * mixFactor

                let idx = (y * n + x) * 4
                pixels[idx] = UInt8(min(255, max(0, Int((rr * 255.0).rounded()))))
                pixels[idx + 1] = UInt8(min(255, max(0, Int((rg * 255.0).rounded()))))
                pixels[idx + 2] = UInt8(min(255, max(0, Int((rb * 255.0).rounded()))))
                pixels[idx + 3] = 255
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

    private nonisolated static func superformula(theta: Double, m: Double, n1: Double, n2: Double, n3: Double) -> Double {
        let a = pow(abs(cos(m * theta / 4.0)), n2)
        let b = pow(abs(sin(m * theta / 4.0)), n3)
        return pow(a + b + 1e-6, -1.0 / n1)
    }

    private nonisolated static func maxSuperformulaRadius(m: Double, n1: Double, n2: Double, n3: Double) -> Double {
        var maxR = 0.0
        let steps = 180
        for i in 0..<steps {
            let theta = (Double(i) / Double(steps)) * 2.0 * .pi
            maxR = max(maxR, superformula(theta: theta, m: m, n1: n1, n2: n2, n3: n3))
        }
        return maxR
    }

    private nonisolated static func smoothstep(_ edge0: Double, _ edge1: Double, _ x: Double) -> Double {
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
            shape.strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75)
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
        switch shape {
        case .circle:
            content
                .clipShape(Circle())
                .overlay {
                    Circle().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75)
                }
        case .squircle:
            let rect = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            content
                .clipShape(rect)
                .overlay {
                    rect.strokeBorder(Color.white.opacity(0.12), lineWidth: 0.75)
                }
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
