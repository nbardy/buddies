import FluidAudio
import Foundation

/// Abstraction over real-time neural voice activity detection and recurrent latent extraction
/// so unit tests stay deterministic and offline without downloading CoreML models.
public protocol SpeechVADDetecting: Sendable {
    func prepareIfNeeded() async -> Bool
    func startSession() async
    func processSamples(_ samples: [Float], sampleRate: Double) async -> VoiceNeuralTelemetry?
    func finishSession() async
}

/// Real-time neural speech gate + 128-dim LSTM latent extractor backed by FluidAudio's
/// bundled Silero VAD (`VadManager`).
///
/// Runs asynchronously on a dedicated background task: never blocks CoreAudio capture or
/// Parakeet STT, and degrades silently to pure vDSP FFT if offline or unavailable.
public actor FluidSileroVADEngine: SpeechVADDetecting {
    private static let targetSampleRate: Double = Double(VadManager.sampleRate) // 16_000 Hz
    private static let chunkSize: Int = VadManager.chunkSize // 4096 samples (256 ms @ 16 kHz)

    private var manager: VadManager?
    private var streamState: VadStreamState?
    private var sampleRing: [Float] = []
    private var loadAttempted = false

    public init() {}

    public func prepareIfNeeded() async -> Bool {
        if manager != nil { return true }
        guard !loadAttempted else { return false }
        loadAttempted = true
        VoiceModelRegistry.configureDefaultMirrorIfNeeded()
        do {
            let vad = try await VadManager(
                config: VadConfig(defaultThreshold: 0.45, computeUnits: .cpuAndNeuralEngine)
            )
            self.manager = vad
            return true
        } catch {
            // Optional enhancement: never fail dictation if offline or model download fails.
            return false
        }
    }

    public func startSession() async {
        sampleRing.removeAll(keepingCapacity: true)
        if let manager {
            streamState = await manager.makeStreamState()
        } else {
            streamState = nil
        }
    }

    public func processSamples(_ samples: [Float], sampleRate: Double) async -> VoiceNeuralTelemetry? {
        guard let manager, !samples.isEmpty, sampleRate > 0 else { return nil }

        samples.withUnsafeBufferPointer { ptr in
            Self.appendResampled16k(
                from: ptr,
                sourceRate: sampleRate,
                into: &sampleRing
            )
        }

        var latest: VoiceNeuralTelemetry?
        while sampleRing.count >= Self.chunkSize {
            let chunk = Array(sampleRing.prefix(Self.chunkSize))
            sampleRing.removeFirst(Self.chunkSize)

            let currentState: VadStreamState
            if let existing = streamState {
                currentState = existing
            } else {
                currentState = await manager.makeStreamState()
            }

            do {
                let result = try await manager.processStreamingChunk(chunk, state: currentState)
                streamState = result.state
                let projected = VoiceNeuralTelemetry.projectHiddenState(result.state.modelState.hiddenState)
                latest = VoiceNeuralTelemetry(
                    speechProbability: result.probability,
                    latentWarmth: projected.warmth,
                    latentFlow: projected.flow,
                    isActive: true
                )
            } catch {
                // Keep dictation smooth even if a single inference frame fails.
                break
            }
        }
        return latest
    }

    public func finishSession() async {
        sampleRing.removeAll(keepingCapacity: false)
        streamState = nil
    }

    /// Lightweight linear resampler from arbitrary hardware capture rate (e.g. 48 / 44.1 / 16 kHz)
    /// to 16 kHz mono Float32 for Silero VAD chunks.
    public static func appendResampled16k(
        from source: UnsafeBufferPointer<Float>,
        sourceRate: Double,
        into destination: inout [Float]
    ) {
        guard !source.isEmpty, sourceRate > 0 else { return }
        if abs(sourceRate - targetSampleRate) < 1.0 {
            destination.reserveCapacity(destination.count + source.count)
            for sample in source {
                destination.append(sample.isFinite ? sample : 0)
            }
            return
        }

        let ratio = sourceRate / targetSampleRate
        let outCount = Int(Double(source.count) / ratio)
        guard outCount > 0 else { return }
        destination.reserveCapacity(destination.count + outCount)
        let lastIndex = source.count - 1
        for i in 0..<outCount {
            let pos = Double(i) * ratio
            let idx0 = min(Int(pos), lastIndex)
            let idx1 = min(idx0 + 1, lastIndex)
            let frac = Float(pos - Double(idx0))
            let s0 = source[idx0]
            let s1 = source[idx1]
            let interp = (s0.isFinite ? s0 : 0) * (1 - frac) + (s1.isFinite ? s1 : 0) * frac
            destination.append(interp)
        }
    }
}
