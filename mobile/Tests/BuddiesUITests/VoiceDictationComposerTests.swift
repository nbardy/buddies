@preconcurrency import AVFoundation
import BuddiesCore
@testable import BuddiesUI
import BuddiesWire
import BuddiesVoice
import Foundation
import Metal
import Testing

@Suite("Unified Voice Dictation Composer")
struct VoiceDictationComposerTests {
    @Test("One current preview, and only messages still waiting in the queue count")
    @MainActor
    func queueSummary() {
        let now = FlexibleTimestamp(Date())
        let running = QueuedMessage(id: "a", content: "Running", queuedAt: now, status: .sending)
        let first = QueuedMessage(id: "b", content: "First", queuedAt: now, status: .pending)
        let second = QueuedMessage(id: "c", content: "Second", queuedAt: now, status: .pending)
        let queue = ConversationQueue.Summary([running, first, second], sending: "Local preview")
        #expect(queue.current == "Running")
        #expect(queue.pending == [first, second])
        #expect(ConversationQueue.Summary([], sending: "Uploading").current == "Uploading")
        #expect(queue.label == "2 queued")
        #expect(ConversationQueue.Summary([running], sending: nil).label == "Sending…")
        #expect(ConversationQueue.Summary([], sending: nil).label == nil)

        let photo = QueuedMessage(
            id: "d", content: "![Review.png](/uploads/long-internal-path.png)", queuedAt: now, status: .pending
        )
        let long = QueuedMessage(
            id: "e", content: String(repeating: "A lengthy message. ", count: 100), queuedAt: now, status: .pending
        )
        let busy = ConversationQueue.Summary([running, first, second, photo, long], sending: "In flight")
        #expect(busy.label == "4 queued")
        #expect(busy.pending.last?.content == long.content)
        #expect(ChannelFeedHelpers.plainSnippet(from: photo.content) == "Review.png")
    }

    @Test("A failed submission restores dictated text and its photo ahead of newer edits")
    func failedVoiceUpload() {
        let photo = MediaAttachmentUpload(filename: "review.png", mimeType: "image/png", data: Data([1]))
        let newer = MediaAttachmentUpload(filename: "after.png", mimeType: "image/png", data: Data([2]))
        let submitted = ConversationDraft(text: "Dictated", attachments: [photo])
        var draft = ConversationDraft(text: "New draft", attachments: [newer])
        draft.restore(submitted)
        #expect(draft.text == "Dictated\nNew draft")
        #expect(draft.attachments == [photo, newer])
    }

    @Test("Merges dictated text cleanly into empty, trailing-space, and non-empty drafts")
    func mergeDictatedTextSpacing() {
        #expect(DictationDraftComposer.merge(existing: "", dictated: "  hello world \n") == "hello world")
        #expect(DictationDraftComposer.merge(existing: "Draft:", dictated: "next sentence") == "Draft: next sentence")
        #expect(DictationDraftComposer.merge(existing: "Draft: ", dictated: "next sentence") == "Draft: next sentence")
        #expect(DictationDraftComposer.merge(existing: "Draft:\n", dictated: "next line") == "Draft:\nnext line")
        #expect(DictationDraftComposer.merge(existing: "Existing draft", dictated: "   \n ") == "Existing draft")
    }

