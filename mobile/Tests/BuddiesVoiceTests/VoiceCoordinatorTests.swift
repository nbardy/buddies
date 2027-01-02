@preconcurrency import AVFoundation
import BuddiesVoice
import Foundation
import Testing

// MARK: - Deterministic Offline Mocks

private actor MockTTSEngine: TTSSynthesizing {
    struct SynthesisRequest: Sendable, Equatable {
        let text: String
        let voice: String
        let speed: Float
    }

    private var currentStatus: VoiceEngineStatus = .unloaded
    private(set) var prepareCalls: [String] = []
    private(set) var requests: [SynthesisRequest] = []
    private(set) var unloadCount = 0

    private var chunkFactory: @Sendable (String) -> [AudioPCMChunk]
    private var holdFirstChunkGate: CheckedContinuation<Void, Never>?
    private var shouldHoldNextStream = false
    private var streamStartedWaiters: [CheckedContinuation<Void, Never>] = []

    init(chunks: [AudioPCMChunk] = [AudioPCMChunk(samples: [0.1, 0.2, 0.3], sampleRate: 24_000)]) {
        self.chunkFactory = { _ in chunks }
    }

    func setChunkFactory(_ factory: @escaping @Sendable (String) -> [AudioPCMChunk]) {
        self.chunkFactory = factory
    }

    func setHoldNextStream(_ hold: Bool) {
        self.shouldHoldNextStream = hold
    }

    func waitForStreamStart() async {
        if !requests.isEmpty { return }
        await withCheckedContinuation { continuation in
            streamStartedWaiters.append(continuation)
        }
    }

    func releaseHeldStream() {
        shouldHoldNextStream = false
        holdFirstChunkGate?.resume()
        holdFirstChunkGate = nil
    }

    func status() async -> VoiceEngineStatus {
        currentStatus
    }

    func prepare(defaultVoice: String) async throws {
        prepareCalls.append(defaultVoice)
        currentStatus = .ready
    }

    nonisolated func synthesizeStream(
        text: String,
        voice: String,
        speed: Float
    ) -> AsyncThrowingStream<AudioPCMChunk, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                let chunks = await self.recordAndGetChunks(text: text, voice: voice, speed: speed)
                let hold = await self.consumeHoldFlag()
                if hold {
                    await self.awaitReleaseGate()
                }
                for chunk in chunks {
                    if Task.isCancelled { break }
                    continuation.yield(chunk)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    func unload() async {
        unloadCount += 1
        currentStatus = .unloaded
    }

    private func recordAndGetChunks(text: String, voice: String, speed: Float) -> [AudioPCMChunk] {
        requests.append(SynthesisRequest(text: text, voice: voice, speed: speed))
        let waiters = streamStartedWaiters
        streamStartedWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
        return chunkFactory(text)
    }

    private func consumeHoldFlag() -> Bool {
        let value = shouldHoldNextStream
        shouldHoldNextStream = false
        return value
    }

    private func awaitReleaseGate() async {
        await withCheckedContinuation { continuation in
            holdFirstChunkGate = continuation
        }
    }
}

private actor MockSTTEngine: STTTranscribing {
    private var currentStatus: VoiceEngineStatus = .unloaded
    private(set) var prepareCalls: [ParakeetModelChoice] = []
    private(set) var startSessionCount = 0
    private(set) var finishSessionCount = 0
    private(set) var cancelSessionCount = 0
    private(set) var fedBufferCount = 0

    private var activeContinuation: AsyncStream<TranscriptionUpdate>.Continuation?
    private var finishResult: String = ""

    func setFinishResult(_ text: String) {
        self.finishResult = text
    }

    func emit(_ update: TranscriptionUpdate) {
        activeContinuation?.yield(update)
    }

    func status() async -> VoiceEngineStatus {
        currentStatus
    }

    private var prepareGate: CheckedContinuation<Void, Never>?
    private var holdsPrepare = false

    func setHoldsPrepare(_ hold: Bool) {
        holdsPrepare = hold
    }

    func releasePrepare() {
        holdsPrepare = false
        prepareGate?.resume()
        prepareGate = nil
    }

    func prepare(version: ParakeetModelChoice, onProgress: (@Sendable (Double) -> Void)?) async throws {
        prepareCalls.append(version)
        if holdsPrepare {
            await withCheckedContinuation { prepareGate = $0 }
        }
        onProgress?(0.5)
        onProgress?(1.0)
        currentStatus = .ready
    }

    func startSession() async throws -> AsyncStream<TranscriptionUpdate> {
        startSessionCount += 1
        let (stream, continuation) = AsyncStream<TranscriptionUpdate>.makeStream()
        activeContinuation = continuation
        return stream
    }

    nonisolated func feedAudio(_ buffer: AVAudioPCMBuffer) async {
        await recordFedBuffer()
    }

    private func recordFedBuffer() {
        fedBufferCount += 1
    }

    func finishSession() async throws -> String {
        finishSessionCount += 1
        activeContinuation?.finish()
        activeContinuation = nil
        return finishResult
    }

    func cancelSession() async {
        cancelSessionCount += 1
        activeContinuation?.finish()
        activeContinuation = nil
    }

    func unload() async {
        await cancelSession()
        currentStatus = .unloaded
    }
}

private actor MockAudioController: AudioPlaybackControlling, AudioCaptureControlling {
    var micPermissionGranted = true

    private(set) var preparePlaybackCount = 0
    private(set) var scheduledChunks: [AudioPCMChunk] = []
    private(set) var waitUntilDrainedCount = 0
    private(set) var pauseCount = 0
    private(set) var resumeCount = 0
    private(set) var stopPlaybackCount = 0
    private(set) var startCaptureCount = 0
    private(set) var stopCaptureCount = 0
    private(set) var requestPermissionCount = 0

    private var captureCallback: (@Sendable (AVAudioPCMBuffer, Float) -> Void)?
    private var drainHoldEnabled = false
    private var drainWaiter: CheckedContinuation<Void, Never>?

    func setMicPermissionGranted(_ granted: Bool) {
        micPermissionGranted = granted
    }

    func setDrainHoldEnabled(_ enabled: Bool) {
        drainHoldEnabled = enabled
    }

    func releaseDrain() {
        drainHoldEnabled = false
        drainWaiter?.resume()
        drainWaiter = nil
    }

    func simulateCapturedLevel(_ level: Float) {
        guard let callback = captureCallback,
              let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 64) else {
            return
        }
        buffer.frameLength = 64
        callback(buffer, level)
    }

    func preparePlayback() async throws {
        preparePlaybackCount += 1
    }

    func scheduleChunk(_ chunk: AudioPCMChunk) async throws {
        scheduledChunks.append(chunk)
    }

    func waitUntilDrained() async {
        waitUntilDrainedCount += 1
        guard drainHoldEnabled else { return }
        await withCheckedContinuation { continuation in
            drainWaiter = continuation
        }
    }

    func pausePlayback() async {
        pauseCount += 1
    }

    func resumePlayback() async {
        resumeCount += 1
    }

    func stopPlayback() async {
        stopPlaybackCount += 1
        drainWaiter?.resume()
        drainWaiter = nil
    }

    func requestMicrophonePermission() async -> Bool {
        requestPermissionCount += 1
        return micPermissionGranted
    }

    func startCapture(onBuffer: @escaping @Sendable (AVAudioPCMBuffer, Float) -> Void) async throws {
        startCaptureCount += 1
        captureCallback = onBuffer
    }

    func stopCapture() async {
        stopCaptureCount += 1
        captureCallback = nil
    }
}

