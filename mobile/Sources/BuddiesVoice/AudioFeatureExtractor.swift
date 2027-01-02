@preconcurrency import AVFoundation
import Accelerate
import Foundation
import os

/// Fast, noise-gated real-time FFT feature extractor using Apple's Accelerate (`vDSP`).
///
/// Extracts vocal-band RMS, low/mid/high formant bands, 8 log-spaced spectral bands (90–6400 Hz),
/// and positive spectral onset flux while rejecting sub-80 Hz rumble and steady quiet-room hum
/// so the waveform stays calm when the speaker is silent.
public final class AudioFeatureExtractor: @unchecked Sendable {
    private static let fftSize = 512
    private static let log2N = vDSP_Length(9) // 2^9 = 512
    private static let halfN = fftSize / 2
    /// Log-spaced edges for 8 spectral bands spanning 90 Hz ... 6400 Hz.
    private static let bandEdgesHz: [Float] = [
        90, 154, 263, 449, 767, 1310, 2238, 3824, 6400,
    ]

    private let lock = OSAllocatedUnfairLock()
    private let fftSetup: FFTSetup?
    private let hannWindow: [Float]

    // Mutable streaming state protected by `lock`
    private var previousMagnitudes = [Float](repeating: 0, count: halfN)
    private var hasPreviousSpectrum = false
    /// Adaptive noise floor in linear vocal-band RMS; seeded around -42 dBFS (~0.008).
    private var noiseFloorRMS: Float = 0.008
    private var sampleScratch = [Float](repeating: 0, count: fftSize)
    private var realScratch = [Float](repeating: 0, count: halfN)
    private var imagScratch = [Float](repeating: 0, count: halfN)
    private var magScratch = [Float](repeating: 0, count: halfN)

    public init() {
        self.fftSetup = vDSP_create_fftsetup(Self.log2N, FFTRadix(kFFTRadix2))
        var window = [Float](repeating: 0, count: Self.fftSize)
        vDSP_hann_window(&window, vDSP_Length(Self.fftSize), Int32(vDSP_HANN_NORM))
        self.hannWindow = window
    }

    deinit {
        if let fftSetup {
            vDSP_destroy_fftsetup(fftSetup)
        }
    }

    /// Resets adaptive noise floor and previous spectrum between dictation sessions.
    public func reset() {
        lock.withLock {
            previousMagnitudes = [Float](repeating: 0, count: Self.halfN)
            hasPreviousSpectrum = false
            noiseFloorRMS = 0.008
        }
    }

    /// Analyzes a captured `AVAudioPCMBuffer` into noise-gated spectral voice features.
    public func analyze(buffer: AVAudioPCMBuffer) -> VoiceAudioFeatures {
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0, let channelData = buffer.floatChannelData?[0] else {
            return .silent
        }
        let sampleRate = Float(buffer.format.sampleRate)
        guard sampleRate > 0 else { return .silent }
        let pointer = UnsafeBufferPointer(start: channelData, count: frameLength)
        return analyze(samples: pointer, sampleRate: sampleRate)
    }

