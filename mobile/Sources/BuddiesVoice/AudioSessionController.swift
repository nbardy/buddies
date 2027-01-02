@preconcurrency import AVFoundation
import Accelerate
import Foundation

/// Errors raised during audio playback or microphone capture setup.
public enum AudioSessionError: Error, LocalizedError, Sendable, Equatable {
    case invalidFormat(sampleRate: Int)
    case bufferAllocationFailed
    case audioEngineStartFailed(String)
    case microphonePermissionDenied
    case inputUnavailable
    case sessionConfigurationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidFormat(let sampleRate):
            return "Invalid audio sample rate: \(sampleRate) Hz."
        case .bufferAllocationFailed:
            return "Failed to allocate audio buffer."
        case .audioEngineStartFailed(let reason):
            return "Audio engine failed to start: \(reason)"
        case .microphonePermissionDenied:
            return "Microphone permission was denied."
        case .inputUnavailable:
            return "No audio input device is available."
        case .sessionConfigurationFailed(let reason):
            return "Audio session configuration failed: \(reason)"
        }
    }
}

/// Playback control boundary for streaming PCM speech audio.
public protocol AudioPlaybackControlling: Sendable {
    func preparePlayback() async throws
    func scheduleChunk(_ chunk: AudioPCMChunk) async throws
    func waitUntilDrained() async
    func pausePlayback() async
    func resumePlayback() async
    func stopPlayback() async
}

/// Microphone capture control boundary for live dictation.
public protocol AudioCaptureControlling: Sendable {
    func requestMicrophonePermission() async -> Bool
    func startCapture(onBuffer: @escaping @Sendable (AVAudioPCMBuffer, Float) -> Void) async throws
    func stopCapture() async
    func setCaptureInterruptionHandler(_ handler: (@Sendable () -> Void)?) async
}

public extension AudioCaptureControlling {
    func setCaptureInterruptionHandler(_ handler: (@Sendable () -> Void)?) async {}
}

