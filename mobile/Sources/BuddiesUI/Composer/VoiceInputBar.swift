import BuddiesVoice
import Metal
import SwiftUI

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Merge and send rules shared by the dictation composers.
public enum DictationDraftComposer {
    /// Joins existing typed draft text with newly finalized dictated text without
    /// duplicating whitespace or mutating the draft when dictation is empty.
    public static func merge(existing: String, dictated: String) -> String {
        let trimmed = dictated.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return existing }
        if existing.isEmpty {
            return trimmed
        }
        if let last = existing.last, last.isWhitespace {
            return existing + trimmed
        }
        return "\(existing) \(trimmed)"
    }

    /// Whether a one-tap Send during dictation should immediately dispatch the message
    /// after merging the finalized transcript.
    public static func shouldAutoSend(
        mergedText: String,
        hasAttachments: Bool,
        hasForeignMentions: Bool,
        isSending: Bool,
        hasTarget: Bool = true
    ) -> Bool {
        let hasContent = !mergedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || hasAttachments
        return hasContent && !hasForeignMentions && !isSending && hasTarget
    }

    // A cancelled or silent recording must not dispatch an earlier draft or its attachments.
    // Guard: cancelledDictationDoesNotSend.
    @MainActor
    static func finish(_ voice: VoiceCoordinator, apply: (String) -> Void) async {
        guard voice.dictationState == .listening else { return }
        let transcript = await voice.stopDictation()
        guard !Task.isCancelled, !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        apply(transcript)
    }

    /// Formats elapsed dictation duration as `M:SS`.
    public static func formatDuration(_ totalSeconds: Int) -> String {
        let clamped = max(0, totalSeconds)
        let minutes = clamped / 60
        let seconds = clamped % 60
        return String(format: "%d:%02d", minutes, seconds)
    }
}

