import BuddiesVoice
import SwiftUI

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Live Parakeet CoreML dictation strip displayed above the composer while
/// `voice.dictationState != .idle`.
public struct VoiceInputBar: View {
    public let voice: VoiceCoordinator
    public let onInsert: (String) -> Void

    @State private var sessionStartDate: Date?

    public init(
        voice: VoiceCoordinator,
        onInsert: @escaping (String) -> Void
    ) {
        self.voice = voice
        self.onInsert = onInsert
    }

    public var body: some View {
        Group {
            if voice.dictationState != .idle {
                content
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(Self.cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(borderColor, lineWidth: 1)
                    )
                    .padding(.horizontal, 12)
                    .padding(.top, 6)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .onChange(of: voice.dictationState) { _, newState in
            switch newState {
            case .preparing, .listening:
                if sessionStartDate == nil {
                    sessionStartDate = Date()
                }
            case .idle, .error:
                sessionStartDate = nil
            case .finalizing:
                break
            }
        }
        .onAppear {
            if voice.dictationState == .preparing || voice.dictationState == .listening {
                sessionStartDate = Date()
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                statusBadge

                if voice.dictationState == .listening || voice.dictationState == .preparing {
                    LiveWaveformView(
                        level: voice.audioLevel,
                        isActive: voice.dictationState == .listening
                    )
                    .frame(height: 22)
                    .frame(maxWidth: .infinity)
                } else {
                    Spacer(minLength: 0)
                }

                elapsedTimer

                actionButtons
            }

            transcriptPreview
        }
    }

    @ViewBuilder
    private var statusBadge: some View {
        switch voice.dictationState {
        case .idle:
            EmptyView()
        case .preparing:
            ProgressView()
                .controlSize(.small)
                .accessibilityLabel("Preparing dictation")
        case .listening:
            Circle()
                .fill(Color.red)
                .frame(width: 9, height: 9)
                .shadow(color: .red.opacity(0.45), radius: 4)
                .accessibilityLabel("Listening")
        case .finalizing:
            ProgressView()
                .controlSize(.small)
                .accessibilityLabel("Finalizing transcript")
        case .error:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.orange)
                .accessibilityLabel("Dictation error")
        }
    }

    @ViewBuilder
    private var elapsedTimer: some View {
        if let start = sessionStartDate,
           voice.dictationState == .listening || voice.dictationState == .preparing
        {
            TimelineView(.periodic(from: start, by: 1.0)) { context in
                let elapsed = max(0, Int(context.date.timeIntervalSince(start)))
                Text(Self.formatDuration(elapsed))
                    .font(.caption.monospacedDigit().weight(.medium))
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Elapsed time \(elapsed) seconds")
            }
        }
    }

    @ViewBuilder
    private var actionButtons: some View {
        HStack(spacing: 6) {
            Button {
                #if os(iOS)
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                #endif
                Task { await voice.cancelDictation() }
            } label: {
                Text("Cancel")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Self.secondaryChipFill, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Cancel dictation")

            if case .error = voice.dictationState {
                Button {
                    Task { await voice.startDictation() }
                } label: {
                    Text("Retry")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color.accentColor, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Retry dictation")
            } else {
                Button {
                    #if os(iOS)
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    #endif
                    Task {
                        let result = await voice.stopDictation()
                        let trimmed = result.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty {
                            onInsert(trimmed)
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        if voice.dictationState == .finalizing {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(.white)
                        } else {
                            Image(systemName: "arrow.down.doc")
                                .font(.caption2.weight(.semibold))
                        }
                        Text("Insert")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color.accentColor, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(voice.dictationState == .preparing || voice.dictationState == .finalizing)
                .opacity((voice.dictationState == .preparing || voice.dictationState == .finalizing) ? 0.6 : 1)
                .accessibilityLabel("Stop dictation and insert text")
            }
        }
    }

    @ViewBuilder
    private var transcriptPreview: some View {
        switch voice.dictationState {
        case .error(let message):
            Text(message)
                .font(.caption)
                .foregroundStyle(.orange)
                .lineLimit(3)
        default:
            let confirmed = voice.confirmedTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
            let volatile = voice.volatileTranscript.trimmingCharacters(in: .whitespacesAndNewlines)

            if confirmed.isEmpty && volatile.isEmpty {
                Text(placeholderText)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .italic()
                    .lineLimit(2)
            } else {
                composedTranscript(confirmed: confirmed, volatile: volatile)
                    .font(.subheadline)
                    .lineLimit(4)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func composedTranscript(confirmed: String, volatile: String) -> Text {
        var result = AttributedString()
        if !confirmed.isEmpty {
            var confirmedAttr = AttributedString(confirmed)
            confirmedAttr.foregroundColor = .primary
            result.append(confirmedAttr)
        }
        if !volatile.isEmpty {
            if !confirmed.isEmpty {
                result.append(AttributedString(" "))
            }
            var volatileAttr = AttributedString(volatile)
            volatileAttr.foregroundColor = .secondary
            volatileAttr.font = .subheadline.italic()
            result.append(volatileAttr)
        }
        return Text(result)
    }

    private var placeholderText: String {
        switch voice.dictationState {
        case .preparing:
            if case .downloading(let progress) = voice.sttStatus {
                let pct = Int((min(max(progress, 0), 1) * 100).rounded())
                return "Downloading Parakeet model (\(pct)%)…"
            }
            return "Preparing Parakeet microphone…"
        case .listening:
            return "Listening… speak naturally"
        case .finalizing:
            return "Finalizing transcript…"
        case .idle, .error:
            return ""
        }
    }

    private var borderColor: Color {
        switch voice.dictationState {
        case .listening:
            Color.red.opacity(0.45)
        case .error:
            Color.orange.opacity(0.5)
        default:
            Self.defaultBorder
        }
    }

    private static var cardBackground: Color {
        #if os(iOS)
        Color(uiColor: .secondarySystemGroupedBackground)
        #elseif os(macOS)
        Color(nsColor: .controlBackgroundColor)
        #else
        Color.secondary.opacity(0.1)
        #endif
    }

    private static var secondaryChipFill: Color {
        #if os(iOS)
        Color(uiColor: .tertiarySystemFill)
        #elseif os(macOS)
        Color(nsColor: .controlColor)
        #else
        Color.secondary.opacity(0.18)
        #endif
    }

    private static var defaultBorder: Color {
        #if os(iOS)
        Color(uiColor: .separator).opacity(0.45)
        #elseif os(macOS)
        Color(nsColor: .separatorColor).opacity(0.55)
        #else
        Color.secondary.opacity(0.3)
        #endif
    }

    private static func formatDuration(_ totalSeconds: Int) -> String {
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        return String(format: "%d:%02d", minutes, seconds)
    }
}

/// Smooth, low-overhead animated waveform driven by normalized RMS audio level (`0...1`).
private struct LiveWaveformView: View {
    let level: Float
    let isActive: Bool

    private let barCount = 18

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24.0, paused: !isActive)) { context in
            let phase = context.date.timeIntervalSinceReferenceDate * 7.5
            let clamped = min(max(Double(level), 0), 1)
            // Boost quiet speech slightly so natural voice levels read clearly on screen.
            let boosted = pow(clamped, 0.65)

            HStack(spacing: 3) {
                ForEach(0..<barCount, id: \.self) { index in
                    let heightFraction = Self.barHeight(
                        index: index,
                        count: barCount,
                        level: boosted,
                        phase: phase,
                        isActive: isActive
                    )
                    Capsule()
                        .fill(isActive ? Color.red.opacity(0.85) : Color.secondary.opacity(0.35))
                        .frame(width: 2.5, height: max(3, 20 * heightFraction))
                }
            }
            .animation(.easeOut(duration: 0.08), value: level)
        }
        .accessibilityHidden(true)
    }

    private static func barHeight(
        index: Int,
        count: Int,
        level: Double,
        phase: Double,
        isActive: Bool
    ) -> Double {
        guard isActive else { return 0.18 }
        let midpoint = Double(count - 1) / 2.0
        let distance = abs(Double(index) - midpoint) / midpoint
        let envelope = 1.0 - (distance * distance * 0.55)
        let wave = 0.55 + 0.45 * sin(phase + Double(index) * 0.72)
        let idleFloor = 0.16 + 0.06 * sin(phase * 0.6 + Double(index) * 0.45)
        return min(1.0, max(idleFloor, (level * 0.92 + 0.08) * envelope * wave))
    }
}
