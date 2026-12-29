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

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var sessionStartDate: Date?

    /// Icon-only action buttons at accessibility sizes: a text capsule there is wider than the card.
    private var compactActions: Bool { dynamicTypeSize.isAccessibilitySize }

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
                    .frame(maxWidth: .infinity)
                    .layoutPriority(-1)
                } else {
                    Spacer(minLength: 0)
                }

                elapsedTimer

                actionButtons
                    .fixedSize()
            }
            // The row is chrome, so it is capped like a toolbar; uncapped at AX3 the timer crowded out the waveform.
            // `compactActions` reads the environment outside this cap, so icon-only buttons still switch at AX sizes.
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)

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
                    .lineLimit(1)
                    .fixedSize()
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
                Group {
                    if compactActions {
                        Image(systemName: "xmark")
                            .font(.footnote.weight(.semibold))
                            .frame(width: 40, height: 40)
                    } else {
                        Text("Cancel")
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                    }
                }
                .foregroundStyle(theme.textSecondary)
                .background(theme.rawTextBright.withAlpha(0.08).color, in: Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Cancel dictation")

            if case .error = voice.dictationState {
                Button {
                    Task { await voice.startDictation() }
                } label: {
                    Group {
                        if compactActions {
                            Image(systemName: "arrow.clockwise")
                                .font(.footnote.weight(.semibold))
                                .frame(width: 40, height: 40)
                        } else {
                            Text("Retry")
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                                .fixedSize()
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                        }
                    }
                    .foregroundStyle(theme.textOnAccent)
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
                            Image(systemName: compactActions ? "checkmark" : "arrow.down.doc")
                                .font((compactActions ? Font.footnote : .caption2).weight(.semibold))
                        }
                        if !compactActions {
                            Text("Insert")
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                                .fixedSize()
                        }
                    }
                    .foregroundStyle(theme.textOnAccent)
                    .padding(.horizontal, compactActions ? 0 : 12)
                    .padding(.vertical, compactActions ? 0 : 6)
                    .frame(
                        minWidth: compactActions ? 40 : nil,
                        minHeight: compactActions ? 40 : nil
                    )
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
                        .font(.footnote)
                        .foregroundStyle(theme.textSecondary)
                        // At accessibility sizes one line cut "Downloading Flui…" before the percent.
                        .lineLimit(compactActions ? 3 : 1)
                        .truncationMode(.tail)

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
            if case .downloading(let progress) = voice.sttStatus,
               voice.sttDownloadProgress?.isCompiling != true
            {
                let percent = Int((min(max(progress, 0), 1) * 100).rounded())
                return "Downloading \(voice.parakeetVersion.shortDisplayName) · \(percent)%"
            }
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

    @ScaledMetric(relativeTo: .footnote) private var barWidth: CGFloat = 2.5
    @ScaledMetric(relativeTo: .footnote) private var barSpacing: CGFloat = 3
    @ScaledMetric(relativeTo: .footnote) private var maxBarHeight: CGFloat = 20

    var body: some View {
        // Bar count follows the width the strip leaves us, so it reads as a waveform at every size.
        GeometryReader { proxy in
            let count = max(6, Int((proxy.size.width + barSpacing) / (barWidth + barSpacing)))
            bars(count: count)
                .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .frame(height: maxBarHeight + 2)
        .accessibilityHidden(true)
    }

    private func bars(count barCount: Int) -> some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24.0, paused: !isActive)) { context in
            let phase = context.date.timeIntervalSinceReferenceDate * 7.5
            let clamped = min(max(Double(level), 0), 1)
            // Boost quiet speech slightly so natural voice levels read clearly on screen.
            let boosted = pow(clamped, 0.65)

            let bars = HStack(spacing: barSpacing) {
                ForEach(0..<barCount, id: \.self) { index in
                    let heightFraction = Self.barHeight(
                        index: index,
                        count: barCount,
                        level: boosted,
                        phase: phase,
                        isActive: isActive
                    )
                    Capsule()
                        .frame(width: barWidth, height: max(3, maxBarHeight * heightFraction))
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
