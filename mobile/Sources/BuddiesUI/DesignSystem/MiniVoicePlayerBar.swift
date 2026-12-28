import BuddiesVoice
import SwiftUI

/// Floating compact player bar shown whenever Kokoro TTS is speaking or has an active utterance.
public struct MiniVoicePlayerBar: View {
    @Environment(\.buddiesTheme) private var theme
    @Bindable public var voice: VoiceCoordinator

    private static let speedSteps: [Float] = [1.0, 1.25, 1.5, 0.85]

    public init(voice: VoiceCoordinator) {
        self.voice = voice
    }

    private var isVisible: Bool {
        voice.isSpeaking || voice.currentItem != nil
    }

    private var isLoadingModel: Bool {
        switch voice.ttsStatus {
        case .loading, .downloading:
            return true
        case .unloaded, .ready, .error:
            return false
        }
    }

    public var body: some View {
        ZStack {
            if isVisible {
                barContent
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.34, dampingFraction: 0.84), value: isVisible)
    }

    private var barContent: some View {
        HStack(spacing: BuddiesTheme.Spacing.sm) {
            waveformOrLoader
                .frame(width: 22, height: 20)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(authorLabel)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(BuddiesTheme.textPrimary)
                        .lineLimit(1)

                    if voice.queue.count > 0 {
                        Text("+\(voice.queue.count)")
                            .font(.system(size: 10, weight: .bold, design: .rounded))
                            .foregroundStyle(BuddiesTheme.accent)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(BuddiesTheme.accentSoft, in: Capsule())
                            .monospacedDigit()
                            .accessibilityLabel("\(voice.queue.count) more queued")
                    }
                }

                Text(snippetText)
                    .font(.caption)
                    .foregroundStyle(BuddiesTheme.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            speedCycleButton

            controlButton(
                systemImage: voice.isPaused ? "play.fill" : "pause.fill",
                accessibilityLabel: voice.isPaused ? "Resume playback" : "Pause playback",
                tint: BuddiesTheme.textPrimary
            ) {
                voice.togglePause()
            }

            controlButton(
                systemImage: "forward.end.fill",
                accessibilityLabel: "Skip utterance",
                tint: BuddiesTheme.textSecondary
            ) {
                voice.skipCurrent()
            }

            controlButton(
                systemImage: "xmark",
                accessibilityLabel: "Stop speaking",
                tint: BuddiesTheme.textTertiary
            ) {
                voice.stopSpeaking()
            }
        }
        .padding(.horizontal, BuddiesTheme.Spacing.md)
        .padding(.vertical, 10)
        .buddiesElevatedCard(cornerRadius: BuddiesTheme.Radius.lg)
        .padding(.horizontal, BuddiesTheme.Spacing.md)
        .padding(.bottom, BuddiesTheme.Spacing.sm)
    }

    @ViewBuilder
    private var waveformOrLoader: some View {
        if isLoadingModel {
            ProgressView()
                .controlSize(.small)
                .tint(BuddiesTheme.accent)
        } else {
            MiniWaveformIndicator(isAnimating: voice.isSpeaking && !voice.isPaused)
        }
    }

    private var speedCycleButton: some View {
        Button {
            Haptics.selection()
            voice.playbackSpeed = Self.nextSpeed(after: voice.playbackSpeed)
        } label: {
            Text(Self.formattedSpeed(voice.playbackSpeed))
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundStyle(BuddiesTheme.accent)
                .monospacedDigit()
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(BuddiesTheme.accentSoft, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Playback speed \(Self.formattedSpeed(voice.playbackSpeed))")
        .accessibilityHint("Cycles between 1.0, 1.25, 1.5, and 0.85 times speed")
    }

    private func controlButton(
        systemImage: String,
        accessibilityLabel: String,
        tint: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            Haptics.impact(.light)
            action()
        } label: {
            Image(systemName: systemImage)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 28, height: 28)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel)
    }

    private var authorLabel: String {
        if let author = voice.currentItem?.authorName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !author.isEmpty {
            return author
        }
        if isLoadingModel {
            return "Preparing voice…"
        }
        return "Reading aloud"
    }

    private var snippetText: String {
        if let item = voice.currentItem {
            let text = item.sanitizedText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { return text }
            return item.text
        }
        return isLoadingModel ? "Loading Kokoro voice model" : "Waiting to speak…"
    }

    // MARK: - Speed Cycling

    private static func nextSpeed(after current: Float) -> Float {
        if let index = speedSteps.firstIndex(where: { abs($0 - current) < 0.03 }) {
            return speedSteps[(index + 1) % speedSteps.count]
        }
        return 1.0
    }

    private static func formattedSpeed(_ speed: Float) -> String {
        if abs(speed - 1.0) < 0.02 { return "1.0×" }
        if abs(speed - 1.25) < 0.02 { return "1.25×" }
        if abs(speed - 1.5) < 0.02 { return "1.5×" }
        if abs(speed - 0.85) < 0.02 { return "0.85×" }
        return String(format: "%.2g×", speed)
    }
}

/// Compact 4-bar equalizer indicator for active voice playback.
private struct MiniWaveformIndicator: View {
    let isAnimating: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let phases: [Double] = [0.0, 1.3, 2.5, 0.7]

    var body: some View {
        if isAnimating && !reduceMotion {
            TimelineView(.animation(minimumInterval: 0.08)) { context in
                let t = context.date.timeIntervalSinceReferenceDate
                bars(heights: phases.map { phase in
                    let wave = (sin(t * 7.5 + phase) + 1.0) * 0.5
                    return CGFloat(5 + wave * 12)
                })
            }
        } else {
            bars(heights: isAnimating ? [8, 15, 11, 13] : [5, 5, 5, 5])
        }
    }

    private func bars(heights: [CGFloat]) -> some View {
        HStack(alignment: .center, spacing: 2.5) {
            ForEach(Array(heights.enumerated()), id: \.offset) { _, height in
                Capsule()
                    .fill(isAnimating ? BuddiesTheme.accent : BuddiesTheme.textTertiary)
                    .frame(width: 2.5, height: height)
            }
        }
        .accessibilityHidden(true)
    }
}
