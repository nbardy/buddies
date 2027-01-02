@preconcurrency import AVFoundation
import BuddiesVoice
import Foundation
import Testing

@Suite("AudioFeatureExtractor")
struct AudioFeatureExtractorTests {
    private let sampleRate: Float = 16_000

    private func makeSine(frequency: Float, amplitude: Float, count: Int = 1024) -> [Float] {
        (0..<count).map { i in
            amplitude * sin(2.0 * .pi * frequency * Float(i) / sampleRate)
        }
    }

    @Test("Silence and quiet room noise produce zero energy and zero flux")
    func silenceAndQuietNoiseGatedOut() {
        let extractor = AudioFeatureExtractor()

        let zeros = [Float](repeating: 0, count: 1024)
        let silentFeatures = zeros.withUnsafeBufferPointer {
            extractor.analyze(samples: $0, sampleRate: sampleRate)
        }
        #expect(silentFeatures == .silent)

        // Quiet room air / hum (~ -50 dBFS, amp ~0.003) must stay completely still (0.0).
        let quietHum = makeSine(frequency: 300, amplitude: 0.003)
        let humFeatures = quietHum.withUnsafeBufferPointer {
            extractor.analyze(samples: $0, sampleRate: sampleRate)
        }
        #expect(humFeatures.rms == 0)
        #expect(humFeatures.flux == 0)
    }

    @Test("Sub-80 Hz rumble is ignored by vocal-band gating")
    func subVocalRumbleRejected() {
        let extractor = AudioFeatureExtractor()
        let rumble = makeSine(frequency: 40, amplitude: 0.25)
        let features = rumble.withUnsafeBufferPointer {
            extractor.analyze(samples: $0, sampleRate: sampleRate)
        }
        #expect(features.rms == 0)
    }

    @Test("Separates low vocal vowels from high sibilants across bands")
    func frequencyBandSeparation() {
        let lowExtractor = AudioFeatureExtractor()
        let lowTone = makeSine(frequency: 200, amplitude: 0.35)
        let lowFeatures = lowTone.withUnsafeBufferPointer {
            lowExtractor.analyze(samples: $0, sampleRate: sampleRate)
        }
        #expect(lowFeatures.rms > 0.2)
        #expect(lowFeatures.low > lowFeatures.high * 2.0)

        let highExtractor = AudioFeatureExtractor()
        let highTone = makeSine(frequency: 3500, amplitude: 0.35)
        let highFeatures = highTone.withUnsafeBufferPointer {
            highExtractor.analyze(samples: $0, sampleRate: sampleRate)
        }
        #expect(highFeatures.rms > 0.2)
        #expect(highFeatures.high > highFeatures.low * 2.0)
        #expect(highFeatures.bands[6] > highFeatures.bands[1])
    }

    @Test("Onset flux spikes on syllable attack and decays on steady tone")
    func spectralFluxSpikesOnAttack() {
        let extractor = AudioFeatureExtractor()
        let silence = [Float](repeating: 0, count: 1024)
        _ = silence.withUnsafeBufferPointer {
            extractor.analyze(samples: $0, sampleRate: sampleRate)
        }

        let speechTone = makeSine(frequency: 700, amplitude: 0.30)
        let attack = speechTone.withUnsafeBufferPointer {
            extractor.analyze(samples: $0, sampleRate: sampleRate)
        }
        let sustain = speechTone.withUnsafeBufferPointer {
            extractor.analyze(samples: $0, sampleRate: sampleRate)
        }

        #expect(attack.flux > 0.1)
        #expect(sustain.flux < attack.flux * 0.5)
    }

    @Test("Sub-80 Hz rumble mixed with high-frequency speech does not leak into Band 0")
    func rumbleDoesNotLeakIntoBand0DuringSpeech() {
        let extractor = AudioFeatureExtractor()
        // 31.25 Hz aligns with FFT bin 1 (512-pt Hann at 16 kHz); its main lobe fills bin 2 (62.5 Hz)
        // while staying near zero at bin 3 (93.75 Hz), directly guarding the floor→ceil lower edge.
        let rumble = makeSine(frequency: 31.25, amplitude: 0.35)
        let sibilant = makeSine(frequency: 3500, amplitude: 0.25)
        let mixed = zip(rumble, sibilant).map { $0 + $1 }
        let features = mixed.withUnsafeBufferPointer {
            extractor.analyze(samples: $0, sampleRate: sampleRate)
        }
        #expect(features.rms > 0.15)
        #expect(features.bands[0] == 0)
        #expect(features.low == 0)
        #expect(features.high > 0.1)
    }
}
