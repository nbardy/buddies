import BuddiesVoice
import SwiftUI

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Live on-device CoreML dictation strip displayed above the composer while
/// `voice.dictationState != .idle`.
public struct VoiceInputBar: View {
    @Environment(\.buddiesTheme) private var theme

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
                    .buddiesElevation(
                        .level3,
                        cornerRadius: 12,
                        showBorder: true,
                        borderColor: borderColor,
                        specularTop: true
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
                .tint(theme.primary)
                .accessibilityLabel("Preparing dictation")
        case .listening:
            ZStack {
                Circle()
                    .fill(theme.danger.opacity(0.24))
                    .frame(width: 15, height: 15)
                Circle()
                    .fill(theme.danger)
                    .frame(width: 8.5, height: 8.5)
                    .shadow(color: theme.danger.opacity(0.55), radius: 4)
            }
            .accessibilityLabel("Listening")
        case .finalizing:
            ProgressView()
                .controlSize(.small)
                .tint(theme.primary)
                .accessibilityLabel("Finalizing transcript")
        case .error:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(theme.warning)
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
                    .foregroundStyle(theme.textSecondary)
                    .accessibilityLabel("Elapsed time \(elapsed) seconds")
            }
        }
    }

    @ViewBuilder
    private var actionButtons: some View {
        HStack(spacing: 6) {
            Button {
                Haptics.impact(.light)
                Task { await voice.cancelDictation() }
            } label: {
                Text("Cancel")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(theme.textSecondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(theme.rawTextBright.withAlpha(0.08).color, in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Cancel dictation")

            if case .error = voice.dictationState {
                Button {
                    Task { await voice.startDictation() }
                } label: {
                    Text("Retry")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(theme.textOnAccent)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(theme.primary, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Retry dictation")
            } else {
                Button {
                    Haptics.impact(.medium)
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
                                .tint(theme.textOnAccent)
                        } else {
                            Image(systemName: "arrow.down.doc")
                                .font(.caption2.weight(.semibold))
                        }
                        Text("Insert")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(theme.textOnAccent)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(theme.primary, in: Capsule())
                    .contentShape(Capsule())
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
                .foregroundStyle(theme.warning)
                .lineLimit(3)
        default:
            let confirmed = voice.confirmedTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
            let volatile = voice.volatileTranscript.trimmingCharacters(in: .whitespacesAndNewlines)

            if confirmed.isEmpty && volatile.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(placeholderText)
                        .font(.subheadline)
                        .foregroundStyle(theme.textSecondary)
                        .italic()
                        .lineLimit(2)

                    if voice.dictationState == .preparing,
                       case .downloading(let progress) = voice.sttStatus
                    {
                        ProgressView(value: min(max(progress, 0), 1))
                            .tint(theme.primary)
                            .accessibilityLabel("Model download progress")
                    }
                }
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
            confirmedAttr.foregroundColor = theme.textPrimary
            result.append(confirmedAttr)
        }
        if !volatile.isEmpty {
            if !confirmed.isEmpty {
                result.append(AttributedString(" "))
            }
            var volatileAttr = AttributedString(volatile)
            volatileAttr.foregroundColor = theme.textSecondary
            volatileAttr.font = .subheadline.italic()
            result.append(volatileAttr)
        }
        return Text(result)
    }

    private var placeholderText: String {
        switch voice.dictationState {
        case .preparing:
            return voice.sttStatus.preparingLabel(
                modelName: voice.parakeetVersion.shortDisplayName,
                downloadProgress: voice.sttDownloadProgress
            )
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
            theme.danger.opacity(0.55)
        case .error:
            theme.warning.opacity(0.55)
        default:
            theme.borderDefault
        }
    }

    private static func formatDuration(_ totalSeconds: Int) -> String {
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        return String(format: "%d:%02d", minutes, seconds)
    }
}

/// Smooth, low-overhead animated waveform driven by normalized RMS audio level (`0...1`).
private struct LiveWaveformView: View {
    @Environment(\.buddiesTheme) private var theme

    let level: Float
    let isActive: Bool

    private let barCount = 18

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24.0, paused: !isActive)) { context in
            let phase = context.date.timeIntervalSinceReferenceDate * 7.5
            let clamped = min(max(Double(level), 0), 1)
            // Boost quiet speech slightly so natural voice levels read clearly on screen.
            let boosted = pow(clamped, 0.65)

            let bars = HStack(spacing: 3) {
                ForEach(0..<barCount, id: \.self) { index in
                    let heightFraction = Self.barHeight(
                        index: index,
                        count: barCount,
                        level: boosted,
                        phase: phase,
                        isActive: isActive
                    )
                    Capsule()
                        .frame(width: 2.5, height: max(3, 20 * heightFraction))
                }
            }
            .animation(.easeOut(duration: 0.08), value: level)

            Group {
                if isActive {
                    LinearGradient(
                        colors: [theme.danger, theme.primary],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .mask(bars)
                    .shadow(color: theme.danger.opacity(0.32), radius: 3, x: 0, y: 0)
                    .shadow(color: theme.primary.opacity(0.24), radius: 4, x: 0, y: 0)
                } else {
                    bars
                        .foregroundStyle(theme.textSecondary.opacity(0.35))
                }
            }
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
