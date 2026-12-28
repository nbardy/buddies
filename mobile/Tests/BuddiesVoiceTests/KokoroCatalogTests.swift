import BuddiesVoice
import FluidAudio
import Foundation
import Testing

@Suite("KokoroCatalog & VoiceModels")
struct KokoroCatalogTests {
    @Test("Catalog exposes all 54 unique Kokoro English bundle voices with metadata")
    func allVoicesIntegrity() {
        let voices = KokoroVoiceOption.allVoices
        #expect(voices.count == 54)

        let ids = voices.map(\.id)
        #expect(Set(ids).count == voices.count)

        for voice in voices {
            #expect(!voice.id.isEmpty)
            #expect(!voice.displayName.isEmpty)
            #expect(!voice.accent.isEmpty)
            #expect(!voice.gender.isEmpty)
        }
    }

    @Test("Featured voices are a non-empty valid subset marked isFeatured")
    func featuredSubsetValidity() {
        let featured = KokoroVoiceOption.featured
        let allIDs = Set(KokoroVoiceOption.allVoices.map(\.id))

        #expect(!featured.isEmpty)
        #expect(Set(featured.map(\.id)).count == featured.count)

        for voice in featured {
            #expect(allIDs.contains(voice.id))
            #expect(voice.isFeatured)
            #expect(KokoroVoiceOption.voice(for: voice.id)?.isFeatured == true)
        }
    }

    @Test("Looks up af_heart and other known voices, returns nil for unknown IDs")
    func lookupById() {
        let heart = KokoroVoiceOption.voice(for: "af_heart")
        #expect(heart != nil)
        #expect(heart?.id == "af_heart")
        #expect(heart?.displayName == "Heart")
        #expect(heart?.accent == "American")
        #expect(heart?.gender == "Female")
        #expect(heart?.isFeatured == true)

        let emma = KokoroVoiceOption.voice(for: "bf_emma")
        #expect(emma?.displayName == "Emma")
        #expect(emma?.accent == "British")
        #expect(emma?.gender == "Female")
        #expect(emma?.isFeatured == true)

        let george = KokoroVoiceOption.voice(for: "bm_george")
        #expect(george?.displayName == "George")
        #expect(george?.accent == "British")
        #expect(george?.gender == "Male")

        #expect(KokoroVoiceOption.voice(for: "nonexistent_voice") == nil)
    }

    @Test("VoiceEngineStatus isReady and statusLabel formatting")
    func engineStatusProperties() {
        #expect(!VoiceEngineStatus.unloaded.isReady)
        #expect(VoiceEngineStatus.unloaded.statusLabel == "Not loaded")

        #expect(!VoiceEngineStatus.downloading(progress: 0.42).isReady)
        #expect(VoiceEngineStatus.downloading(progress: 0.42).statusLabel == "Downloading 42%")
        #expect(VoiceEngineStatus.downloading(progress: -0.5).statusLabel == "Downloading 0%")
        #expect(VoiceEngineStatus.downloading(progress: 1.5).statusLabel == "Downloading 100%")

        #expect(!VoiceEngineStatus.loading.isReady)
        #expect(VoiceEngineStatus.loading.statusLabel == "Loading model...")

        #expect(VoiceEngineStatus.ready.isReady)
        #expect(VoiceEngineStatus.ready.statusLabel == "Ready")

        #expect(!VoiceEngineStatus.error("Disk full").isReady)
        #expect(VoiceEngineStatus.error("Disk full").statusLabel == "Error: Disk full")
    }

    @Test("AudioPCMChunk calculates durationSeconds accurately and guards non-positive rates")
    func pcmChunkDuration() {
        let oneSecond = AudioPCMChunk(samples: Array(repeating: 0, count: 24_000))
        #expect(oneSecond.sampleRate == 24_000)
        #expect(oneSecond.durationSeconds == 1.0)

        let halfSecond = AudioPCMChunk(samples: Array(repeating: 0.1, count: 8_000), sampleRate: 16_000)
        #expect(halfSecond.durationSeconds == 0.5)

        let invalidRate = AudioPCMChunk(samples: [0, 1, 2], sampleRate: 0)
        #expect(invalidRate.durationSeconds == 0)

        let negativeRate = AudioPCMChunk(samples: [0, 1, 2], sampleRate: -24_000)
        #expect(negativeRate.durationSeconds == 0)
    }

    @Test("SpeechQueueItem sanitizes text automatically unless pre-sanitized")
    func speechQueueItemSanitization() {
        let auto = SpeechQueueItem(text: "Hello **world**!")
        #expect(auto.sanitizedText == "Hello world!")

        let explicit = SpeechQueueItem(text: "Raw", sanitizedText: "Custom")
        #expect(explicit.sanitizedText == "Custom")
    }

    @Test("ParakeetModelChoice exposes ultra, redux, v3, and v2 with matching ASR versions")
    func parakeetModelChoices() {
        #expect(ParakeetModelChoice.allCases == [.ultra, .redux, .v3, .v2])
        #expect(ParakeetModelChoice.ultra.asrModelVersion == .ultra)
        #expect(ParakeetModelChoice.redux.asrModelVersion == .redux)
        #expect(ParakeetModelChoice.v3.asrModelVersion == .v3)
        #expect(ParakeetModelChoice.v2.asrModelVersion == .v2)
    }

    @Test("Normalized download progress rescales FluidAudio 0..0.5 download phase to 0..0.99 and compile to 1.0")
    func normalizedDownloadProgressScaling() {
        let listing = DownloadProgress(fractionCompleted: 0.0, phase: .listing)
        #expect(FluidParakeetSTTEngine.normalizedDownloadProgress(for: listing) == 0.0)

        let tenPercentBytes = DownloadProgress(
            fractionCompleted: 0.05,
            phase: .downloading(completedFiles: 0, totalFiles: 20)
        )
        #expect(abs(FluidParakeetSTTEngine.normalizedDownloadProgress(for: tenPercentBytes) - 0.10) < 0.0001)

        let fullDownload = DownloadProgress(
            fractionCompleted: 0.5,
            phase: .downloading(completedFiles: 20, totalFiles: 20)
        )
        #expect(FluidParakeetSTTEngine.normalizedDownloadProgress(for: fullDownload) == 0.99)

        let compiling = DownloadProgress(
            fractionCompleted: 0.75,
            phase: .compiling(modelName: "Encoder.mlmodelc")
        )
        #expect(FluidParakeetSTTEngine.normalizedDownloadProgress(for: compiling) == 1.0)
    }

    @Test("VoiceModelRegistry configures default R2 mirror and respects explicit env overrides")
    func voiceModelRegistryConfiguration() {
        let original = ModelRegistry.baseURL
        defer { ModelRegistry.baseURL = original }

        ModelRegistry.baseURL = "https://huggingface.co"
        VoiceModelRegistry.configureDefaultMirrorIfNeeded(environment: ["REGISTRY_URL": "https://custom.local"])
        #expect(ModelRegistry.baseURL == "https://huggingface.co")

        VoiceModelRegistry.configureDefaultMirrorIfNeeded(environment: [:])
        #expect(ModelRegistry.baseURL == VoiceModelRegistry.defaultMirrorBaseURL)
    }
}
