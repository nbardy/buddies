@preconcurrency import AVFoundation
import FluidAudio
import Foundation

/// A single incremental or confirmed transcription update emitted by an STT engine.
public struct TranscriptionUpdate: Sendable, Equatable {
    public let text: String
    public let isConfirmed: Bool
    public let confidence: Float
    /// Full confirmed transcript maintained by the underlying engine, when available.
    /// Carries seam edits (retired/re-spelled words or mid-word joins) across windows.
    public let confirmedTranscript: String
    /// Full volatile transcript maintained by the underlying engine, when available.
    public let volatileTranscript: String

    public init(
        text: String,
        isConfirmed: Bool,
        confidence: Float,
        confirmedTranscript: String = "",
        volatileTranscript: String = ""
    ) {
        self.text = text
        self.isConfirmed = isConfirmed
        self.confidence = confidence
        self.confirmedTranscript = confirmedTranscript
        self.volatileTranscript = volatileTranscript
    }
}

/// Selectable Parakeet / FastConformer-TDT CoreML speech-to-text models.
public enum ParakeetModelChoice: String, CaseIterable, Sendable, Codable, Identifiable {
    /// Fluid Speech Pro 1.0 by FluidVoice (CC BY 4.0): #2 Open ASR Leaderboard, 0.63B int8, 25 languages.
    case fluidSpeechPro = "fluid-speech-pro"
    /// Parakeet Ultra (moondream post-training of v3, int8 encoder — 25 languages).
    case ultra
    /// Parakeet Redux (moondream 2-bit ternary re-training of v3 — compact ~220 MB download).
    case redux
    /// Parakeet TDT 0.6B v3 (multilingual).
    case v3
    /// Parakeet TDT 0.6B v2 (English-only).
    case v2

    public var id: String { rawValue }

    public var shortDisplayName: String {
        switch self {
        case .fluidSpeechPro:
            return "Fluid Speech Pro"
        case .ultra:
            return "Parakeet Ultra"
        case .redux:
            return "Parakeet Redux"
        case .v3:
            return "Parakeet v3"
        case .v2:
            return "Parakeet v2"
        }
    }

    public var displayName: String {
        switch self {
        case .fluidSpeechPro:
            return "Fluid Speech Pro 1.0 (Best · 25 langs)"
        case .ultra:
            return "Parakeet Ultra (25 langs)"
        case .redux:
            return "Parakeet Redux (Compact · 220 MB)"
        case .v3:
            return "Parakeet v3 (Multilingual)"
        case .v2:
            return "Parakeet v2 (English)"
        }
    }

    public var detail: String {
        switch self {
        case .fluidSpeechPro:
            return "FluidVoice 0.63B int8 FastConformer-TDT (#2 Open ASR · CC BY 4.0)"
        case .ultra:
            return "Multilingual CoreML TDT 0.6B (int8)"
        case .redux:
            return "Compact 2-bit ternary multilingual TDT 0.6B"
        case .v3:
            return "Multilingual CoreML TDT 0.6B"
        case .v2:
            return "English-only CoreML TDT 0.6B"
        }
    }

    public var asrModelVersion: AsrModelVersion {
        switch self {
        case .fluidSpeechPro:
            return .ultra
        case .ultra:
            return .ultra
        case .redux:
            return .redux
        case .v3:
            return .v3
        case .v2:
            return .v2
        }
    }

    public var tdtConfig: TdtConfig {
        TdtConfig(blankId: asrModelVersion.blankId)
    }
}

/// Errors surfaced by `FluidParakeetSTTEngine`.
public enum ParakeetSTTError: LocalizedError, Sendable {
    case notPrepared
    case alreadyStreaming
    case modelLoadFailed(String)

    public var errorDescription: String? {
        switch self {
        case .notPrepared:
            return "Speech recognition model is not loaded."
        case .alreadyStreaming:
            return "A dictation session is already active."
        case .modelLoadFailed(let reason):
            return "Failed to load speech recognition model: \(reason)"
        }
    }
}

/// Abstraction over streaming speech-to-text engines so tests can run offline with mocks.
public protocol STTTranscribing: Sendable {
    func status() async -> VoiceEngineStatus
    func prepare(version: ParakeetModelChoice, onProgress: (@Sendable (Double) -> Void)?) async throws
    func prepare(
        version: ParakeetModelChoice,
        onProgress: (@Sendable (Double) -> Void)?,
        onSnapshot: (@Sendable (DownloadProgressSnapshot) -> Void)?
    ) async throws
    func startSession() async throws -> AsyncStream<TranscriptionUpdate>
    func feedAudio(_ buffer: AVAudioPCMBuffer) async
    func finishSession() async throws -> String
    func cancelSession() async
    func unload() async
}

