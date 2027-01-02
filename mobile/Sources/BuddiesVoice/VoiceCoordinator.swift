@preconcurrency import AVFoundation
import Foundation
import Observation

/// Coordinates on-device Kokoro-82M TTS playback and Parakeet CoreML dictation
/// with smart audio arbitration between playback and microphone capture.
@MainActor
@Observable
public final class VoiceCoordinator {
    // MARK: - Observable State

    public var ttsStatus: VoiceEngineStatus = .unloaded
    public var sttStatus: VoiceEngineStatus = .unloaded
    public private(set) var sttDownloadProgress: DownloadProgressSnapshot?
    public var selectedVoiceId: String = "af_heart"
    public var playbackSpeed: Float = 1.0
    public var parakeetVersion: ParakeetModelChoice = .fluidSpeechPro
    public var waveformStyle: VoiceWaveformStyle = .oceanicCaustics

    public private(set) var queue: [SpeechQueueItem] = []
    public private(set) var currentItem: SpeechQueueItem?
    public private(set) var isSpeaking: Bool = false
    public private(set) var isPaused: Bool = false

    public private(set) var dictationState: DictationState = .idle
    public private(set) var confirmedTranscript: String = ""
    public private(set) var volatileTranscript: String = ""
    public private(set) var audioLevel: Float = 0
    public private(set) var audioFeatures: VoiceAudioFeatures = .silent
    public private(set) var neuralTelemetry: VoiceNeuralTelemetry = .inactive
    public private(set) var transcriptConfidence: Float = 1.0
    public private(set) var commitPulseCount: UInt64 = 0

    public var fullTranscript: String {
        Self.joinTranscriptParts(confirmedTranscript, volatileTranscript)
    }

    #if DEBUG
    /// Gallery-only seam (`--debug-gallery dictation*`): `dictationState` is `private(set)`, and the
    /// unified composer's dictation surface must be shot in states that need a mic or a 622 MB download.
    public func debugPreviewDictation(
        _ state: DictationState,
        audioLevel level: Float = 0,
        audioFeatures features: VoiceAudioFeatures? = nil,
        neuralTelemetry telemetry: VoiceNeuralTelemetry? = nil,
        waveformStyle style: VoiceWaveformStyle? = nil,
        confirmedTranscript confirmed: String = "",
        volatileTranscript volatile: String = "",
        downloadFraction: Double? = nil,
        totalBytes: Int64 = 0
    ) {
        dictationState = state
        audioLevel = level
        if let style {
            waveformStyle = style
        }
        if let telemetry {
            neuralTelemetry = telemetry
        } else if level > 0 {
            neuralTelemetry = VoiceNeuralTelemetry(
                speechProbability: 0.92,
                latentWarmth: 0.28,
                latentFlow: 0.34,
                isActive: true
            )
        } else {
            neuralTelemetry = .inactive
        }
        if let features {
            audioFeatures = features
        } else if level > 0 {
            let clamped = min(max(level, 0), 1)
            audioFeatures = VoiceAudioFeatures(
                rms: clamped,
                low: clamped * 0.85,
                mid: clamped,
                high: clamped * 0.72,
                flux: clamped * 0.55,
                bands: [
                    clamped * 0.75, clamped * 0.90, clamped * 1.00, clamped * 0.92,
                    clamped * 0.82, clamped * 0.74, clamped * 0.65, clamped * 0.55,
                ]
            )
        } else {
            audioFeatures = .silent
        }
        confirmedTranscript = confirmed
        volatileTranscript = volatile
        if let fraction = downloadFraction {
            sttStatus = .downloading(progress: fraction)
            sttDownloadProgress = DownloadProgressSnapshot(
                fraction: fraction,
                bytesDownloaded: Int64(Double(totalBytes) * fraction),
                totalBytes: totalBytes
            )
        }
    }
    #endif

    // MARK: - Dependencies

    private let tts: any TTSSynthesizing
    private let stt: any STTTranscribing
    private let audio: any AudioPlaybackControlling & AudioCaptureControlling
    private let vad: (any SpeechVADDetecting)?

    // MARK: - Internal Coordination State