// MARK: - Helpers

@MainActor
private func waitUntil(
    timeout: Duration = .seconds(2),
    condition: @escaping @MainActor () -> Bool
) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while clock.now < deadline {
        if condition() {
            return true
        }
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(5))
    }
    return condition()
}

private func waitUntilAsync(
    timeout: Duration = .seconds(2),
    condition: @Sendable () async -> Bool
) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while clock.now < deadline {
        if await condition() {
            return true
        }
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(5))
    }
    return await condition()
}

// MARK: - Tests

@MainActor
@Suite("VoiceCoordinator")
struct VoiceCoordinatorTests {
    @Test("dictation warm-up loads once per build, skips a missing model, and a mic tap joins it")
    func warmUpOncePerBuildAndJoinsDictation() async {
        let stt = MockSTTEngine()
        let coordinator = VoiceCoordinator(tts: MockTTSEngine(), stt: stt, audio: MockAudioController())
        let defaults = UserDefaults(suiteName: "warm-\(UUID().uuidString)")!

        await coordinator.warmDictationAfterInstall(build: "7", defaults: defaults, isModelOnDisk: { _ in false })
        #expect(await stt.prepareCalls.isEmpty)

        // A mic tap during the warm-up waits for it instead of loading the model a second time.
        await stt.setHoldsPrepare(true)
        let warm = Task { await coordinator.warmDictationAfterInstall(build: "7", defaults: defaults, isModelOnDisk: { _ in true }) }
        #expect(await waitUntilAsync { await stt.prepareCalls.count == 1 })
        let tap = Task { await coordinator.prepareParakeet() }
        await stt.releasePrepare()
        await warm.value
        await tap.value
        #expect(await stt.prepareCalls == [.fluidSpeechPro])
        #expect(coordinator.sttStatus == .ready)

        // The same build on a later launch (a fresh coordinator) does not warm again; a new one does.
        let relaunched = VoiceCoordinator(tts: MockTTSEngine(), stt: stt, audio: MockAudioController())
        await relaunched.warmDictationAfterInstall(build: "7", defaults: defaults, isModelOnDisk: { _ in true })
        #expect(await stt.prepareCalls.count == 1)
        let updated = VoiceCoordinator(tts: MockTTSEngine(), stt: MockSTTEngine(), audio: MockAudioController())
        await updated.warmDictationAfterInstall(build: "8", defaults: defaults, isModelOnDisk: { _ in true })
        #expect(updated.sttStatus == .ready)
    }