/// Cross-platform `AVAudioEngine` controller for Kokoro PCM playback and microphone capture.
public actor AudioSessionController: AudioPlaybackControlling, AudioCaptureControlling {
    private static let defaultPlaybackSampleRate = 24_000
    private static let tapBufferSize: AVAudioFrameCount = 1_024

    private let playbackEngine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private var isPlayerAttached = false
    private var currentPlaybackSampleRate: Int?
    private var pendingBufferCount = 0
    private var playbackGeneration: UInt64 = 0
    private var isPlaybackPaused = false
    private var pausedByInterruption = false
    private var drainWaiters: [CheckedContinuation<Void, Never>] = []

    private let captureEngine = AVAudioEngine()
    private var isCapturing = false
    private var onCaptureInterrupted: (@Sendable () -> Void)?

    public func setCaptureInterruptionHandler(_ handler: (@Sendable () -> Void)?) {
        onCaptureInterrupted = handler
    }

    #if os(iOS)
    private var interruptionObserver: InterruptionObserverToken?
    #endif

    public init() {}

    // MARK: - AudioPlaybackControlling

    public func preparePlayback() async throws {
        #if os(iOS)
        try configurePlaybackSession()
        installInterruptionObserverIfNeeded()
        #endif

        let sampleRate = currentPlaybackSampleRate ?? Self.defaultPlaybackSampleRate
        try ensurePlaybackGraph(sampleRate: sampleRate)
        try startPlaybackEngineIfNeeded()

        if !isPlaybackPaused && !playerNode.isPlaying {
            playerNode.play()
        }
    }

    public func scheduleChunk(_ chunk: AudioPCMChunk) async throws {
        guard !chunk.samples.isEmpty else { return }
        guard chunk.sampleRate > 0 else {
            throw AudioSessionError.invalidFormat(sampleRate: chunk.sampleRate)
        }

        #if os(iOS)
        try configurePlaybackSession()
        installInterruptionObserverIfNeeded()
        #endif

        try ensurePlaybackGraph(sampleRate: chunk.sampleRate)
        guard let format = Self.makeMonoFloatFormat(sampleRate: chunk.sampleRate) else {
            throw AudioSessionError.invalidFormat(sampleRate: chunk.sampleRate)
        }

        let frameCount = AVAudioFrameCount(chunk.samples.count)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount),
              let destination = buffer.floatChannelData?[0] else {
            throw AudioSessionError.bufferAllocationFailed
        }
        buffer.frameLength = frameCount
        chunk.samples.withUnsafeBufferPointer { source in
            guard let baseAddress = source.baseAddress else { return }
            destination.update(from: baseAddress, count: chunk.samples.count)
        }

        try startPlaybackEngineIfNeeded()

        pendingBufferCount += 1
        let generation = playbackGeneration
        playerNode.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            guard let controller = self else { return }
            Task {
                await controller.handleBufferCompleted(generation: generation)
            }
        }

        if !isPlaybackPaused && !playerNode.isPlaying {
            playerNode.play()
        }
    }

    public func waitUntilDrained() async {
        guard pendingBufferCount > 0 else { return }
        await withCheckedContinuation { continuation in
            drainWaiters.append(continuation)
        }
    }

    public func pausePlayback() async {
        isPlaybackPaused = true
        pausedByInterruption = false
        playerNode.pause()
    }

    public func resumePlayback() async {
        isPlaybackPaused = false
        pausedByInterruption = false
        do {
            #if os(iOS)
            try configurePlaybackSession()
            #endif
            try startPlaybackEngineIfNeeded()
            if !playerNode.isPlaying {
                playerNode.play()
            }
        } catch {
            // Leave paused state clear so subsequent schedule calls can recover cleanly.
        }
    }

    public func stopPlayback() async {
        playbackGeneration &+= 1
        isPlaybackPaused = false
        pausedByInterruption = false
        if isPlayerAttached {
            playerNode.stop()
            playerNode.reset()
        }
        pendingBufferCount = 0
        resumeAllDrainWaiters()
    }

    // MARK: - AudioCaptureControlling

    public func requestMicrophonePermission() async -> Bool {
        #if os(iOS)
        return await AVAudioApplication.requestRecordPermission()
        #else
        return await AVCaptureDevice.requestAccess(for: .audio)
        #endif
    }

    public func startCapture(onBuffer: @escaping @Sendable (AVAudioPCMBuffer, Float) -> Void) async throws {
        if isCapturing {
            await stopCapture()
        }

        let granted = await requestMicrophonePermission()
        guard granted else {
            throw AudioSessionError.microphonePermissionDenied
        }

        #if os(iOS)
        try configureCaptureSession()
        installInterruptionObserverIfNeeded()
        #endif

        let inputNode = captureEngine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw AudioSessionError.inputUnavailable
        }

        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: Self.tapBufferSize, format: inputFormat) { buffer, _ in
            let level = Self.computeNormalizedRMS(buffer: buffer)
            onBuffer(buffer, level)
        }

        captureEngine.prepare()
        do {
            try captureEngine.start()
            isCapturing = true
        } catch {
            inputNode.removeTap(onBus: 0)
            throw AudioSessionError.audioEngineStartFailed(error.localizedDescription)
        }
    }

    public func stopCapture() async {
        guard isCapturing else { return }
        captureEngine.inputNode.removeTap(onBus: 0)
        captureEngine.stop()
        isCapturing = false
    }

    // MARK: - Private Playback Helpers

    private static func makeMonoFloatFormat(sampleRate: Int) -> AVAudioFormat? {
        AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(sampleRate),
            channels: 1,
            interleaved: false
        )
    }

    private func ensurePlaybackGraph(sampleRate: Int) throws {
        guard let format = Self.makeMonoFloatFormat(sampleRate: sampleRate) else {
            throw AudioSessionError.invalidFormat(sampleRate: sampleRate)
        }

        if !isPlayerAttached {
            playbackEngine.attach(playerNode)
            playbackEngine.connect(playerNode, to: playbackEngine.mainMixerNode, format: format)
            isPlayerAttached = true
            currentPlaybackSampleRate = sampleRate
            return
        }

        if currentPlaybackSampleRate != sampleRate {
            playbackGeneration &+= 1
            playerNode.stop()
            playerNode.reset()
            pendingBufferCount = 0
            resumeAllDrainWaiters()

            playbackEngine.disconnectNodeOutput(playerNode)
            playbackEngine.connect(playerNode, to: playbackEngine.mainMixerNode, format: format)
            currentPlaybackSampleRate = sampleRate
        }
    }

    private func startPlaybackEngineIfNeeded() throws {
        guard !playbackEngine.isRunning else { return }
        playbackEngine.prepare()
        do {
            try playbackEngine.start()
        } catch {
            throw AudioSessionError.audioEngineStartFailed(error.localizedDescription)
        }
    }

    private func handleBufferCompleted(generation: UInt64) {
        guard generation == playbackGeneration else { return }
        pendingBufferCount = max(0, pendingBufferCount - 1)
        if pendingBufferCount == 0 {
            resumeAllDrainWaiters()
        }
    }

    private func resumeAllDrainWaiters() {
        guard !drainWaiters.isEmpty else { return }
        let waiters = drainWaiters
        drainWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    // MARK: - Private Audio Level

    private static func computeNormalizedRMS(buffer: AVAudioPCMBuffer) -> Float {
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0, let channelData = buffer.floatChannelData?[0] else {
            return 0.0
        }

        var rms: Float = 0.0
        vDSP_rmsqv(channelData, 1, &rms, vDSP_Length(frameLength))

        guard rms.isFinite, rms > 1e-5 else {
            return 0.0
        }

        // Map roughly -50 dBFS (silence floor) ... -3 dBFS (loud speech) to 0...1.
        let decibels = 20.0 * log10(rms)
        let normalized = (decibels + 50.0) / 47.0
        return max(0.0, min(1.0, normalized))
    }

    // MARK: - iOS AVAudioSession & Interruption Handling

    #if os(iOS)
    private func configurePlaybackSession() throws {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .spokenAudio, options: [])
            try session.setActive(true)
        } catch {
            throw AudioSessionError.sessionConfigurationFailed(error.localizedDescription)
        }
    }

    private func configureCaptureSession() throws {
        let session = AVAudioSession.sharedInstance()
        #if compiler(>=6.2)
        let options: AVAudioSession.CategoryOptions = [.defaultToSpeaker, .allowBluetoothHFP]
        #else
        let options: AVAudioSession.CategoryOptions = [.defaultToSpeaker, .allowBluetooth]
        #endif

        do {
            try session.setCategory(.playAndRecord, mode: .measurement, options: options)
            try session.setActive(true)
        } catch {
            throw AudioSessionError.sessionConfigurationFailed(error.localizedDescription)
        }
    }

    private func installInterruptionObserverIfNeeded() {
        guard interruptionObserver == nil else { return }
        let token = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { [weak self] notification in
            let userInfo = notification.userInfo
            let rawType = (userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue
            let rawOptions = (userInfo?[AVAudioSessionInterruptionOptionKey] as? NSNumber)?.uintValue ?? 0
            Task {
                await self?.handleInterruption(rawType: rawType, rawOptions: rawOptions)
            }
        }
        interruptionObserver = InterruptionObserverToken(token)
    }

    private func handleInterruption(rawType: UInt?, rawOptions: UInt) async {
        guard let rawType, let type = AVAudioSession.InterruptionType(rawValue: rawType) else {
            return
        }

        switch type {
        case .began:
            if isPlayerAttached && playerNode.isPlaying {
                pausedByInterruption = true
                isPlaybackPaused = true
                playerNode.pause()
            }
            if isCapturing {
                let handler = onCaptureInterrupted
                await stopCapture()
                handler?()
            }
        case .ended:
            let options = AVAudioSession.InterruptionOptions(rawValue: rawOptions)
            if pausedByInterruption && options.contains(.shouldResume) {
                await resumePlayback()
            }
        @unknown default:
            break
        }
    }
    #endif
}

#if os(iOS)
private final class InterruptionObserverToken: @unchecked Sendable {
    private let token: NSObjectProtocol

    init(_ token: NSObjectProtocol) {
        self.token = token
    }

    deinit {
        NotificationCenter.default.removeObserver(token)
    }
}
#endif