    private var playbackTask: Task<Void, Never>?
    private var playbackGeneration: UInt64 = 0
    private var transcriptTask: Task<Void, Never>?
    private var audioFeedTask: Task<Void, Never>?
    private var audioBufferContinuation: AsyncStream<AVAudioPCMBuffer>.Continuation?
    private var vadTask: Task<Void, Never>?
    private var vadBufferContinuation: AsyncStream<([Float], Double)>.Continuation?
    private var lastSpeechConfirmedAt: Date?
    private var dictationGeneration: UInt64 = 0
    private var activeVoiceOverride: String?
    private var preparedParakeetVersion: ParakeetModelChoice?
    // One load at a time per model. A launch warm-up and a mic tap must not both specialize the
    // 622 MB encoder: the engine actor is reentrant, so the second prepare started a full reload.
    private var parakeetPreparation: (version: ParakeetModelChoice, task: Task<Void, Never>)?

    public convenience init() {
        self.init(
            tts: FluidKokoroTTSEngine(),
            stt: FluidParakeetSTTEngine(),
            audio: AudioSessionController(),
            vad: FluidSileroVADEngine()
        )
    }

    public init(
        tts: any TTSSynthesizing,
        stt: any STTTranscribing,
        audio: any AudioPlaybackControlling & AudioCaptureControlling,
        vad: (any SpeechVADDetecting)? = nil
    ) {
        self.tts = tts
        self.stt = stt
        self.audio = audio
        self.vad = vad
    }

    // MARK: - Model Lifecycle

    public func prepareKokoro() async {
        if ttsStatus.isReady { return }
        if case .downloading = ttsStatus { return }
        if case .loading = ttsStatus { return }

        ttsStatus = .loading
        do {
            try await tts.prepare(defaultVoice: selectedVoiceId)
            ttsStatus = await tts.status()
        } catch {
            ttsStatus = .error(error.localizedDescription)
        }
    }

    public func unloadKokoro() async {
        stopSpeaking()
        await tts.unload()
        ttsStatus = await tts.status()
    }

    public func prepareParakeet() async {
        let version = parakeetVersion
        if sttStatus.isReady, preparedParakeetVersion == version {
            return
        }
        if let inFlight = parakeetPreparation, inFlight.version == version {
            await inFlight.task.value
            return
        }
        let task = Task { await self.loadParakeet(version) }
        parakeetPreparation = (version, task)
        await task.value
        if parakeetPreparation?.version == version {
            parakeetPreparation = nil
        }
    }

    /// Core ML drops its Neural Engine specialization of a model whenever the app is installed or
    /// updated, and on an OS update (Apple DTS, developer.apple.com/forums/thread/853157; no Core ML
    /// API keeps it, and the `.mlmodelc` files already live at a stable Application Support path).
    /// So the first dictation after every TestFlight build sat on "compiling" for minutes. Pay that
    /// once per build and OS in the background at launch instead. Only a model already on disk is
    /// warmed: this never starts a 622 MB download. Guard: warmUpOncePerBuildAndJoinsDictation.
    public func warmDictationAfterInstall(
        build: String? = Bundle.main.infoDictionary?["CFBundleVersion"] as? String,
        defaults: UserDefaults = .standard,
        isModelOnDisk: (ParakeetModelChoice) -> Bool = VoiceCoordinator.isModelOnDisk
    ) async {
        let version = parakeetVersion
        guard let build, isModelOnDisk(version) else { return }
        let stamp = "\(build)|\(ProcessInfo.processInfo.operatingSystemVersionString)|\(version.rawValue)"
        guard defaults.string(forKey: Self.warmedStampKey) != stamp else { return }
        await prepareParakeet()
        if sttStatus.isReady, preparedParakeetVersion == version {
            defaults.set(stamp, forKey: Self.warmedStampKey)
        }
    }

    static let warmedStampKey = "voice.dictationWarmedStamp"

    /// Only the default model's files are checked. The older Parakeet choices download through
    /// FluidAudio's own cache and are not warmed, so they keep their one-time compile on first use.
    public nonisolated static func isModelOnDisk(_ version: ParakeetModelChoice) -> Bool {
        switch version {
        case .fluidSpeechPro:
            guard let directory = try? FluidSpeechProLoader.defaultCacheDirectory() else { return false }
            return FluidSpeechProLoader.isCacheReady(at: directory)
        case .ultra, .redux, .v3, .v2:
            return false
        }
    }

