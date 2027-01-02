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

/// Dictation replaces the editor inside a translucent glass vessel with a dedicated visual stage
/// for the live audio-reactive shader artwork, a bare bottom-left timer, and a compact bottom-right
/// glass action capsule.
public struct VoiceDictationSurface: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    public let voice: VoiceCoordinator
    public let existingText: String
    public let minHeight: CGFloat
    public let cornerRadius: CGFloat
    public let isFlushInCard: Bool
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
        minHeight: CGFloat = 148,
        cornerRadius: CGFloat = 12,
        isFlushInCard: Bool = false,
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
        self.isFlushInCard = isFlushInCard
        self.canSendImmediately = canSendImmediately
        self.isSending = isSending
        self.queuesMessage = queuesMessage
        self.onInsert = onInsert
        self.onStopAndSend = onStopAndSend
    }

    public var body: some View {
        let effectiveRadius: CGFloat = isFlushInCard ? 0 : cornerRadius
        let shape = RoundedRectangle(cornerRadius: effectiveRadius, style: .continuous)

        VStack(spacing: 0) {
            transcriptLayer
                .frame(maxWidth: .infinity, alignment: .topLeading)

            // Fixed-height showcase stage so the luminous shader art floats unobstructed between
            // the live transcript above and the compact bottom HUD below, without expanding
            // vertically inside `.safeAreaInset(edge: .bottom)`.
            Color.clear
                .frame(height: isAccessibilitySize ? 38 : 56)
                .allowsHitTesting(false)

            // A bottom overlay clipped controls when the transcript grew above the keyboard.
            // The row owns its height and only the live transcript scrolls.
            bottomHUDRow
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 14)
                .padding(.trailing, 10)
                .padding(.bottom, 10)
        }
        .frame(maxWidth: .infinity, minHeight: minHeight, alignment: .topLeading)
        .background {
            ZStack {
                VoiceGlassSurfaceSubstrate(
                    cornerRadius: effectiveRadius,
                    isListening: voice.dictationState == .listening
                )
                LiveVoiceWaveformBackdrop(voice: voice, glassBacked: false)
                    .allowsHitTesting(false)
            }
            .clipShape(shape)
        }
        .overlay {
            if !isFlushInCard {
                VoiceGlassBezelOverlay(
                    cornerRadius: effectiveRadius,
                    accentRim: voice.dictationState == .listening
                )
                .allowsHitTesting(false)
            }
        }
        .shadow(
            color: isFlushInCard ? .clear : Color.black.opacity(theme.isLight ? 0.08 : 0.28),
            radius: isFlushInCard ? 0 : 14,
            x: 0,
            y: isFlushInCard ? 0 : 6
        )
        .shadow(
            color: isFlushInCard ? .clear : Color.black.opacity(theme.isLight ? 0.04 : 0.16),
            radius: isFlushInCard ? 0 : 3,
            x: 0,
            y: isFlushInCard ? 0 : 1
        )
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
                        .foregroundStyle(theme.textSecondary.opacity(0.88))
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
                    .frame(maxHeight: isAccessibilitySize ? 96 : 64)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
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

    // MARK: - Bottom HUD (Bare Bottom-Left Timer + Compact Bottom-Right Glass Controls)

    private var canSend: Bool {
        voice.dictationState == .listening && canSendImmediately && !isSending && !isFinishingAction
    }

    private var bottomHUDRow: some View {
        HStack(alignment: .bottom, spacing: 8) {
            if let start = sessionStartDate {
                TimelineView(.periodic(from: start, by: 1)) { context in
                    let elapsed = max(0, Int(context.date.timeIntervalSince(start)))
                    Text(DictationDraftComposer.formatDuration(elapsed))
                        .font(.caption.weight(.medium).monospacedDigit())
                        .foregroundStyle(theme.textPrimary.opacity(0.80))
                        .shadow(
                            color: theme.isLight ? Color.white.opacity(0.60) : Color.black.opacity(0.65),
                            radius: 3,
                            x: 0,
                            y: 1
                        )
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.bottom, 6)
                        .accessibilityLabel("Elapsed time \(elapsed) seconds")
                }
            }

            Spacer(minLength: 8)

            glassControlsCapsule
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }

    private var glassControlsCapsule: some View {
        HStack(spacing: 4) {
            Button {
                guard voice.dictationState != .idle else { return }
                Haptics.impact(.light)
                Task { await voice.cancelDictation() }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(theme.textPrimary.opacity(0.86))
                    .frame(width: 30, height: 30)
                    .contentShape(Circle())
            }
            .disabled(voice.dictationState == .idle)
            .accessibilityLabel("Cancel dictation")

            if case .error = voice.dictationState {
                Button {
                    Haptics.impact(.light)
                    Task { await voice.startDictation() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(theme.textOnAccent)
                        .frame(width: 30, height: 30)
                        .background(theme.primary, in: Circle())
                        .contentShape(Circle())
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
                                .font(.system(size: 11.5, weight: .bold))
                        } else {
                            ProgressView().controlSize(.mini)
                        }
                    }
                    .foregroundStyle(theme.textBright)
                    .frame(width: 30, height: 30)
                    .background(
                        theme.rawTextBright.withAlpha(theme.isLight ? 0.10 : 0.13).color,
                        in: Circle()
                    )
                    .contentShape(Circle())
                }
                .disabled(voice.dictationState != .listening || isFinishingAction)
                .accessibilityLabel("Pause dictation and insert text")

                Button {
                    guard canSend else { return }
                    finish { await DictationDraftComposer.finish(voice, apply: onStopAndSend) }
                } label: {
                    Group {
                        if isSending {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(theme.textOnAccent)
                                .frame(width: 30, height: 30)
                        } else if queuesMessage {
                            Text("Queue")
                                .font(.system(size: 12.5, weight: .semibold))
                                .fixedSize()
                                .padding(.horizontal, 10)
                                .frame(minWidth: 30, minHeight: 30)
                        } else {
                            Image(systemName: "arrow.up")
                                .font(.system(size: 13, weight: .bold))
                                .frame(width: 30, height: 30)
                        }
                    }
                    .foregroundStyle(canSend ? theme.textOnAccent : theme.textSecondary.opacity(0.65))
                    .background(
                        canSend ? theme.primary : theme.rawTextBright.withAlpha(theme.isLight ? 0.10 : 0.11).color,
                        in: Capsule()
                    )
                    .contentShape(Capsule())
                }
                .disabled(!canSend)
                .accessibilityLabel(queuesMessage ? "Stop dictation and queue message" : "Stop dictation and send message")
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 4)
        .modifier(VoiceGlassCapsuleModifier())
        .buttonStyle(PressScaleButtonStyle())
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

// MARK: - Translucent Glass Vessel & Capsule Primitives

/// Translucent glass substrate for the voice dictation vessel (native iOS 26 Liquid Glass with
/// a crisp frosted-material fallback on iOS 18–25 / macOS 15).
struct VoiceGlassSurfaceSubstrate: View {
    @Environment(\.buddiesTheme) private var theme

    let cornerRadius: CGFloat
    let isListening: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let veil = theme.isLight
            ? theme.rawCanvas.mixedOKLCH(with: .white, selfWeight: 0.20).withAlpha(0.24).color
            : theme.rawCanvas.mixedOKLCH(with: .black, selfWeight: 0.65).withAlpha(0.28).color

        #if compiler(>=6.2)
        if #available(iOS 26.0, macOS 26.0, *) {
            Color.clear
                .glassEffect(.regular.tint(veil), in: shape)
        } else {
            fallbackGlass(shape: shape, veil: veil)
        }
        #else
        fallbackGlass(shape: shape, veil: veil)
        #endif
    }

    private func fallbackGlass(shape: RoundedRectangle, veil: Color) -> some View {
        ZStack {
            shape.fill(.ultraThinMaterial)
            shape.fill(
                LinearGradient(
                    stops: [
                        .init(color: veil.opacity(0.95), location: 0.0),
                        .init(color: veil.opacity(0.74), location: 0.52),
                        .init(color: veil.opacity(0.86), location: 1.0),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
        }
    }
}

/// Specular glass rim border around the dictation vessel.
struct VoiceGlassBezelOverlay: View {
    @Environment(\.buddiesTheme) private var theme

    let cornerRadius: CGFloat
    let accentRim: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let topSpecular = theme.isLight
            ? Color.white.opacity(0.78)
            : Color.white.opacity(0.28)
        let midRim = accentRim
            ? theme.primary.opacity(theme.isLight ? 0.34 : 0.32)
            : (theme.isLight ? Color.black.opacity(0.10) : Color.white.opacity(0.14))
        let bottomSpecular = theme.isLight
            ? Color.black.opacity(0.08)
            : Color.white.opacity(0.10)

        shape
            .strokeBorder(
                LinearGradient(
                    stops: [
                        .init(color: topSpecular, location: 0.0),
                        .init(color: midRim, location: 0.28),
                        .init(color: midRim.opacity(0.75), location: 0.78),
                        .init(color: bottomSpecular, location: 1.0),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                ),
                lineWidth: 1
            )
    }
}

/// Translucent Liquid Glass capsule styling for the compact bottom-right voice controls.
private struct VoiceGlassCapsuleModifier: ViewModifier {
    @Environment(\.buddiesTheme) private var theme

    func body(content: Content) -> some View {
        let fallbackTint = theme.isLight
            ? Color.white.opacity(0.20)
            : theme.rawCanvas.mixedOKLCH(with: .black, selfWeight: 0.65).withAlpha(0.20).color

        #if compiler(>=6.2)
        if #available(iOS 26.0, macOS 26.0, *) {
            content
                .glassEffect(.regular.interactive(), in: Capsule())
        } else {
            fallbackCapsule(content: content, tint: fallbackTint)
        }
        #else
        fallbackCapsule(content: content, tint: fallbackTint)
        #endif
    }

    private func fallbackCapsule(content: Content, tint: Color) -> some View {
        let border = theme.isLight
            ? Color.white.opacity(0.65)
            : Color.white.opacity(0.22)
        return content
            .background {
                ZStack {
                    Capsule().fill(.ultraThinMaterial)
                    Capsule().fill(tint)
                }
            }
            .overlay {
                Capsule()
                    .strokeBorder(
                        LinearGradient(
                            colors: [border, border.opacity(0.35)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.75
                    )
            }
            .shadow(
                color: Color.black.opacity(theme.isLight ? 0.08 : 0.24),
                radius: 8,
                x: 0,
                y: 2
            )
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
    var glassBacked: Bool = true

    var body: some View {
        VoiceWaveformBackdrop(
            features: voice.audioFeatures,
            neuralTelemetry: voice.neuralTelemetry,
            style: voice.waveformStyle,
            state: voice.dictationState,
            commitPulseCount: voice.commitPulseCount,
            confidence: voice.transcriptConfidence,
            glassBacked: glassBacked
        )
    }
}

/// Full-bleed audio-reactive Metal waveform backdrop driven by noise-gated spectral telemetry
/// (`VoiceAudioFeatures`), Silero neural VAD latents (`VoiceNeuralTelemetry`), and Parakeet commit
/// pulses, rendered with premultiplied alpha transparency inside a translucent glass vessel.
struct VoiceWaveformBackdrop: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let features: VoiceAudioFeatures
    var neuralTelemetry: VoiceNeuralTelemetry = .inactive
    let style: VoiceWaveformStyle
    let state: DictationState
    let commitPulseCount: UInt64
    let confidence: Float
    var glassBacked: Bool = true

    var body: some View {
        let params = VoiceWaveformShaderParameters.make(
            theme: theme,
            features: features,
            neuralTelemetry: neuralTelemetry,
            style: style,
            state: state,
            commitPulseCount: commitPulseCount,
            confidence: confidence,
            reduceMotion: reduceMotion
        )

        ZStack {
            if glassBacked {
                VoiceGlassSurfaceSubstrate(
                    cornerRadius: 0,
                    isListening: state == .listening
                )
            }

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
            let w = max(canvasSize.width, 1)
            let h = max(canvasSize.height, 1)
            let yBase = h * 0.56
            let amp = (0.04 + 0.18 * energy) * (0.35 + 0.65 * active) * h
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
                let y2 = (yBase + h * 0.075) - (0.58 * sin(rad * 0.92 - time * 1.55 + 1.25)) * amp * 0.78 * hEnv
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
                with: .color(theme.ai.opacity(0.42 * active)),
                lineWidth: 2.2
            )
            context.stroke(
                primaryPath,
                with: .color(theme.primary.opacity(0.88 * active)),
                lineWidth: 2.5
            )
        }
    }
}