public extension STTTranscribing {
    func prepare(
        version: ParakeetModelChoice,
        onProgress: (@Sendable (Double) -> Void)?,
        onSnapshot: (@Sendable (DownloadProgressSnapshot) -> Void)?
    ) async throws {
        try await prepare(version: version) { progress in
            onProgress?(progress)
            onSnapshot?(DownloadProgressSnapshot(
                fraction: progress,
                bytesDownloaded: 0,
                totalBytes: 0,
                bytesPerSecond: nil,
                isCompiling: progress >= 1.0
            ))
        }
    }
}

/// On-device streaming speech-to-text engine backed by FluidAudio v0.18.8 Parakeet CoreML.
public actor FluidParakeetSTTEngine: STTTranscribing {
    private let baseConfig: SlidingWindowAsrConfig
    private var currentStatus: VoiceEngineStatus = .unloaded
    private var loadedModels: AsrModels?
    private var loadedVersion: ParakeetModelChoice?
    private var manager: SlidingWindowAsrManager?
    private var forwardTask: Task<Void, Never>?
    private var outputContinuation: AsyncStream<TranscriptionUpdate>.Continuation?
    private var sessionID: UInt64 = 0
    private var prepareGeneration: UInt64 = 0

    public init(config: SlidingWindowAsrConfig = .default) {
        VoiceModelRegistry.configureDefaultMirrorIfNeeded()
        self.baseConfig = config
    }

    public func status() async -> VoiceEngineStatus {
        currentStatus
    }

    public func prepare(
        version: ParakeetModelChoice,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws {
        try await prepare(version: version, onProgress: onProgress, onSnapshot: nil)
    }

    public func prepare(
        version: ParakeetModelChoice,
        onProgress: (@Sendable (Double) -> Void)? = nil,
        onSnapshot: (@Sendable (DownloadProgressSnapshot) -> Void)? = nil
    ) async throws {
        if loadedModels != nil, loadedVersion == version, currentStatus == .ready {
            return
        }

        // Wait for any active streaming session to stop before swapping weights.
        if manager != nil {
            await cancelSession()
        }

        prepareGeneration &+= 1
        let generation = prepareGeneration
        currentStatus = .downloading(progress: 0)

        let progressHandler: ProgressHandler = { [weak self] progress in
            let normalized = Self.normalizedDownloadProgress(for: progress)
            let isCompiling: Bool
            if case .compiling = progress.phase { isCompiling = true } else { isCompiling = false }
            onProgress?(normalized)
            onSnapshot?(DownloadProgressSnapshot(
                fraction: normalized,
                bytesDownloaded: 0,
                totalBytes: 0,
                bytesPerSecond: nil,
                isCompiling: isCompiling
            ))
            Task { [weak self] in
                await self?.applyProgress(progress, generation: generation)
            }
        }

        do {
            VoiceModelRegistry.configureDefaultMirrorIfNeeded()
            let models: AsrModels
            if version == .fluidSpeechPro {
                models = try await FluidSpeechProLoader.downloadAndLoad(
                    onProgress: { [weak self] progress in
                        let clamped = min(max(progress, 0), 1)
                        onProgress?(clamped)
                        Task { [weak self] in
                            await self?.applyNormalizedProgress(clamped, generation: generation)
                        }
                    },
                    onSnapshot: onSnapshot
                )
            } else {
                models = try await AsrModels.downloadAndLoad(
                    version: version.asrModelVersion,
                    progressHandler: progressHandler
                )
            }

            // Guard against a concurrent unload() or newer prepare() finishing out of order.
            guard prepareGeneration == generation else {
                return
            }

            loadedModels = models
            loadedVersion = version
            currentStatus = .ready
        } catch {
            if prepareGeneration == generation {
                currentStatus = .error(error.localizedDescription)
            }
            throw error
        }
    }

    public func startSession() async throws -> AsyncStream<TranscriptionUpdate> {
        guard let models = loadedModels, let version = loadedVersion else {
            throw ParakeetSTTError.notPrepared
        }
        guard manager == nil else {
            throw ParakeetSTTError.alreadyStreaming
        }

        // SlidingWindowAsrManager finishes its internal input stream on finish()/cancel(),
        // so each dictation session gets a fresh manager bound to the cached CoreML models.
        let sessionConfig = baseConfig.applying(tdtConfig: version.tdtConfig)
        let sessionManager = SlidingWindowAsrManager(config: sessionConfig)
        try await sessionManager.loadModels(models)

        let nativeUpdates = await sessionManager.transcriptionUpdates
        let (stream, continuation) = AsyncStream<TranscriptionUpdate>.makeStream()
        self.outputContinuation = continuation

        sessionID &+= 1
        let activeSessionID = sessionID
        let sessionTask = Task { [weak self] in
            for await update in nativeUpdates {
                if Task.isCancelled { break }
                continuation.yield(
                    TranscriptionUpdate(
                        text: update.text,
                        isConfirmed: update.isConfirmed,
                        confidence: update.confidence,
                        confirmedTranscript: update.confirmedTranscript,
                        volatileTranscript: update.volatileTranscript
                    )
                )
            }
            continuation.finish()
            await self?.clearOutputIfCurrent(sessionID: activeSessionID)
        }
        self.forwardTask = sessionTask

        do {
            try await sessionManager.startStreaming(source: .microphone)
            self.manager = sessionManager
            return stream
        } catch {
            sessionTask.cancel()
            continuation.finish()
            self.forwardTask = nil
            self.outputContinuation = nil
            await sessionManager.cancel()
            try? await sessionManager.reset()
            throw error
        }
    }

    public func feedAudio(_ buffer: AVAudioPCMBuffer) async {
        guard let manager else { return }
        await manager.streamAudio(buffer)
    }

    public func finishSession() async throws -> String {
        guard let activeManager = manager else {
            return ""
        }
        self.manager = nil

        let task = self.forwardTask
        let continuation = self.outputContinuation
        self.forwardTask = nil
        self.outputContinuation = nil

        do {
            let finalText = try await activeManager.finish()
            try? await activeManager.reset()
            task?.cancel()
            continuation?.finish()
            await task?.value
            return finalText
        } catch {
            task?.cancel()
            continuation?.finish()
            await task?.value
            try? await activeManager.reset()
            throw error
        }
    }

    public func cancelSession() async {
        let activeManager = self.manager
        let task = self.forwardTask
        let continuation = self.outputContinuation

        self.manager = nil
        self.forwardTask = nil
        self.outputContinuation = nil

        task?.cancel()
        continuation?.finish()

        if let activeManager {
            await activeManager.cancel()
            try? await activeManager.reset()
        }
        await task?.value
    }

    public func unload() async {
        prepareGeneration &+= 1
        await cancelSession()
        loadedModels = nil
        loadedVersion = nil
        currentStatus = .unloaded
    }

    // MARK: - Private

    /// FluidAudio's `ProgressReporter` assigns `[0.0, 0.5]` to downloading and `[0.5, 1.0]`
    /// to CoreML compilation. Rescale the download phase to `[0.0, 0.99]` so UI percentages
    /// reflect real download completion, and emit `1.0` once CoreML compilation starts.
    public static func normalizedDownloadProgress(for progress: DownloadProgress) -> Double {
        switch progress.phase {
        case .listing:
            return 0.0
        case .downloading:
            let downloadRatio = min(max(progress.fractionCompleted * 2.0, 0.0), 0.99)
            return downloadRatio
        case .compiling:
            return 1.0
        }
    }

    private func applyNormalizedProgress(_ fraction: Double, generation: UInt64) {
        guard prepareGeneration == generation else { return }
        switch currentStatus {
        case .downloading, .loading:
            break
        default:
            return
        }
        if fraction >= 1.0 {
            currentStatus = .loading
        } else {
            currentStatus = .downloading(progress: min(max(fraction, 0), 0.99))
        }
    }

    private func applyProgress(_ progress: DownloadProgress, generation: UInt64) {
        guard prepareGeneration == generation else { return }
        switch currentStatus {
        case .downloading, .loading:
            break
        default:
            return
        }

        switch progress.phase {
        case .listing, .downloading:
            currentStatus = .downloading(progress: Self.normalizedDownloadProgress(for: progress))
        case .compiling:
            currentStatus = .loading
        }
    }

    private func clearOutputIfCurrent(sessionID id: UInt64) {
        guard self.sessionID == id else { return }
        outputContinuation = nil
        forwardTask = nil
    }
}