    /// Pure sample-slice entry point (directly unit-testable with synthetic signals).
    public func analyze(samples: UnsafeBufferPointer<Float>, sampleRate: Float) -> VoiceAudioFeatures {
        guard !samples.isEmpty, sampleRate > 0 else { return .silent }

        // Copy the most recent `fftSize` samples into a Sendable buffer before entering the lock.
        let count = samples.count
        let copyCount = min(count, Self.fftSize)
        let startOffset = count - copyCount
        var windowInput = [Float](repeating: 0, count: Self.fftSize)
        if let base = samples.baseAddress {
            for i in 0..<copyCount {
                let s = base[startOffset + i]
                windowInput[i] = s.isFinite ? s : 0
            }
        }

        let immutableWindow = windowInput
        return lock.withLock {
            guard let fftSetup else { return .silent }
            sampleScratch = immutableWindow

            // Apply Hann window.
            vDSP_vmul(sampleScratch, 1, hannWindow, 1, &sampleScratch, 1, vDSP_Length(Self.fftSize))

            // Pack interleaved real input into split complex and run forward real FFT.
            sampleScratch.withUnsafeBytes { rawBytes in
                let complexPtr = rawBytes.bindMemory(to: DSPComplex.self)
                realScratch.withUnsafeMutableBufferPointer { realBuf in
                    imagScratch.withUnsafeMutableBufferPointer { imagBuf in
                        guard let src = complexPtr.baseAddress,
                              let rBase = realBuf.baseAddress,
                              let iBase = imagBuf.baseAddress else { return }
                        var split = DSPSplitComplex(realp: rBase, imagp: iBase)
                        vDSP_ctoz(src, 2, &split, 1, vDSP_Length(Self.halfN))
                        vDSP_fft_zrip(fftSetup, &split, 1, Self.log2N, FFTDirection(FFT_FORWARD))
                        // Clear DC and Nyquist to reject offset/rumble.
                        rBase[0] = 0
                        iBase[0] = 0
                        vDSP_zvabs(&split, 1, &magScratch, 1, vDSP_Length(Self.halfN))
                    }
                }
            }

            // Scale FFT magnitudes to approximate linear amplitude per bin.
            var normScale = Float(1.0) / Float(Self.fftSize)
            vDSP_vsmul(magScratch, 1, &normScale, &magScratch, 1, vDSP_Length(Self.halfN))

            let binHz = sampleRate / Float(Self.fftSize)
            let binStartVocal = max(1, Int(ceil(85.0 / binHz)))
            let binEndVocal = min(Self.halfN - 1, Int(floor(6500.0 / binHz)))
            guard binEndVocal >= binStartVocal else { return .silent }

            // Compute vocal-band energy (85..6500 Hz) so sub-80 Hz rumble never triggers motion.
            var vocalSumSq: Float = 0
            for k in binStartVocal...binEndVocal {
                let m = magScratch[k]
                vocalSumSq += m * m
            }
            let vocalRMS = sqrt(vocalSumSq)

            // Adaptive noise floor: tracks downward quickly, rises very slowly only on quiet frames,
            // and is capped at -34 dBFS (~0.020) so steady speech never gets swallowed.
            if vocalRMS < noiseFloorRMS {
                noiseFloorRMS = noiseFloorRMS * 0.90 + vocalRMS * 0.10
            } else if vocalRMS < noiseFloorRMS * 2.2 {
                noiseFloorRMS = min(0.020, noiseFloorRMS * 0.992 + vocalRMS * 0.008)
            }
            noiseFloorRMS = max(0.004, noiseFloorRMS)

            // Soft noise gate: anything below ~1.65x the quiet room floor reads as exact silence (0.0).
            let gateThreshold = noiseFloorRMS * 1.65
            guard vocalRMS > gateThreshold else {
                // Keep previous spectrum updated so the first spoken syllable produces clean onset flux.
                for k in 0..<Self.halfN {
                    previousMagnitudes[k] = magScratch[k]
                }
                hasPreviousSpectrum = true
                return .silent
            }

            let excessRMS = vocalRMS - gateThreshold
            let db = 20.0 * log10(max(excessRMS, 1e-5))
            // Map effective speech range (-42 dBFS ... -4 dBFS) smoothly to 0...1 with perceptual lift.
            let rawNorm = max(0, min(1, (db + 42.0) / 38.0))
            let gatedRMS = pow(rawNorm, 0.78)

            // Compute low / mid / high vocal bands and 8 log-spaced spectral bands.
            let lowRaw = Self.bandRMS(magnitudes: magScratch, binHz: binHz, minHz: 85, maxHz: 320)
            let midRaw = Self.bandRMS(magnitudes: magScratch, binHz: binHz, minHz: 320, maxHz: 1900)
            let highRaw = Self.bandRMS(magnitudes: magScratch, binHz: binHz, minHz: 1900, maxHz: 6500)

            let low = Self.normalizeBand(lowRaw, noiseFloor: noiseFloorRMS * 0.55, boostDb: 38.0) * gatedRMS
            let mid = Self.normalizeBand(midRaw, noiseFloor: noiseFloorRMS * 0.50, boostDb: 40.0) * gatedRMS
            let high = Self.normalizeBand(highRaw, noiseFloor: noiseFloorRMS * 0.35, boostDb: 44.0) * gatedRMS

            var bands = [Float](repeating: 0, count: 8)
            for b in 0..<8 {
                let bRaw = Self.bandRMS(
                    magnitudes: magScratch,
                    binHz: binHz,
                    minHz: Self.bandEdgesHz[b],
                    maxHz: Self.bandEdgesHz[b + 1]
                )
                // Higher frequency speech bands carry less raw energy; compensate slightly so all 8 read clearly.
                let boost: Float = 38.0 + Float(b) * 1.4
                bands[b] = Self.normalizeBand(bRaw, noiseFloor: noiseFloorRMS * 0.25, boostDb: boost) * gatedRMS
            }

            // Positive spectral onset flux across vocal bins (spikes cleanly on syllables/consonants).
            var fluxValue: Float = 0
            if hasPreviousSpectrum {
                var posDiffSum: Float = 0
                let countBins = Float(binEndVocal - binStartVocal + 1)
                for k in binStartVocal...binEndVocal {
                    let diff = magScratch[k] - previousMagnitudes[k]
                    if diff > 0 {
                        posDiffSum += diff
                    }
                }
                let meanFlux = posDiffSum / max(countBins, 1)
                let scaledFlux = max(0, min(1, (meanFlux - noiseFloorRMS * 0.03) * 32.0))
                fluxValue = pow(scaledFlux, 0.72) * gatedRMS
            }

            for k in 0..<Self.halfN {
                previousMagnitudes[k] = magScratch[k]
            }
            hasPreviousSpectrum = true

            return VoiceAudioFeatures(
                rms: gatedRMS,
                low: low,
                mid: mid,
                high: high,
                flux: fluxValue,
                bands: bands
            )
        }
    }

    private static func bandRMS(magnitudes: [Float], binHz: Float, minHz: Float, maxHz: Float) -> Float {
        // Use ceil for the lower edge (matching binStartVocal) so sub-85 Hz rumble never leaks
        // into Band 0 / low when speech opens the vocal noise gate.
        let start = max(1, min(Self.halfN - 1, Int(ceil(minHz / binHz))))
        let end = max(start, min(Self.halfN - 1, Int(floor(maxHz / binHz))))
        var sumSq: Float = 0
        for k in start...end {
            let m = magnitudes[k]
            sumSq += m * m
        }
        return sqrt(sumSq)
    }

    private static func normalizeBand(_ value: Float, noiseFloor: Float, boostDb: Float) -> Float {
        let excess = value - noiseFloor
        guard excess > 1e-6 else { return 0 }
        let db = 20.0 * log10(excess)
        let norm = max(0, min(1, (db + boostDb) / (boostDb - 4.0)))
        return pow(norm, 0.72)
    }
}
