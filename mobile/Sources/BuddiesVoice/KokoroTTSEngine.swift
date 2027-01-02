import FluidAudio
import Foundation

/// Abstraction over a streaming text-to-speech synthesis backend.
public protocol TTSSynthesizing: Sendable {
    func status() async -> VoiceEngineStatus
    func prepare(defaultVoice: String) async throws
    func synthesizeStream(text: String, voice: String, speed: Float) -> AsyncThrowingStream<AudioPCMChunk, Error>
    func unload() async
}

/// On-device Kokoro-82M TTS engine backed by `FluidAudio.KokoroAneManager`.
public actor FluidKokoroTTSEngine: TTSSynthesizing {
    private var manager: KokoroAneManager?
    private var currentDefaultVoice: String
    private var engineStatus: VoiceEngineStatus = .unloaded
    private var prepareTask: Task<Void, Error>?

    public init(defaultVoice: String = KokoroAneConstants.defaultVoice) {
        VoiceModelRegistry.configureDefaultMirrorIfNeeded()
        self.currentDefaultVoice = defaultVoice
    }

    public func status() async -> VoiceEngineStatus {
        engineStatus
    }

    public func prepare(defaultVoice: String) async throws {
        if let active = manager, engineStatus.isReady {
            if currentDefaultVoice != defaultVoice {
                currentDefaultVoice = defaultVoice
                await active.setDefaultVoice(defaultVoice)
            }
            return
        }

        if let existingTask = prepareTask {
            try await existingTask.value
            if let active = manager, currentDefaultVoice != defaultVoice {
                currentDefaultVoice = defaultVoice
                await active.setDefaultVoice(defaultVoice)
            }
            return
        }

        currentDefaultVoice = defaultVoice
        engineStatus = .loading

        let task = Task<Void, Error> {
            let loadedManager = try await self.loadWithFallback(defaultVoice: defaultVoice)
            guard !Task.isCancelled else {
                await loadedManager.cleanup()
                throw CancellationError()
            }
            self.finishPrepare(with: loadedManager)
        }
        prepareTask = task

        do {
            try await task.value
            prepareTask = nil
        } catch is CancellationError {
            prepareTask = nil
            if !engineStatus.isReady {
                engineStatus = .unloaded
            }
            throw CancellationError()
        } catch {
            prepareTask = nil
            engineStatus = .error(error.localizedDescription)
            throw error
        }
    }

    public nonisolated func synthesizeStream(
        text: String,
        voice: String,
        speed: Float
    ) -> AsyncThrowingStream<AudioPCMChunk, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else {
                        continuation.finish()
                        return
                    }

                    let activeManager = try await self.requireManager(defaultVoice: voice)
                    let clampedSpeed = max(0.5, min(2.0, speed))

                    for try await result in activeManager.synthesizeStreaming(
                        text: trimmed,
                        voice: voice,
                        speed: clampedSpeed
                    ) {
                        try Task.checkCancellation()
                        guard !result.samples.isEmpty else { continue }
                        continuation.yield(
                            AudioPCMChunk(
                                samples: result.samples,
                                sampleRate: result.sampleRate
                            )
                        )
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    public func unload() async {
        prepareTask?.cancel()
        prepareTask = nil

        let activeManager = manager
        manager = nil
        engineStatus = .unloaded
        await activeManager?.cleanup()
    }

    // MARK: - Private

    private func requireManager(defaultVoice: String) async throws -> KokoroAneManager {
        if let active = manager, engineStatus.isReady {
            return active
        }
        try await prepare(defaultVoice: defaultVoice)
        guard let active = manager else {
            throw KokoroAneError.modelNotLoaded("KokoroAneManager")
        }
        return active
    }

    private func finishPrepare(with loadedManager: KokoroAneManager) {
        self.manager = loadedManager
        self.engineStatus = .ready
    }

    private nonisolated func loadWithFallback(defaultVoice: String) async throws -> KokoroAneManager {
        VoiceModelRegistry.configureDefaultMirrorIfNeeded()
        let v3Manager = KokoroAneManager(
            variant: .english,
            defaultVoice: defaultVoice,
            version: .v3
        )
        do {
            // Skip eager multi-stage prewarm (~35s stall on first load), matching legacy init.
            try await v3Manager.initialize(preloadVoices: nil, prewarm: [])
            return v3Manager
        } catch is CancellationError {
            await v3Manager.cleanup()
            throw CancellationError()
        } catch let urlError as URLError {
            await v3Manager.cleanup()
            throw urlError
        } catch let kokoroError as KokoroAneError {
            await v3Manager.cleanup()
            switch kokoroError {
            case .downloadFailed, .voiceNotFound:
                throw kokoroError
            default:
                break
            }
        } catch {
            await v3Manager.cleanup()
        }

        try Task.checkCancellation()

        let legacyManager = KokoroAneManager(
            variant: .english,
            defaultVoice: defaultVoice,
            version: .legacy
        )
        do {
            try await legacyManager.initialize(preloadVoices: nil, prewarm: [])
            return legacyManager
        } catch {
            await legacyManager.cleanup()
            throw error
        }
    }
}
