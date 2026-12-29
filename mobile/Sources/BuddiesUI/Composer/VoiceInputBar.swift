import BuddiesVoice
import Metal
import SwiftUI

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Pure merge and one-tap send rules shared by every unified dictation composer.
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

    /// Formats elapsed dictation duration as `M:SS`.
    public static func formatDuration(_ totalSeconds: Int) -> String {
        let clamped = max(0, totalSeconds)
        let minutes = clamped / 60
        let seconds = clamped % 60
        return String(format: "%d:%02d", minutes, seconds)
    }
}

/// Unified full-bleed dictation surface rendered directly inside the composer card while
/// `voice.dictationState != .idle`.
///
/// The shader waveform occupies the entire card form, keeping the upper reading zone calm
/// for live transcript text and floating the elapsed timer and compact pause/send controls
/// over the bottom-right corner.
public struct VoiceDictationSurface: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    public let voice: VoiceCoordinator
    public let existingText: String
    public let minHeight: CGFloat
    public let cornerRadius: CGFloat
    public let canSendImmediately: Bool
    public let isSending: Bool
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
        onInsert: @escaping (String) -> Void,
        onStopAndSend: @escaping (String) -> Void
    ) {
        self.voice = voice
        self.existingText = existingText
        self.minHeight = minHeight
        self.cornerRadius = cornerRadius
        self.canSendImmediately = canSendImmediately
        self.isSending = isSending
        self.onInsert = onInsert
        self.onStopAndSend = onStopAndSend
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)

        transcriptLayer
            .frame(maxWidth: .infinity, minHeight: minHeight, alignment: .topLeading)
            .background {
                VoiceWaveformBackdrop(
                    features: voice.audioFeatures,
                    style: voice.waveformStyle,
                    state: voice.dictationState,
                    commitPulseCount: voice.commitPulseCount,
                    confidence: voice.transcriptConfidence
                )
                .allowsHitTesting(false)
            }
            .overlay(alignment: .bottomTrailing) {
                // Bottom-right floating HUD (elapsed timer + compact cancel, pause-to-insert, send).
                floatingHUD
                    .padding(.trailing, 8)
                    .padding(.bottom, 8)
            }
            .frame(maxWidth: .infinity)
            .clipShape(shape)
        .onChange(of: voice.dictationState) { _, newState in
            switch newState {
            case .preparing, .listening:
                if sessionStartDate == nil {
                    sessionStartDate = Date()
                }
            case .idle, .error:
                sessionStartDate = nil
                isFinishingAction = false
            case .finalizing:
                break
            }
        }
        .onAppear {
            if voice.dictationState == .preparing || voice.dictationState == .listening {
                if sessionStartDate == nil {
                    sessionStartDate = Date()
                }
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
                    composedTranscript(existing: existing, confirmed: confirmed, volatile: volatile)
                        .font(.subheadline)
                        .lineLimit(4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 11)
        // Reserve the bottom band for the luminous focal ribbon and floating bottom-right HUD.
        .padding(.bottom, 48)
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

    // MARK: - Floating Bottom-Right HUD

    private var floatingHUD: some View {
        let hudTint = theme.isLight
            ? theme.rawCanvas.mixedOKLCH(with: .white, selfWeight: 0.25).withAlpha(0.46).color
            : theme.rawCanvas.mixedOKLCH(with: .black, selfWeight: 0.70).withAlpha(0.38).color
        let hudBorder = theme.isLight
            ? Color.black.opacity(0.10)
            : theme.rawTextBright.withAlpha(0.16).color

        return HStack(spacing: 4) {
            elapsedTimer

            cancelButton

            if case .error = voice.dictationState {
                retryButton
            } else {
                pauseToInsertButton
                sendFromDictationButton
            }
        }
        .padding(.leading, showsTimer ? 11 : 5)
        .padding(.trailing, 4)
        .padding(.vertical, 4)
        .background {
            ZStack {
                Capsule().fill(.ultraThinMaterial)
                Capsule().fill(hudTint)
            }
        }
        .overlay {
            Capsule()
                .strokeBorder(hudBorder, lineWidth: 0.75)
        }
        .shadow(
            color: Color.black.opacity(theme.isLight ? 0.06 : 0.20),
            radius: 6,
            x: 0,
            y: 1.5
        )
        // Floating HUD is chrome, so cap it like a toolbar; transcript above stays uncapped at AX3.
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }

    private var showsTimer: Bool {
        sessionStartDate != nil && (voice.dictationState == .listening || voice.dictationState == .preparing)
    }

    @ViewBuilder
    private var elapsedTimer: some View {
        if let start = sessionStartDate,
           voice.dictationState == .listening || voice.dictationState == .preparing
        {
            TimelineView(.periodic(from: start, by: 1.0)) { context in
                let elapsed = max(0, Int(context.date.timeIntervalSince(start)))
                Text(DictationDraftComposer.formatDuration(elapsed))
                    .font(.system(size: 11.5, weight: .medium, design: .rounded).monospacedDigit())
                    .foregroundStyle(theme.textPrimary.opacity(0.84))
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.trailing, 3)
                    .accessibilityLabel("Elapsed time \(elapsed) seconds")
            }
        }
    }

    private var cancelButton: some View {
        Button {
            Haptics.impact(.light)
            Task { await voice.cancelDictation() }
        } label: {
            Image(systemName: "xmark")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(theme.textSecondary.opacity(0.9))
                .frame(width: 26, height: 28)
                .contentShape(Circle())
        }
        .buttonStyle(FloatingHUDPressStyle())
        .disabled(isFinishingAction)
        .accessibilityLabel("Cancel dictation")
    }

    private var retryButton: some View {
        Button {
            Haptics.impact(.light)
            Task { await voice.startDictation() }
        } label: {
            Image(systemName: "arrow.clockwise")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(theme.textOnAccent)
                .frame(width: 28, height: 28)
                .background(theme.primary, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(FloatingHUDPressStyle())
        .accessibilityLabel("Retry dictation")
    }

    private var pauseToInsertButton: some View {
        let isBusy = voice.dictationState == .preparing || voice.dictationState == .finalizing || isFinishingAction

        return Button {
            guard !isBusy else { return }
            isFinishingAction = true
            Haptics.impact(.light)
            Task {
                let result = await voice.stopDictation()
                isFinishingAction = false
                onInsert(result)
            }
        } label: {
            Group {
                if voice.dictationState == .preparing || voice.dictationState == .finalizing {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(theme.primary)
                } else {
                    Image(systemName: "pause.fill")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(theme.textBright)
                }
            }
            .frame(width: 28, height: 28)
            .background(theme.rawTextBright.withAlpha(theme.isLight ? 0.11 : 0.14).color, in: Circle())
            .contentShape(Circle())
        }
        .buttonStyle(FloatingHUDPressStyle())
        .disabled(isBusy)
        .opacity(isBusy ? 0.65 : 1)
        .accessibilityLabel("Pause dictation and insert text")
    }

    private var sendFromDictationButton: some View {
        let isListening = voice.dictationState == .listening
        let isEnabled = isListening && canSendImmediately && !isSending && !isFinishingAction

        return Button {
            guard isEnabled else { return }
            isFinishingAction = true
            Haptics.impact(.medium)
            Task {
                let result = await voice.stopDictation()
                isFinishingAction = false
                onStopAndSend(result)
            }
        } label: {
            Group {
                if isSending {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(theme.textOnAccent)
                } else {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 12.5, weight: .bold))
                        .foregroundStyle(isEnabled ? theme.textOnAccent : theme.textSecondary.opacity(0.55))
                }
            }
            .frame(width: 28, height: 28)
            .background(
                isEnabled ? theme.primary : theme.rawTextBright.withAlpha(0.08).color,
                in: Circle()
            )
            .contentShape(Circle())
        }
        .buttonStyle(FloatingHUDPressStyle())
        .disabled(!isEnabled)
        .accessibilityLabel("Stop dictation and send message")
    }
}

private struct FloatingHUDPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.92 : 1.0)
            .opacity(configuration.isPressed ? 0.78 : 1.0)
            .animation(.easeOut(duration: 0.11), value: configuration.isPressed)
    }
}

// MARK: - Full-Bleed Shader Art Waveform Backdrop

private enum VoiceWaveformShaderSupport {
    /// True whenever a Metal GPU device is available (all iOS devices, Apple Silicon Simulators, and Macs).
    static let hasMetalDevice: Bool = {
        MTLCreateSystemDefaultDevice() != nil
    }()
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