/// Dictation replaces the editor, sharing the same card and independent action row.
public struct VoiceDictationSurface: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    public let voice: VoiceCoordinator
    public let existingText: String
    public let minHeight: CGFloat
    public let cornerRadius: CGFloat
    public let canSendImmediately: Bool
    public let isSending: Bool
    public let queuesMessage: Bool
    public let onInsert: (String) -> Void
    public let onStopAndSend: (String) -> Void

    @State private var sessionStartDate: Date?
    @State private var isFinishingAction = false

    private var isAccessibilitySize: Bool { dynamicTypeSize.isAccessibilitySize }

    public init(
        voice: VoiceCoordinator,
        existingText: String = "",
        minHeight: CGFloat = 96,
        cornerRadius: CGFloat = 12,
        canSendImmediately: Bool = true,
        isSending: Bool = false,
        queuesMessage: Bool = false,
        onInsert: @escaping (String) -> Void,
        onStopAndSend: @escaping (String) -> Void
    ) {
        self.voice = voice
        self.existingText = existingText
        self.minHeight = minHeight
        self.cornerRadius = cornerRadius
        self.canSendImmediately = canSendImmediately
        self.isSending = isSending
        self.queuesMessage = queuesMessage
        self.onInsert = onInsert
        self.onStopAndSend = onStopAndSend
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)

        VStack(spacing: 0) {
            transcriptLayer
                .frame(maxWidth: .infinity, minHeight: max(0, minHeight - 48), alignment: .topLeading)
            // A bottom overlay clipped controls when the transcript grew above the keyboard.
            // The row owns its height and only the live transcript scrolls.
            controls
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 8)
                .padding(.bottom, 4)
        }
        .background {
            LiveVoiceWaveformBackdrop(voice: voice)
                .allowsHitTesting(false)
        }
        .clipShape(shape)
        .onChange(of: voice.dictationState, initial: true) { _, newState in
            switch newState {
            case .preparing, .listening:
                if sessionStartDate == nil { sessionStartDate = Date() }
            case .idle, .error:
                sessionStartDate = nil
            case .finalizing:
                break
            }
        }
    }

    // MARK: - Quiet Upper Reading Zone

    @ViewBuilder
    private var transcriptLayer: some View {
        VStack(alignment: .leading, spacing: 6) {
            switch voice.dictationState {
            case .error(let message):
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(theme.warning)
                        .padding(.top, 2)
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(theme.warning)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }

            case .preparing:
                Text(preparingStatusText)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(theme.textSecondary)
                    .lineLimit(isAccessibilitySize ? 3 : 2)
                    .fixedSize(horizontal: false, vertical: true)

                if case .downloading(let progress) = voice.sttStatus {
                    ProgressView(value: min(max(progress, 0), 1))
                        .tint(theme.primary)
                        .scaleEffect(x: 1, y: 0.72, anchor: .center)
                        .frame(maxWidth: 220)
                        .accessibilityLabel("Model download progress")
                }

            case .listening, .finalizing, .idle:
                let existing = existingText.trimmingCharacters(in: .whitespacesAndNewlines)
                let confirmed = voice.confirmedTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
                let volatile = voice.volatileTranscript.trimmingCharacters(in: .whitespacesAndNewlines)

                if existing.isEmpty && confirmed.isEmpty && volatile.isEmpty {
                    Text(voice.dictationState == .finalizing ? "Finalizing…" : "Listening…")
                        .font(.subheadline)
                        .foregroundStyle(theme.textSecondary.opacity(0.86))
                        .lineLimit(1)
                } else {
                    ScrollView(.vertical) {
                        composedTranscript(existing: existing, confirmed: confirmed, volatile: volatile)
                            .font(.subheadline)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .defaultScrollAnchor(.bottom)
                    .defaultScrollAnchor(.top, for: .alignment)
                    .frame(maxHeight: isAccessibilitySize ? 100 : 60)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 11)
    }

    private func composedTranscript(existing: String, confirmed: String, volatile: String) -> Text {
        var result = AttributedString()
        if !existing.isEmpty {
            var existingAttr = AttributedString(existing)
            existingAttr.foregroundColor = theme.textPrimary
            result.append(existingAttr)
        }
        if !confirmed.isEmpty {
            if !result.characters.isEmpty {
                result.append(AttributedString(" "))
            }
            var confirmedAttr = AttributedString(confirmed)
            confirmedAttr.foregroundColor = theme.textPrimary
            result.append(confirmedAttr)
        }
        if !volatile.isEmpty {
            if !result.characters.isEmpty {
                result.append(AttributedString(" "))
            }
            var volatileAttr = AttributedString(volatile)
            volatileAttr.foregroundColor = theme.textSecondary
            volatileAttr.font = .subheadline.italic()
            result.append(volatileAttr)
        }
        return Text(result)
    }

    private var preparingStatusText: String {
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
    }

    // MARK: - Actions

    private var canSend: Bool {
        voice.dictationState == .listening && canSendImmediately && !isSending && !isFinishingAction
    }

    private var controls: some View {
        HStack(spacing: 4) {
            if let start = sessionStartDate {
                TimelineView(.periodic(from: start, by: 1)) { context in
                    let elapsed = max(0, Int(context.date.timeIntervalSince(start)))
                    Text(DictationDraftComposer.formatDuration(elapsed))
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(theme.textPrimary)
                        .lineLimit(1)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(theme.elevSurface1, in: Capsule())
                        .accessibilityLabel("Elapsed time \(elapsed) seconds")
                }
            }
            Spacer(minLength: 0)
            Button {
                guard voice.dictationState != .idle else { return }
                Haptics.impact(.light)
                Task { await voice.cancelDictation() }
            } label: {
                Image(systemName: "xmark")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(theme.textPrimary)
                    .frame(width: 34, height: 34)
                    .background(theme.elevSurface1, in: Circle())
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .disabled(voice.dictationState == .idle)
            .accessibilityLabel("Cancel dictation")

            if case .error = voice.dictationState {
                Button {
                    Haptics.impact(.light)
                    Task { await voice.startDictation() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(theme.textOnAccent)
                        .frame(width: 34, height: 34)
                        .background(theme.primary, in: Circle())
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .disabled(isFinishingAction)
                .accessibilityLabel("Retry dictation")
            } else {
                Button {
                    guard voice.dictationState == .listening else { return }
                    finish { await DictationDraftComposer.finish(voice, apply: onInsert) }
                } label: {
                    Group {
                        if voice.dictationState == .listening {
                            Image(systemName: "pause.fill")
                                .font(.subheadline.weight(.semibold))
                        } else {
                            ProgressView().controlSize(.small)
                        }
                    }
                    .foregroundStyle(theme.textBright)
                    .frame(width: 34, height: 34)
                    .background(.ultraThinMaterial, in: Circle())
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                }
                .disabled(voice.dictationState != .listening || isFinishingAction)
                .accessibilityLabel("Pause dictation and insert text")

                Button {
                    guard canSend else { return }
                    finish { await DictationDraftComposer.finish(voice, apply: onStopAndSend) }
                } label: {
                    Group {
                        if isSending {
                            ProgressView().controlSize(.small)
                        } else {
                            Text(queuesMessage ? "Queue" : "Send").fixedSize()
                        }
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(canSend ? theme.textOnAccent : theme.textSecondary)
                    .padding(.horizontal, 12)
                    .frame(minWidth: 44, minHeight: 34)
                    .background(canSend ? theme.primary : theme.elevSurface1, in: Capsule())
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .disabled(!canSend)
                .accessibilityLabel(queuesMessage ? "Stop dictation and queue message" : "Stop dictation and send message")
            }
        }
        .buttonStyle(PressScaleButtonStyle())
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }

    // Cancel, Insert and Send all claim the action before the first async hop.
    private func finish(_ action: @escaping @MainActor () async -> Void) {
        guard !isFinishingAction, voice.dictationState != .idle, voice.dictationState != .finalizing else { return }
        isFinishingAction = true
        Haptics.impact(.light)
        Task {
            defer { isFinishingAction = false }
            await action()
        }
    }
}

// MARK: - Full-Bleed Shader Art Waveform Backdrop

private enum VoiceWaveformShaderSupport {
    /// True whenever a Metal GPU device is available (all iOS devices, Apple Silicon Simulators, and Macs).
    static let hasMetalDevice: Bool = {
        MTLCreateSystemDefaultDevice() != nil
    }()
}

/// Isolates high-frequency (~47 Hz) `voice.audioFeatures` observation from `VoiceDictationSurface`
/// so transcript text and controls don't re-evaluate on every CoreAudio buffer.
private struct LiveVoiceWaveformBackdrop: View {
    let voice: VoiceCoordinator

    var body: some View {
        VoiceWaveformBackdrop(
            features: voice.audioFeatures,
            style: voice.waveformStyle,
            state: voice.dictationState,
            commitPulseCount: voice.commitPulseCount,
            confidence: voice.transcriptConfidence
        )
    }
}

/// Full-bleed audio-reactive Metal waveform backdrop driven by noise-gated spectral telemetry
/// (`VoiceAudioFeatures`) and neural commit pulses, with a Canvas fallback when headless.
struct VoiceWaveformBackdrop: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let features: VoiceAudioFeatures
    let style: VoiceWaveformStyle
    let state: DictationState
    let commitPulseCount: UInt64
    let confidence: Float

    private var groundColor: Color {
        if theme.isLight {
            return theme.rawCanvas.mixedOKLCH(with: .white, selfWeight: 0.46).color
        }
        return theme.rawCanvas.liftedOKLCH(deltaL: 0.084).color
    }

    var body: some View {
        let params = VoiceWaveformShaderParameters.make(
            theme: theme,
            features: features,
            style: style,
            state: state,
            commitPulseCount: commitPulseCount,
            confidence: confidence,
            reduceMotion: reduceMotion
        )

        Group {
            if VoiceWaveformShaderSupport.hasMetalDevice {
                VoiceWaveformMetalView(params: params)
            } else {
                fallbackCanvas(
                    energy: Double(params.features.rms),
                    active: Double(params.activeFactor)
                )
            }
        }
        .accessibilityHidden(true)
    }

    /// Matching non-Metal fallback used only if no GPU device exists.
    private func fallbackCanvas(energy: Double, active: Double) -> some View {
        Canvas { context, canvasSize in
            context.fill(Path(CGRect(origin: .zero, size: canvasSize)), with: .color(groundColor))

            let w = max(canvasSize.width, 1)
            let h = max(canvasSize.height, 1)
            let yBase = h * 0.68
            let amp = (0.025 + 0.14 * energy) * (0.35 + 0.65 * active) * h
            let time = 1.35

            var primaryPath = Path()
            var secondaryPath = Path()
            let steps = 48
            for i in 0...steps {
                let u = Double(i) / Double(steps)
                let hEnv = sin(u * .pi)
                let x = u * w
                let rad = u * 2.0 * .pi
                let y1 = yBase - (0.56 * sin(rad * 1.15 - time * 2.15) + 0.30 * sin(rad * 2.25 + time * 2.95)) * amp * hEnv
                let y2 = (yBase + h * 0.055) - (0.58 * sin(rad * 0.92 - time * 1.55 + 1.25)) * amp * 0.78 * hEnv
                if i == 0 {
                    primaryPath.move(to: CGPoint(x: x, y: y1))
                    secondaryPath.move(to: CGPoint(x: x, y: y2))
                } else {
                    primaryPath.addLine(to: CGPoint(x: x, y: y1))
                    secondaryPath.addLine(to: CGPoint(x: x, y: y2))
                }
            }

            context.stroke(
                secondaryPath,
                with: .color(theme.ai.opacity(0.32 * active)),
                lineWidth: 2
            )
            context.stroke(
                primaryPath,
                with: .color(theme.primary.opacity(0.85 * active)),
                lineWidth: 2.2
            )
        }
    }
}