    @Test("One-tap send from dictation dispatches only when merged content is valid and ready")
    func autoSendDecisionRules() {
        #expect(
            DictationDraftComposer.shouldAutoSend(
                mergedText: "ship this now",
                hasAttachments: false,
                hasForeignMentions: false,
                isSending: false
            )
        )
        #expect(
            DictationDraftComposer.shouldAutoSend(
                mergedText: "   ",
                hasAttachments: true,
                hasForeignMentions: false,
                isSending: false
            )
        )
        #expect(
            !DictationDraftComposer.shouldAutoSend(
                mergedText: "   ",
                hasAttachments: false,
                hasForeignMentions: false,
                isSending: false
            )
        )
        #expect(
            !DictationDraftComposer.shouldAutoSend(
                mergedText: "@Ghost check this",
                hasAttachments: false,
                hasForeignMentions: true,
                isSending: false
            )
        )
        #expect(
            !DictationDraftComposer.shouldAutoSend(
                mergedText: "ship this now",
                hasAttachments: false,
                hasForeignMentions: false,
                isSending: true
            )
        )
        #expect(
            !DictationDraftComposer.shouldAutoSend(
                mergedText: "ship this now",
                hasAttachments: false,
                hasForeignMentions: false,
                isSending: false,
                hasTarget: false
            )
        )
    }

    @Test("Embedded Metal waveform shader compiles cleanly on the system GPU with both entry points")
    @MainActor
    func metalWaveformShaderCompiles() throws {
        #expect(PreferencesStore.defaultVoiceWaveformStyle == VoiceWaveformStyle.oceanicCaustics.rawValue)
        #expect(VoiceWaveformStyle.allCases.contains(.oceanicCaustics))
        #expect(VoiceWaveformStyle.oceanicCaustics.shaderIndex == 4)
        guard let device = MTLCreateSystemDefaultDevice() else {
            return
        }
        let library = try device.makeLibrary(source: VoiceWaveformMetalSource.shaderSource, options: nil)
        #expect(library.makeFunction(name: VoiceWaveformMetalSource.vertexFunctionName) != nil)
        #expect(library.makeFunction(name: VoiceWaveformMetalSource.fragmentFunctionName) != nil)
    }

    @Test("Formats elapsed timer durations cleanly")
    func durationFormatting() {
        #expect(DictationDraftComposer.formatDuration(-5) == "0:00")
        #expect(DictationDraftComposer.formatDuration(0) == "0:00")
        #expect(DictationDraftComposer.formatDuration(7) == "0:07")
        #expect(DictationDraftComposer.formatDuration(65) == "1:05")
    }

    @Test("Stop-and-send flow finalizes dictation, merges into existing draft, and triggers send once")
    @MainActor
    func stopAndSendFlowWithVoiceCoordinator() async {
        let stt = StubDictationSTT(finalText: "ship the unified composer")
        let audio = StubDictationAudio()
        let coordinator = VoiceCoordinator(tts: StubDictationTTS(), stt: stt, audio: audio)

        await coordinator.startDictation()
        #expect(coordinator.dictationState == .listening)

        var draft = "Hey @Lead"
        var sentPayloads: [String] = []

        await DictationDraftComposer.finish(coordinator) { finalized in
            draft = DictationDraftComposer.merge(existing: draft, dictated: finalized)
            if DictationDraftComposer.shouldAutoSend(
                mergedText: draft,
                hasAttachments: false,
                hasForeignMentions: false,
                isSending: false
            ) {
                sentPayloads.append(draft)
            }
        }

        #expect(coordinator.dictationState == .idle)
        #expect(draft == "Hey @Lead ship the unified composer")
        #expect(sentPayloads == ["Hey @Lead ship the unified composer"])
    }

    @Test("Cancelled, duplicate and silent dictation cannot submit an existing draft or attachment")
    @MainActor
    func cancelledDictationDoesNotSend() async {
        let started = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let stt = StubDictationSTT(finalText: "late words") {
            started.continuation.finish()
            for await _ in release.stream {}
        }
        let coordinator = VoiceCoordinator(tts: StubDictationTTS(), stt: stt, audio: StubDictationAudio())
        await coordinator.startDictation()

        var sent: [String] = []
        let send: (String) -> Void = { transcript in
            sent.append(DictationDraftComposer.merge(existing: "Keep my draft", dictated: transcript))
        }
        let stop = Task { await DictationDraftComposer.finish(coordinator, apply: send) }
        for await _ in started.stream {}
        #expect(coordinator.dictationState == .finalizing)
        await DictationDraftComposer.finish(coordinator, apply: send)
        await coordinator.cancelDictation()
        await coordinator.startDictation()
        release.continuation.finish()
        await stop.value
        #expect(coordinator.dictationState == .listening)
        await coordinator.cancelDictation()

        let silent = VoiceCoordinator(
            tts: StubDictationTTS(), stt: StubDictationSTT(finalText: "   "), audio: StubDictationAudio()
        )
        await silent.startDictation()
        await DictationDraftComposer.finish(silent, apply: send)
        #expect(silent.dictationState == .idle)
        #expect(sent.isEmpty)
    }
}

private actor StubDictationTTS: TTSSynthesizing {
    func status() async -> VoiceEngineStatus { .ready }
    func prepare(defaultVoice: String) async throws {}
    func unload() async {}
    nonisolated func synthesizeStream(text: String, voice: String, speed: Float) -> AsyncThrowingStream<AudioPCMChunk, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}

private actor StubDictationSTT: STTTranscribing {
    let finalText: String
    let onFinish: @Sendable () async -> Void

    init(finalText: String, onFinish: @escaping @Sendable () async -> Void = {}) {
        self.finalText = finalText
        self.onFinish = onFinish
    }

    func status() async -> VoiceEngineStatus { .ready }
    func prepare(version: ParakeetModelChoice, onProgress: (@Sendable (Double) -> Void)?) async throws {}
    func unload() async {}
    func startSession() async throws -> AsyncStream<TranscriptionUpdate> {
        AsyncStream { continuation in
            continuation.yield(
                TranscriptionUpdate(
                    text: finalText,
                    isConfirmed: false,
                    confidence: 1.0,
                    confirmedTranscript: "",
                    volatileTranscript: finalText
                )
            )
            continuation.finish()
        }
    }
    nonisolated func feedAudio(_ buffer: AVAudioPCMBuffer) async {}
    func finishSession() async throws -> String {
        await onFinish()
        return finalText
    }
    func cancelSession() async {}
}

private actor StubDictationAudio: AudioPlaybackControlling, AudioCaptureControlling {
    func preparePlayback() async throws {}
    func scheduleChunk(_ chunk: AudioPCMChunk) async throws {}
    func waitUntilDrained() async {}
    func pausePlayback() async {}
    func resumePlayback() async {}
    func stopPlayback() async {}
    func requestMicrophonePermission() async -> Bool { true }
    func startCapture(onBuffer: @escaping @Sendable (AVAudioPCMBuffer, Float) -> Void) async throws {}
    func stopCapture() async {}
}