    @Test("speak prepares Kokoro, synthesizes sanitized chunks, schedules PCM, and settles cleanly")
    func speakCompletesCleanly() async {
        let chunk1 = AudioPCMChunk(samples: [0.1, 0.2], sampleRate: 24_000)
        let chunk2 = AudioPCMChunk(samples: [0.3, 0.4, 0.5], sampleRate: 24_000)
        let tts = MockTTSEngine(chunks: [chunk1, chunk2])
        let stt = MockSTTEngine()
        let audio = MockAudioController()
        let coordinator = VoiceCoordinator(tts: tts, stt: stt, audio: audio)

        coordinator.speak(text: "Hello **world**!", sourceId: "post-1", authorName: "Atlas")
        #expect(coordinator.isSpeaking)

        let finished = await waitUntil { !coordinator.isSpeaking }
        #expect(finished)
        #expect(coordinator.ttsStatus == .ready)
        #expect(coordinator.currentItem == nil)
        #expect(coordinator.queue.isEmpty)

        let prepares = await tts.prepareCalls
        #expect(prepares == ["af_heart"])

        let requests = await tts.requests
        #expect(requests.count == 1)
        #expect(requests[0].text == "Hello world!")
        #expect(requests[0].voice == "af_heart")
        #expect(requests[0].speed == 1.0)

        let scheduled = await audio.scheduledChunks
        #expect(scheduled == [chunk1, chunk2])
        #expect(await audio.preparePlaybackCount == 1)
        #expect(await audio.waitUntilDrainedCount == 1)
    }

    @Test("enqueue plays multiple items sequentially and skipCurrent advances to the next item")
    func enqueueAndSkipCurrent() async {
        let tts = MockTTSEngine(chunks: [AudioPCMChunk(samples: [0.25], sampleRate: 24_000)])
        let stt = MockSTTEngine()
        let audio = MockAudioController()
        await audio.setDrainHoldEnabled(true)

        let coordinator = VoiceCoordinator(tts: tts, stt: stt, audio: audio)
        coordinator.enqueue(text: "First utterance", sourceId: "1")
        coordinator.enqueue(text: "Second utterance", sourceId: "2")

        // currentItem is set before synthesis starts. Skipping there could cancel the first
        // request entirely. Wait until its audio reaches the held drain in enqueueAndSkipCurrent.
        let firstStarted = await waitUntilAsync { await audio.waitUntilDrainedCount == 1 }
        #expect(firstStarted)
        #expect(coordinator.currentItem?.sourceId == "1")
        #expect(coordinator.isSpeaking)
        #expect(coordinator.queue.count == 1)

        // Allow the second item to drain immediately once skipped.
        await audio.setDrainHoldEnabled(false)
        coordinator.skipCurrent()

        let finished = await waitUntil { !coordinator.isSpeaking }
        #expect(finished)
        #expect(coordinator.currentItem == nil)
        #expect(coordinator.queue.isEmpty)

        let requests = await tts.requests
        #expect(requests.map(\.text) == ["First utterance", "Second utterance"])
        #expect(await audio.stopPlaybackCount >= 1)
    }