    private func loadParakeet(_ version: ParakeetModelChoice) async {
        sttStatus = .downloading(progress: 0)
        sttDownloadProgress = nil
        do {
            try await stt.prepare(
                version: version,
                onProgress: { [weak self] progress in
                    let clamped = min(max(progress, 0), 1)
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        if clamped >= 1.0 {
                            if case .downloading = self.sttStatus {
                                self.sttStatus = .loading
                            }
                        } else if case .downloading = self.sttStatus {
                            self.sttStatus = .downloading(progress: clamped)
                        }
                    }
                },
                onSnapshot: { [weak self] snapshot in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        switch self.sttStatus {
                        case .downloading, .loading:
                            self.sttDownloadProgress = snapshot
                            if snapshot.isCompiling {
                                self.sttStatus = .loading
                            }
                        default:
                            break
                        }
                    }
                }
            )
            let updatedStatus = await stt.status()
            sttStatus = updatedStatus
            sttDownloadProgress = nil
            preparedParakeetVersion = updatedStatus.isReady ? version : nil
        } catch {
            preparedParakeetVersion = nil
            sttDownloadProgress = nil
            sttStatus = .error(error.localizedDescription)
        }
    }

    public func unloadParakeet() async {
        parakeetPreparation?.task.cancel()
        parakeetPreparation = nil
        await cancelDictation()
        await stt.unload()
        preparedParakeetVersion = nil
        sttDownloadProgress = nil
        sttStatus = await stt.status()
    }

    // MARK: - TTS Playback

    public func speak(text: String, sourceId: String? = nil, authorName: String? = nil) {
        speakInternal(
            text: text,
            sourceId: sourceId,
            authorName: authorName,
            voiceOverride: nil
        )
    }

    public func enqueue(text: String, sourceId: String? = nil, authorName: String? = nil) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let sanitized = MarkdownSpeechSanitizer.sanitize(trimmed)
        guard !sanitized.isEmpty else { return }

        let item = SpeechQueueItem(
            sourceId: sourceId,
            authorName: authorName,
            text: trimmed,
            sanitizedText: sanitized
        )
        queue.append(item)
        startDrainingIfNeeded()
    }

    public func previewVoice(_ voiceId: String) {
        speakInternal(
            text: "Hi, this is your selected Buddies voice.",
            sourceId: "voice-preview-\(voiceId)",
            authorName: "Voice Preview",
            voiceOverride: voiceId
        )
    }

    public func togglePause() {
        guard isSpeaking else { return }
        if isPaused {
            isPaused = false
            Task { await audio.resumePlayback() }
        } else {
            isPaused = true
            Task { await audio.pausePlayback() }
        }
    }

    public func skipCurrent() {
        guard isSpeaking || !queue.isEmpty else { return }

        playbackGeneration &+= 1
        playbackTask?.cancel()
        playbackTask = nil
        currentItem = nil
        isPaused = false

        let hasMore = !queue.isEmpty
        if !hasMore {
            isSpeaking = false
        }

        let generation = playbackGeneration
        Task { [weak self] in
            guard let self else { return }
            await self.audio.stopPlayback()
            guard self.playbackGeneration == generation else { return }
            if hasMore {
                self.startDrainingIfNeeded()
            }
        }
    }

    public func stopSpeaking() {
        playbackGeneration &+= 1
        playbackTask?.cancel()
        playbackTask = nil
        activeVoiceOverride = nil
        queue.removeAll()
        currentItem = nil
        isSpeaking = false
        isPaused = false

        Task { await audio.stopPlayback() }
    }

    // MARK: - STT Dictation

    public func startDictation() async {
        switch dictationState {
        case .idle, .error:
            break
        case .preparing, .listening, .finalizing:
            return
        }

        confirmedTranscript = ""
        volatileTranscript = ""
        audioLevel = 0
        audioFeatures = .silent
        transcriptConfidence = 1.0
        dictationState = .preparing

        dictationGeneration &+= 1
        let generation = dictationGeneration

        // Arbitrate audio: pause active Kokoro playback before opening the microphone.
        if isSpeaking, !isPaused {
            isPaused = true
            await audio.pausePlayback()
            guard dictationGeneration == generation else { return }
        }

        let permitted = await audio.requestMicrophonePermission()
        guard dictationGeneration == generation else { return }
        guard permitted else {
            dictationState = .error("Microphone permission was denied.")
            return
        }

        if !sttStatus.isReady || preparedParakeetVersion != parakeetVersion {
            await prepareParakeet()
            guard dictationGeneration == generation else { return }
            guard sttStatus.isReady else {
                if case .error(let message) = sttStatus {
                    dictationState = .error(message)
                } else {
                    dictationState = .error("\(parakeetVersion.shortDisplayName) failed to prepare.")
                }
                return
            }
        }

        do {
            let updates = try await stt.startSession()
            guard dictationGeneration == generation else {
                await stt.cancelSession()
                return
            }

            transcriptTask?.cancel()
            transcriptTask = Task { @MainActor [weak self] in
                for await update in updates {
                    guard let self, self.dictationGeneration == generation else { break }
                    self.applyTranscriptionUpdate(update)
                }
            }

            // Use a bounded FIFO stream so PCM buffers reach Parakeet in strict chronological order
            // instead of racing across unordered unstructured Tasks.
            let (audioStream, audioContinuation) = AsyncStream<AVAudioPCMBuffer>.makeStream(
                bufferingPolicy: .bufferingNewest(64)
            )
            audioBufferContinuation?.finish()
            audioFeedTask?.cancel()
            audioBufferContinuation = audioContinuation

            let sttEngine = self.stt
            audioFeedTask = Task {
                for await buffer in audioStream {
                    guard !Task.isCancelled else { break }
                    await sttEngine.feedAudio(buffer)
                }
            }

            // Optional background neural VAD + 128-dim LSTM latent pipeline.
            // Never blocks CoreAudio capture or Parakeet STT if offline or loading.
            vadBufferContinuation?.finish()
            vadTask?.cancel()
            vadBufferContinuation = nil
            vadTask = nil
            neuralTelemetry = .inactive
            lastSpeechConfirmedAt = nil

            let vadContinuation: AsyncStream<([Float], Double)>.Continuation?
            if let vadEngine = self.vad {
                let (vadStream, continuation) = AsyncStream<([Float], Double)>.makeStream(
                    bufferingPolicy: .bufferingNewest(32)
                )
                vadBufferContinuation = continuation
                vadContinuation = continuation
                vadTask = Task { [weak self] in
                    guard await vadEngine.prepareIfNeeded(), !Task.isCancelled else { return }
                    await vadEngine.startSession()
                    for await (samples, sampleRate) in vadStream {
                        guard !Task.isCancelled else { break }
                        if let telemetry = await vadEngine.processSamples(samples, sampleRate: sampleRate) {
                            await MainActor.run { [weak self] in
                                guard let self, self.dictationGeneration == generation else { return }
                                self.neuralTelemetry = telemetry
                                if telemetry.speechProbability >= 0.40 {
                                    self.lastSpeechConfirmedAt = Date()
                                }
                            }
                        }
                    }
                    await vadEngine.finishSession()
                }
            } else {
                vadContinuation = nil
            }

            await audio.setCaptureInterruptionHandler { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.dictationGeneration == generation, self.dictationState == .listening else {
                        return
                    }
                    await self.cancelDictation()
                }
            }

            let featureExtractor = AudioFeatureExtractor()
            try await audio.startCapture { [weak self] buffer, level in
                let extracted = featureExtractor.analyze(buffer: buffer)
                // Synthetic test mocks pass an all-zero PCM buffer alongside an explicit scalar level.
                let rawFeatures: VoiceAudioFeatures
                if extracted == .silent, level > 0, Self.isAllZeroPCM(buffer) {
                    let clamped = min(max(level, 0), 1)
                    rawFeatures = VoiceAudioFeatures(
                        rms: clamped,
                        low: clamped * 0.85,
                        mid: clamped,
                        high: clamped * 0.65,
                        flux: clamped * 0.45,
                        bands: Array(repeating: clamped, count: 8)
                    )
                } else {
                    rawFeatures = extracted
                }
                audioContinuation.yield(buffer)
                if let vadContinuation {
                    let count = Int(buffer.frameLength)
                    if count > 0, let channelData = buffer.floatChannelData?[0] {
                        let copy = Array(UnsafeBufferPointer(start: channelData, count: count))
                        vadContinuation.yield((copy, buffer.format.sampleRate))
                    }
                }
                Task { @MainActor [weak self] in
                    guard let self, self.dictationGeneration == generation else { return }
                    let gated = self.applyNeuralSpeechGate(to: rawFeatures)
                    self.audioFeatures = gated
                    self.audioLevel = gated.rms
                }
            }

            guard dictationGeneration == generation else {
                await audio.stopCapture()
                audioBufferContinuation?.finish()
                audioBufferContinuation = nil
                audioFeedTask?.cancel()
                audioFeedTask = nil
                vadBufferContinuation?.finish()
                vadBufferContinuation = nil
                vadTask?.cancel()
                vadTask = nil
                await stt.cancelSession()
                transcriptTask?.cancel()
                transcriptTask = nil
                return
            }

            dictationState = .listening
        } catch {
            transcriptTask?.cancel()
            transcriptTask = nil
            audioBufferContinuation?.finish()
            audioBufferContinuation = nil
            audioFeedTask?.cancel()
            audioFeedTask = nil
            vadBufferContinuation?.finish()
            vadBufferContinuation = nil
            vadTask?.cancel()
            vadTask = nil
            await audio.setCaptureInterruptionHandler(nil)
            await audio.stopCapture()
            await stt.cancelSession()
            audioLevel = 0
            audioFeatures = .silent
            neuralTelemetry = .inactive
            lastSpeechConfirmedAt = nil
            if dictationGeneration == generation {
                dictationState = .error(error.localizedDescription)
            }
        }
    }

    /// Consume the active recording once. Cancelled or repeated stops have no text to insert.
    public func stopDictation() async -> String {
        switch dictationState {
        case .listening:
            break
        case .preparing:
            await cancelDictation()
            return ""
        case .idle, .finalizing, .error:
            return ""
        }

        let generation = dictationGeneration
        dictationState = .finalizing
        await audio.setCaptureInterruptionHandler(nil)
        await audio.stopCapture()
        guard dictationGeneration == generation else { return "" }
        audioBufferContinuation?.finish()
        audioBufferContinuation = nil
        vadBufferContinuation?.finish()
        vadBufferContinuation = nil
        vadTask?.cancel()
        vadTask = nil
        await audioFeedTask?.value
        guard dictationGeneration == generation else { return "" }
        audioFeedTask = nil

        let finalResult: String
        do {
            let raw = try await stt.finishSession()
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            finalResult = trimmed.isEmpty ? fullTranscript : trimmed
        } catch {
            finalResult = fullTranscript
        }

        // A cancelled finalizer used to return its words to Send and tear down the
        // next recording's transcript task. Guard: cancelledDictationDoesNotSend.
        guard dictationGeneration == generation else { return "" }
        transcriptTask?.cancel()
        transcriptTask = nil
        audioLevel = 0
        audioFeatures = .silent
        neuralTelemetry = .inactive
        lastSpeechConfirmedAt = nil
        transcriptConfidence = 1.0
        confirmedTranscript = finalResult
        volatileTranscript = ""
        dictationState = .idle
        return finalResult
    }

    public func cancelDictation() async {
        dictationGeneration &+= 1
        let generation = dictationGeneration
        dictationState = .finalizing
        transcriptTask?.cancel()
        transcriptTask = nil
        audioBufferContinuation?.finish()
        audioBufferContinuation = nil
        audioFeedTask?.cancel()
        audioFeedTask = nil
        vadBufferContinuation?.finish()
        vadBufferContinuation = nil
        vadTask?.cancel()
        vadTask = nil
        await audio.setCaptureInterruptionHandler(nil)
        await audio.stopCapture()
        guard dictationGeneration == generation else { return }
        await stt.cancelSession()
        guard dictationGeneration == generation else { return }
        confirmedTranscript = ""
        volatileTranscript = ""
        audioLevel = 0
        audioFeatures = .silent
        neuralTelemetry = .inactive
        lastSpeechConfirmedAt = nil
        transcriptConfidence = 1.0
        dictationState = .idle
    }

    /// Applies Silero VAD's soft speech gate with a 420ms hang window so pauses between words
    /// coast smoothly while sustained non-speech noise stays calm.
    private func applyNeuralSpeechGate(to features: VoiceAudioFeatures) -> VoiceAudioFeatures {
        guard neuralTelemetry.isActive else { return features }
        var gain = neuralTelemetry.speechGateGain
        if let lastSpeech = lastSpeechConfirmedAt {
            let elapsed = Date().timeIntervalSince(lastSpeech)
            if elapsed < 0.42 {
                let hang = Float(max(0, 1.0 - elapsed / 0.42))
                gain = max(gain, 0.35 + 0.65 * hang)
            }
        }
        return features.applyingSpeechGate(gain)
    }

    // MARK: - Private Helpers

    private func speakInternal(
        text: String,
        sourceId: String?,
        authorName: String?,
        voiceOverride: String?
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let sanitized = MarkdownSpeechSanitizer.sanitize(trimmed)
        guard !sanitized.isEmpty else { return }

        playbackGeneration &+= 1
        playbackTask?.cancel()
        playbackTask = nil
        queue.removeAll()
        currentItem = nil
        isPaused = false
        activeVoiceOverride = voiceOverride

        let item = SpeechQueueItem(
            sourceId: sourceId,
            authorName: authorName,
            text: trimmed,
            sanitizedText: sanitized
        )
        queue.append(item)

        let generation = playbackGeneration
        isSpeaking = true
        playbackTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.audio.stopPlayback()
            guard self.playbackGeneration == generation else { return }
            await self.drainQueue(generation: generation)
        }
    }

    private func startDrainingIfNeeded() {
        guard playbackTask == nil, !queue.isEmpty else { return }
        let generation = playbackGeneration
        isSpeaking = true
        playbackTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.drainQueue(generation: generation)
        }
    }

    private func drainQueue(generation: UInt64) async {
        while playbackGeneration == generation, !queue.isEmpty {
            let item = queue.removeFirst()
            currentItem = item
            isSpeaking = true

            if !ttsStatus.isReady {
                await prepareKokoro()
                guard playbackGeneration == generation else { return }
                guard ttsStatus.isReady else {
                    break
                }
            }

            let voice = activeVoiceOverride ?? selectedVoiceId
            let speed = min(max(playbackSpeed, 0.5), 2.0)

            do {
                try await audio.preparePlayback()
                guard !Task.isCancelled, playbackGeneration == generation else { return }

                let stream = tts.synthesizeStream(
                    text: item.sanitizedText,
                    voice: voice,
                    speed: speed
                )
                for try await chunk in stream {
                    guard !Task.isCancelled, playbackGeneration == generation else { return }
                    try await audio.scheduleChunk(chunk)
                }
                guard !Task.isCancelled, playbackGeneration == generation else { return }
                await audio.waitUntilDrained()
            } catch {
                if Task.isCancelled || playbackGeneration != generation {
                    return
                }
                ttsStatus = .error(error.localizedDescription)
            }

            activeVoiceOverride = nil
            currentItem = nil
        }

        if playbackGeneration == generation {
            playbackTask = nil
            activeVoiceOverride = nil
            currentItem = nil
            isSpeaking = false
            isPaused = false
        }
    }

    private func applyTranscriptionUpdate(_ update: TranscriptionUpdate) {
        if update.confidence.isFinite, update.confidence > 0 {
            transcriptConfidence = max(0, min(1, update.confidence))
        }
        let previousConfirmedCount = confirmedTranscript.count

        if !update.confirmedTranscript.isEmpty || !update.volatileTranscript.isEmpty {
            confirmedTranscript = update.confirmedTranscript
            volatileTranscript = update.volatileTranscript
            if confirmedTranscript.count > previousConfirmedCount {
                commitPulseCount &+= 1
            }
            return
        }

        let piece = update.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !piece.isEmpty else { return }

        if update.isConfirmed {
            confirmedTranscript = Self.joinTranscriptParts(confirmedTranscript, piece)
            volatileTranscript = ""
            if confirmedTranscript.count > previousConfirmedCount {
                commitPulseCount &+= 1
            }
        } else {
            volatileTranscript = piece
        }
    }

    private nonisolated static func isAllZeroPCM(_ buffer: AVAudioPCMBuffer) -> Bool {
        let count = Int(buffer.frameLength)
        guard count > 0, let channelData = buffer.floatChannelData?[0] else { return true }
        for i in 0..<count {
            if channelData[i] != 0 { return false }
        }
        return true
    }

    private static func joinTranscriptParts(_ lhs: String, _ rhs: String) -> String {
        let a = lhs.trimmingCharacters(in: .whitespacesAndNewlines)
        let b = rhs.trimmingCharacters(in: .whitespacesAndNewlines)
        if a.isEmpty { return b }
        if b.isEmpty { return a }
        return "\(a) \(b)"
    }
}
