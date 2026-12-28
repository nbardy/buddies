import BuddiesWire
import SwiftUI

/// Visual silhouette for ``AvatarView``.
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

/// Deterministic color-coded avatar with crisp initials, optional status dot, and pulse ring.
public struct AvatarView: View {
    public let id: String
    public let name: String
    public let size: CGFloat
    public let shape: AvatarShape
    public let status: AvatarStatus?
    public let isActive: Bool
    public let isOwner: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isPulsing = false

    public init(
        id: String,
        name: String,
        size: CGFloat = 36,
        shape: AvatarShape = .circle,
        status: AvatarStatus? = nil,
        isActive: Bool = false
    ) {
        self.id = id
        self.name = name
        self.size = size
        self.shape = shape
        self.status = status
        self.isActive = isActive
        self.isOwner = false
    }

    /// Convenience initializer for a workspace `Buddy`.
    public init(
        buddy: Buddy,
        size: CGFloat = 36,
        shape: AvatarShape = .circle,
        status: AvatarStatus? = nil,
        isActive: Bool = false
    ) {
        self.init(
            id: buddy.id,
            name: buddy.name,
            size: size,
            shape: shape,
            status: status,
            isActive: isActive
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
    }

    /// Standard avatar representing the signed-in owner.
    public static func owner(size: CGFloat = 32, shape: AvatarShape = .circle) -> AvatarView {
        AvatarView(ownerSize: size, shape: shape)
    }

    public var body: some View {
        let baseColor = isOwner ? BuddiesTheme.accent : Self.color(for: id.isEmpty ? name : id)
        let displayInitials = isOwner ? "Y" : Self.initials(for: name.isEmpty ? id : name)
        let badgeSize = max(8, round(size * 0.28))

        ZStack {
            if isActive {
                pulseRing(color: status?.color ?? baseColor)
            }

            avatarFill(color: baseColor, initials: displayInitials)
                .frame(width: size, height: size)
        }
        .overlay(alignment: .bottomTrailing) {
            if let status {
                Circle()
                    .fill(status.color)
                    .frame(width: badgeSize, height: badgeSize)
                    .overlay {
                        Circle()
                            .strokeBorder(BuddiesTheme.surface, lineWidth: max(1.5, size * 0.05))
                    }
                    .offset(x: badgeSize * 0.14, y: badgeSize * 0.14)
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
    private func avatarFill(color: Color, initials: String) -> some View {
        let gradient = LinearGradient(
            colors: [
                color.opacity(0.92),
                color,
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
        let fontSize = size * (initials.count > 1 ? 0.37 : 0.43)
        let label = Text(initials)
            .font(.system(size: fontSize, weight: .semibold, design: .rounded))
            .foregroundStyle(.white)
            .minimumScaleFactor(0.6)
            .lineLimit(1)

        switch shape {
        case .circle:
            Circle()
                .fill(gradient)
                .overlay(label)
                .overlay {
                    Circle()
                        .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.75)
                }
        case .squircle:
            let cornerRadius = size * 0.28
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(gradient)
                .overlay(label)
                .overlay {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.75)
                }
        }
    }

    @ViewBuilder
    private func pulseRing(color: Color) -> some View {
        let strokeWidth = max(1.5, size * 0.055)
        let padding = size * 0.12

        Group {
            switch shape {
            case .circle:
                Circle()
                    .strokeBorder(color, lineWidth: strokeWidth)
            case .squircle:
                RoundedRectangle(cornerRadius: (size + padding) * 0.30, style: .continuous)
                    .strokeBorder(color, lineWidth: strokeWidth)
            }
        }
        .frame(width: size + padding, height: size + padding)
        .scaleEffect(reduceMotion ? 1.0 : (isPulsing ? 1.26 : 0.96))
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

    // MARK: - Deterministic Hashing & Palette

    /// Returns a stable, pleasing OKLCH-inspired HSB color derived from `key`.
    public nonisolated static func color(for key: String) -> Color {
        let hash = fnv1a64(key.lowercased())
        let unit = Double(hash % 3600) / 3600.0
        let hue = unit

        // Gently vary saturation and brightness so hues feel perceptually balanced
        // while keeping crisp contrast under white initials (especially in yellow-green).
        let saturationVariant = Double((hash >> 16) % 100) / 100.0
        let saturation = 0.44 + (saturationVariant * 0.16)

        let yellowGreenPenalty: Double
        if hue >= 0.12 && hue <= 0.46 {
            let distanceFromPeak = abs(hue - 0.24) / 0.22
            yellowGreenPenalty = max(0, 1.0 - distanceFromPeak) * 0.14
        } else {
            yellowGreenPenalty = 0
        }

        let brightness = max(0.50, 0.70 - yellowGreenPenalty)
        return Color(hue: hue, saturation: saturation, brightness: brightness)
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