    @Test("togglePause pauses and resumes active audio playback cleanly")
    func togglePausePlayback() async {
        let tts = MockTTSEngine()
        let stt = MockSTTEngine()
        let audio = MockAudioController()
        await audio.setDrainHoldEnabled(true)

        let coordinator = VoiceCoordinator(tts: tts, stt: stt, audio: audio)
        coordinator.speak(text: "Long message", sourceId: "m1")

        let started = await waitUntil { coordinator.currentItem?.sourceId == "m1" }
        #expect(started)

        coordinator.togglePause()
        #expect(coordinator.isPaused)
        let paused = await waitUntilAsync { await audio.pauseCount == 1 }
        #expect(paused)

        coordinator.togglePause()
        #expect(!coordinator.isPaused)
        let resumed = await waitUntilAsync { await audio.resumeCount == 1 }
        #expect(resumed)

        await audio.releaseDrain()
        let finished = await waitUntil { !coordinator.isSpeaking }
        #expect(finished)
    }

    @Test("previewVoice synthesizes with override voice without mutating selectedVoiceId")
    func previewVoiceDoesNotMutateSelectedVoice() async {
        let tts = MockTTSEngine()
        let stt = MockSTTEngine()
        let audio = MockAudioController()
        let coordinator = VoiceCoordinator(tts: tts, stt: stt, audio: audio)
        coordinator.selectedVoiceId = "af_heart"

        coordinator.previewVoice("bf_emma")

        let finished = await waitUntil { !coordinator.isSpeaking }
        #expect(finished)
        #expect(coordinator.selectedVoiceId == "af_heart")

        let requests = await tts.requests
        #expect(requests.count == 1)
        #expect(requests[0].voice == "bf_emma")
    }

    @Test("startDictation pauses active Kokoro playback, streams updates, and stopDictation returns final text")
    func dictationArbitratesStreamsAndStops() async {
        let tts = MockTTSEngine()
        let stt = MockSTTEngine()
        let audio = MockAudioController()
        await audio.setDrainHoldEnabled(true)
        await stt.setFinishResult("Hello from Parakeet.")

        let coordinator = VoiceCoordinator(tts: tts, stt: stt, audio: audio)
        coordinator.speak(text: "Playing now", sourceId: "p1")

        let speaking = await waitUntil { coordinator.currentItem?.sourceId == "p1" }
        #expect(speaking)
        #expect(!coordinator.isPaused)

        await coordinator.startDictation()
        #expect(coordinator.isPaused)
        #expect(await audio.pauseCount == 1)
        #expect(coordinator.dictationState == .listening)
        #expect(coordinator.sttStatus == .ready)

        await stt.emit(TranscriptionUpdate(text: "hel", isConfirmed: false, confidence: 0.7))
        let volatileArrived = await waitUntil { coordinator.volatileTranscript == "hel" }
        #expect(volatileArrived)
        #expect(coordinator.fullTranscript == "hel")

        await stt.emit(TranscriptionUpdate(text: "Hello", isConfirmed: true, confidence: 0.95))
        let confirmedArrived = await waitUntil { coordinator.confirmedTranscript == "Hello" }
        #expect(confirmedArrived)
        #expect(coordinator.volatileTranscript == "")
        #expect(coordinator.fullTranscript == "Hello")

        await stt.emit(
            TranscriptionUpdate(
                text: "Hello from",
                isConfirmed: false,
                confidence: 0.9,
                confirmedTranscript: "Hello from",
                volatileTranscript: "Para"
            )
        )
        let seamArrived = await waitUntil { coordinator.fullTranscript == "Hello from Para" }
        #expect(seamArrived)

        let finalResult = await coordinator.stopDictation()
        #expect(finalResult == "Hello from Parakeet.")
        #expect(coordinator.confirmedTranscript == "Hello from Parakeet.")
        #expect(coordinator.volatileTranscript == "")
        #expect(coordinator.audioLevel == 0)
        #expect(coordinator.dictationState == .idle)
        #expect(await audio.stopCaptureCount == 1)
        #expect(await stt.finishSessionCount == 1)

        await audio.releaseDrain()
        coordinator.stopSpeaking()
    }

    @Test("startDictation handles denied microphone permission cleanly")
    func dictationPermissionDenied() async {
        let tts = MockTTSEngine()
        let stt = MockSTTEngine()
        let audio = MockAudioController()
        await audio.setMicPermissionGranted(false)

        let coordinator = VoiceCoordinator(tts: tts, stt: stt, audio: audio)
        await coordinator.startDictation()

        if case .error(let message) = coordinator.dictationState {
            #expect(message.localizedCaseInsensitiveContains("denied"))
        } else {
            Issue.record("Expected .error dictation state when permission is denied, got \(coordinator.dictationState)")
        }
        #expect(await stt.startSessionCount == 0)
        #expect(await audio.startCaptureCount == 0)
    }

    @Test("cancelDictation aborts cleanly and resets transcript, level, and state")
    func cancelDictationResetsState() async {
        let tts = MockTTSEngine()
        let stt = MockSTTEngine()
        let audio = MockAudioController()
        let coordinator = VoiceCoordinator(tts: tts, stt: stt, audio: audio)

        await coordinator.startDictation()
        #expect(coordinator.dictationState == .listening)

        await stt.emit(
            TranscriptionUpdate(
                text: "Testing cancel",
                isConfirmed: true,
                confidence: 0.9,
                confirmedTranscript: "Testing",
                volatileTranscript: "cancel"
            )
        )
        await audio.simulateCapturedLevel(0.75)

        let populated = await waitUntil {
            coordinator.fullTranscript == "Testing cancel" && coordinator.audioLevel > 0.5
        }
        #expect(populated)

        await coordinator.cancelDictation()
        #expect(coordinator.dictationState == .idle)
        #expect(coordinator.confirmedTranscript == "")
        #expect(coordinator.volatileTranscript == "")
        #expect(coordinator.fullTranscript == "")
        #expect(coordinator.audioLevel == 0)
        #expect(coordinator.neuralTelemetry == .inactive)
        #expect(await audio.stopCaptureCount == 1)
        #expect(await stt.cancelSessionCount == 1)
    }

    @Test("Neural VAD telemetry attenuates non-speech noise, opens on speech, and resets on stop")
    func neuralVADGatesNoiseAndPropagatesLatents() async {
        let tts = MockTTSEngine()
        let stt = MockSTTEngine()
        let audio = MockAudioController()
        let vad = MockSpeechVAD()

        let coordinator = VoiceCoordinator(tts: tts, stt: stt, audio: audio, vad: vad)
        await coordinator.startDictation()
        #expect(coordinator.dictationState == .listening)

        // Non-speech noise (typing / clap): low speech probability attenuates energy.
        await vad.setNextTelemetry(
            VoiceNeuralTelemetry(speechProbability: 0.03, latentWarmth: -0.25, latentFlow: 0.15, isActive: true)
        )
        await audio.simulateCapturedLevel(0.80)
        let noiseSettled = await waitUntil {
            coordinator.neuralTelemetry.isActive && coordinator.neuralTelemetry.speechProbability < 0.1
        }
        #expect(noiseSettled)
        await audio.simulateCapturedLevel(0.80)
        let attenuated = await waitUntil { coordinator.audioLevel > 0.05 && coordinator.audioLevel < 0.30 }
        #expect(attenuated)
        #expect(coordinator.neuralTelemetry.latentWarmth < -0.2)

        // Human speech: gate opens back to full energy with live latent coordinates.
        await vad.setNextTelemetry(
            VoiceNeuralTelemetry(speechProbability: 0.94, latentWarmth: 0.42, latentFlow: -0.31, isActive: true)
        )
        await audio.simulateCapturedLevel(0.80)
        let speechSettled = await waitUntil {
            coordinator.neuralTelemetry.speechProbability > 0.9
        }
        #expect(speechSettled)
        await audio.simulateCapturedLevel(0.80)
        let opened = await waitUntil { coordinator.audioLevel > 0.72 }
        #expect(opened)

        _ = await coordinator.stopDictation()
        #expect(coordinator.neuralTelemetry == .inactive)
        #expect(await vad.finishCount >= 1)
    }
}

private actor MockSpeechVAD: SpeechVADDetecting {
    private var nextTelemetry: VoiceNeuralTelemetry?
    private(set) var finishCount = 0

    func setNextTelemetry(_ telemetry: VoiceNeuralTelemetry?) {
        nextTelemetry = telemetry
    }

    func prepareIfNeeded() async -> Bool { true }
    func startSession() async {}
    func processSamples(_ samples: [Float], sampleRate: Double) async -> VoiceNeuralTelemetry? { nextTelemetry }
    func finishSession() async { finishCount += 1 }
}
