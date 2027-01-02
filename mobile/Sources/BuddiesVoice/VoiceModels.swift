import FluidAudio
import Foundation

/// Byte-accurate download progress snapshot emitted while fetching speech models.
public struct DownloadProgressSnapshot: Sendable, Equatable {
    public let fraction: Double
    public let bytesDownloaded: Int64
    public let totalBytes: Int64
    public let bytesPerSecond: Double?
    public let isCompiling: Bool

    public init(
        fraction: Double,
        bytesDownloaded: Int64,
        totalBytes: Int64,
        bytesPerSecond: Double? = nil,
        isCompiling: Bool = false
    ) {
        self.fraction = max(0.0, min(1.0, fraction))
        self.bytesDownloaded = max(0, bytesDownloaded)
        self.totalBytes = max(0, totalBytes)
        if let bytesPerSecond, bytesPerSecond.isFinite, bytesPerSecond > 0 {
            self.bytesPerSecond = bytesPerSecond
        } else {
            self.bytesPerSecond = nil
        }
        self.isCompiling = isCompiling
    }

    public static func formatByteCount(_ bytes: Int64) -> String {
        let clamped = max(0, bytes)
        let mb = Double(clamped) / 1_048_576.0
        if mb >= 1024.0 {
            return String(format: "%.1f GB", mb / 1024.0)
        }
        if mb >= 10.0 {
            return String(format: "%.0f MB", mb)
        }
        if mb >= 1.0 {
            return String(format: "%.1f MB", mb)
        }
        let kb = Double(clamped) / 1024.0
        return String(format: "%.0f KB", kb)
    }

    public static func formatThroughput(_ bytesPerSecond: Double) -> String {
        let mbps = bytesPerSecond / 1_048_576.0
        if mbps >= 0.1 {
            return String(format: "%.1f MB/s", mbps)
        }
        return String(format: "%.0f KB/s", max(0, bytesPerSecond / 1024.0))
    }

    public var summaryText: String {
        let percent = Int((fraction * 100.0).rounded())
        guard totalBytes > 0 else {
            return "\(percent)%"
        }
        let downloadedText = Self.formatByteCount(min(bytesDownloaded, totalBytes))
        let totalText = Self.formatByteCount(totalBytes)
        if let bytesPerSecond {
            return "\(percent)% · \(downloadedText) / \(totalText) · \(Self.formatThroughput(bytesPerSecond))"
        }
        return "\(percent)% · \(downloadedText) / \(totalText)"
    }
}

/// Lifecycle state for an on-device speech engine (TTS or STT).
public enum VoiceEngineStatus: Sendable, Equatable {
    case unloaded
    case downloading(progress: Double)
    case loading
    case ready
    case error(String)

    public var isReady: Bool {
        if case .ready = self {
            return true
        }
        return false
    }

    public var statusLabel: String {
        switch self {
        case .unloaded:
            return "Not loaded"
        case .downloading(let progress):
            let clamped = max(0.0, min(1.0, progress))
            let percent = Int((clamped * 100.0).rounded())
            return "Downloading \(percent)%"
        case .loading:
            return "Loading model..."
        case .ready:
            return "Ready"
        case .error(let message):
            return "Error: \(message)"
        }
    }

    /// Model-aware status label for downloading, CoreML compilation, and loading states.
    public func statusLabel(
        modelName: String,
        downloadProgress: DownloadProgressSnapshot? = nil
    ) -> String {
        switch self {
        case .unloaded:
            return "Not loaded"
        case .downloading(let progress):
            if let snapshot = downloadProgress, snapshot.isCompiling {
                return "Compiling \(modelName)…"
            }
            if let snapshot = downloadProgress, snapshot.totalBytes > 0 {
                return "Downloading \(modelName) (\(snapshot.summaryText))…"
            }
            let clamped = max(0.0, min(1.0, progress))
            let percent = Int((clamped * 100.0).rounded())
            return "Downloading \(modelName) (\(percent)%)…"
        case .loading:
            return "Compiling \(modelName)…"
        case .ready:
            return "Ready"
        case .error(let message):
            return "Error: \(message)"
        }
    }

    /// Model-aware placeholder copy for the dictation bar while preparing.
    public func preparingLabel(
        modelName: String,
        downloadProgress: DownloadProgressSnapshot? = nil
    ) -> String {
        switch self {
        case .downloading, .loading:
            return statusLabel(modelName: modelName, downloadProgress: downloadProgress)
        default:
            return "Preparing \(modelName)…"
        }
    }
}

/// Metadata for a selectable Kokoro-82M voice pack.
public struct KokoroVoiceOption: Sendable, Equatable, Identifiable, Hashable {
    public let id: String
    public let displayName: String
    public let accent: String
    public let gender: String
    public let isFeatured: Bool

    public init(
        id: String,
        displayName: String,
        accent: String,
        gender: String,
        isFeatured: Bool = false
    ) {
        self.id = id
        self.displayName = displayName
        self.accent = accent
        self.gender = gender
        self.isFeatured = isFeatured
    }

    private static let featuredOrder: [String] = [
        "af_heart",
        "af_bella",
        "af_nova",
        "af_sky",
        "am_adam",
        "am_michael",
        "bf_emma",
        "bm_george",
    ]

    private static let featuredIDSet: Set<String> = Set(featuredOrder)

    /// Curated natural-sounding voices shown prominently in the voice picker.
    public static let featured: [KokoroVoiceOption] = featuredOrder.compactMap { id in
        guard KokoroAneConstants.englishVoices.contains(id) else { return nil }
        return makeOption(from: id, isFeatured: true)
    }

    /// All 54 voice packs published for the Kokoro English (`ANE/`) bundle.
    public static let allVoices: [KokoroVoiceOption] = KokoroAneConstants.englishVoices.map { id in
        makeOption(from: id, isFeatured: featuredIDSet.contains(id))
    }

    public static func voice(for id: String) -> KokoroVoiceOption? {
        allVoices.first { $0.id == id }
    }

    private static func makeOption(from id: String, isFeatured: Bool) -> KokoroVoiceOption {
        let parts = id.split(separator: "_", maxSplits: 1)
        let prefix = parts.first.map(String.init) ?? ""
        let rawName = parts.count > 1 ? String(parts[1]) : id

        let accent: String
        switch prefix.first {
        case "a": accent = "American"
        case "b": accent = "British"
        case "e": accent = "Spanish"
        case "f": accent = "French"
        case "h": accent = "Hindi"
        case "i": accent = "Italian"
        case "j": accent = "Japanese"
        case "p": accent = "Portuguese"
        case "z": accent = "Mandarin"
        default: accent = "Other"
        }

        let gender: String
        switch prefix.dropFirst().first {
        case "f": gender = "Female"
        case "m": gender = "Male"
        default: gender = "Unknown"
        }

        let displayName = rawName
            .split(separator: "_")
            .map { $0.prefix(1).uppercased() + $0.dropFirst().lowercased() }
            .joined(separator: " ")

        return KokoroVoiceOption(
            id: id,
            displayName: displayName,
            accent: accent,
            gender: gender,
            isFeatured: isFeatured
        )
    }
}

/// An utterance queued for spoken playback via Kokoro TTS.
public struct SpeechQueueItem: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let sourceId: String?
    public let authorName: String?
    public let text: String
    public let sanitizedText: String

    public init(
        id: UUID = UUID(),
        sourceId: String? = nil,
        authorName: String? = nil,
        text: String,
        sanitizedText: String? = nil
    ) {
        self.id = id
        self.sourceId = sourceId
        self.authorName = authorName
        self.text = text
        self.sanitizedText = sanitizedText ?? MarkdownSpeechSanitizer.sanitize(text)
    }
}

/// Lifecycle state for live microphone dictation.
public enum DictationState: Sendable, Equatable {
    case idle
    case preparing
    case listening
    case finalizing
    case error(String)
}

/// Visual shader preset for the unified dictation composer waveform.
public enum VoiceWaveformStyle: String, CaseIterable, Sendable, Codable, Identifiable {
    case oceanicCaustics = "oceanic-caustics"
    case chromaticSilk = "chromatic-silk"
    case resonantPrism = "resonant-prism"
    case liquidVelvet = "liquid-velvet"
    case harmonicEmbers = "harmonic-embers"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .oceanicCaustics: "Oceanic Caustics"
        case .chromaticSilk: "Chromatic Silk"
        case .resonantPrism: "Resonant Prism"
        case .liquidVelvet: "Liquid Velvet"
        case .harmonicEmbers: "Harmonic Embers"
        }
    }

    public var subtitle: String {
        switch self {
        case .oceanicCaustics: "Asymmetric rainbow wave fronts · motion & color flow"
        case .chromaticSilk: "Interwoven multi-band prismatic ribbons"
        case .resonantPrism: "8-band spectral borealis curtain"
        case .liquidVelvet: "Domain-warped iridescent liquid folds"
        case .harmonicEmbers: "Twin chromatic strings with bokeh sparks"
        }
    }

    /// Integer index passed to `VoiceWaveformUniforms.styleIndex`.
    public var shaderIndex: Int32 {
        switch self {
        case .chromaticSilk: 0
        case .resonantPrism: 1
        case .liquidVelvet: 2
        case .harmonicEmbers: 3
        case .oceanicCaustics: 4
        }
    }
}

/// Noise-gated, multi-band spectral audio telemetry computed from live microphone PCM buffers.
public struct VoiceAudioFeatures: Sendable, Equatable {
    public let rms: Float
    public let low: Float
    public let mid: Float
    public let high: Float
    public let flux: Float
    /// Eight log-spaced spectral band energies (90 Hz ... 6400 Hz), normalized to `0...1`.
    public let bands: [Float]

    public static let silent = VoiceAudioFeatures(
        rms: 0,
        low: 0,
        mid: 0,
        high: 0,
        flux: 0,
        bands: [0, 0, 0, 0, 0, 0, 0, 0]
    )

    public init(
        rms: Float,
        low: Float,
        mid: Float,
        high: Float,
        flux: Float,
        bands: [Float]
    ) {
        self.rms = Self.clamp01(rms)
        self.low = Self.clamp01(low)
        self.mid = Self.clamp01(mid)
        self.high = Self.clamp01(high)
        self.flux = Self.clamp01(flux)
        if bands.count == 8 {
            self.bands = bands.map(Self.clamp01)
        } else {
            var padded = Array(repeating: Float(0), count: 8)
            for i in 0..<min(8, bands.count) {
                padded[i] = Self.clamp01(bands[i])
            }
            self.bands = padded
        }
    }

    /// Scales all spectral bands and energy by a soft speech gate (`0...1`).
    public func applyingSpeechGate(_ gain: Float) -> VoiceAudioFeatures {
        let g = Self.clamp01(gain)
        guard g < 0.999 else { return self }
        if g <= 0.001 { return .silent }
        return VoiceAudioFeatures(
            rms: rms * g,
            low: low * g,
            mid: mid * g,
            high: high * g,
            flux: flux * g,
            bands: bands.map { $0 * g }
        )
    }

    private static func clamp01(_ value: Float) -> Float {
        guard value.isFinite else { return 0 }
        return max(0, min(1, value))
    }
}

/// Real-time neural voice telemetry extracted from Silero VAD (speech probability + projected
/// 128-dim LSTM hidden state latents) so the waveform reflects learned human speech prosody
/// while ignoring non-speech noise, clicks, and typing.
public struct VoiceNeuralTelemetry: Sendable, Equatable {
    /// Learned human-speech probability in `0...1` (`1.0` when neural VAD is unavailable/inactive).
    public let speechProbability: Float
    /// Deterministic orthonormal projection of Silero's 128-dim LSTM hidden state (`-1...1`),
    /// steering subtle chromatic warmth/hue balance from vocal timbre.
    public let latentWarmth: Float
    /// Second orthogonal projection of the 128-dim LSTM hidden state (`-1...1`),
    /// steering harmonic ribbon cadence and fluid curl from speech prosody.
    public let latentFlow: Float
    /// True once neural VAD has produced live telemetry for the active session.
    public let isActive: Bool

    public static let inactive = VoiceNeuralTelemetry(
        speechProbability: 1.0,
        latentWarmth: 0,
        latentFlow: 0,
        isActive: false
    )

    public init(
        speechProbability: Float,
        latentWarmth: Float,
        latentFlow: Float,
        isActive: Bool
    ) {
        self.speechProbability = speechProbability.isFinite ? max(0, min(1, speechProbability)) : 0
        self.latentWarmth = latentWarmth.isFinite ? max(-1, min(1, latentWarmth)) : 0
        self.latentFlow = latentFlow.isFinite ? max(-1, min(1, latentFlow)) : 0
        self.isActive = isActive
    }

    /// Projects a 128-dim Silero LSTM hidden state vector onto two deterministic orthogonal
    /// harmonic directions and compresses via `tanh` into `-1...1`.
    public static func projectHiddenState(_ hiddenState: [Float]) -> (warmth: Float, flow: Float) {
        guard !hiddenState.isEmpty else { return (0, 0) }
        var dotA: Float = 0
        var dotB: Float = 0
        let count = hiddenState.count
        let normScale = 1.0 / sqrt(Float(count))
        for i in 0..<count {
            let v = hiddenState[i]
            guard v.isFinite else { continue }
            let theta = Float(i) * (2.0 * .pi / Float(count))
            dotA += v * cos(theta * 3.0)
            dotB += v * sin(theta * 5.0)
        }
        let warmth = tanh(dotA * normScale * 2.4)
        let flow = tanh(dotB * normScale * 2.4)
        return (warmth, flow)
    }

    /// Soft speech-gate gain applied to raw vDSP spectral energy when neural VAD is active.
    /// Attenuates sustained non-speech noise (typing, clicks, hum) without adding a hard 256ms
    /// silence cutout on speech onset.
    public var speechGateGain: Float {
        guard isActive else { return 1.0 }
        let t = max(0, min(1, (speechProbability - 0.12) / 0.36))
        let smooth = t * t * (3.0 - 2.0 * t)
        return 0.18 + 0.82 * smooth
    }
}

/// Mono float32 PCM audio chunk delivered by a TTS engine.
public struct AudioPCMChunk: Sendable, Equatable {
    public let samples: [Float]
    public let sampleRate: Int

    public init(samples: [Float], sampleRate: Int = KokoroAneConstants.sampleRate) {
        self.samples = samples
        self.sampleRate = sampleRate
    }

    public var durationSeconds: Double {
        guard sampleRate > 0 else { return 0 }
        return Double(samples.count) / Double(sampleRate)
    }
}

/// Converts Markdown and Buddies rich posts into natural prose suitable for TTS.
public enum MarkdownSpeechSanitizer {
    public static func sanitize(_ markdown: String) -> String {
        guard !markdown.isEmpty else { return "" }

        var text = markdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        // Replace fenced code blocks (closed or trailing unclosed) with a brief spoken cue.
        text = replace(
            in: text,
            pattern: #"```[\s\S]*?(?:```|$)"#,
            with: " code block omitted. ",
            options: []
        )
        text = replace(
            in: text,
            pattern: #"~~~[\s\S]*?(?:~~~|$)"#,
            with: " code block omitted. ",
            options: []
        )

        // Strip HTML comments.
        text = replace(in: text, pattern: #"<!--[\s\S]*?-->"#, with: " ")

        // Convert Buddies mentions [@Buddy Name](buddy:id) -> Buddy Name.
        text = replace(
            in: text,
            pattern: #"\[@([^\]]+)\]\(buddy:[^)\s]*\)"#,
            with: "$1"
        )

        // Convert Markdown images ![alt](url) -> alt text.
        text = replace(in: text, pattern: #"!\[([^\]]*)\]\([^)]*\)"#, with: "$1")

        // Convert Markdown links [label](url) -> label.
        text = replace(in: text, pattern: #"\[([^\]]+)\]\([^)]*\)"#, with: "$1")

        // Strip autolinks and raw URLs.
        text = replace(in: text, pattern: #"<(?:https?://|mailto:)[^>]+>"#, with: " ")
        text = replace(in: text, pattern: #"https?://[^\s)>\]]+"#, with: " ")
        text = replace(in: text, pattern: #"\bwww\.[^\s)>\]]+"#, with: " ")

        // Strip inline code backticks while keeping the inner text.
        text = replace(in: text, pattern: #"`+([^`\n]+?)`+"#, with: "$1")

        // Strip simple HTML tags without touching math comparisons like "a < b".
        text = replace(
            in: text,
            pattern: #"</?[a-zA-Z][a-zA-Z0-9-]*(?:\s[^<>]*)?/?>"#,
            with: " "
        )

        // Strip line-leading Markdown structural markers and table separators.
        let lines = text.components(separatedBy: "\n").map { line -> String in
            var current = line

            // Drop horizontal rules.
            if matches(current, pattern: #"^\s*(?:[-*_]\s*){3,}$"#) {
                return ""
            }
            // Drop Markdown table alignment rows.
            if matches(current, pattern: #"^\s*\|?(?:\s*:?-{2,}:?\s*\|)+\s*:?-{2,}:?\s*\|?\s*$"#) {
                return ""
            }

            // Strip ATX headings, blockquotes, task checkboxes, and list markers.
            current = replace(in: current, pattern: #"^\s*#{1,6}\s+"#, with: "")
            current = replace(in: current, pattern: #"^\s*(?:>\s?)+"#, with: "")
            current = replace(in: current, pattern: #"^\s*[-*+]\s+\[[ xX]\]\s+"#, with: "")
            current = replace(in: current, pattern: #"^\s*[-*+]\s+"#, with: "")
            current = replace(in: current, pattern: #"^\s*\d+[.)]\s+"#, with: "")

            // Convert table pipe separators to spaces.
            if current.contains("|") {
                current = current.replacingOccurrences(of: "|", with: " ")
            }
            return current
        }
        text = lines.joined(separator: " ")

        // Strip strikethrough and bold/italic markers while preserving snake_case identifiers.
        text = replace(in: text, pattern: #"~~([^~]+)~~"#, with: "$1")
        text = replace(in: text, pattern: #"\*\*\*([^\*]+)\*\*\*"#, with: "$1")
        text = replace(in: text, pattern: #"\*\*([^\*]+)\*\*"#, with: "$1")
        text = replace(in: text, pattern: #"(?<!\*)\*([^\*\n]+)\*(?!\*)"#, with: "$1")
        text = replace(in: text, pattern: #"(?<![\p{L}\p{N}])___((?:(?!___)[^\n])+)___(?![\p{L}\p{N}])"#, with: "$1")
        text = replace(in: text, pattern: #"(?<![\p{L}\p{N}])__((?:(?!__)[^\n])+)__(?![\p{L}\p{N}])"#, with: "$1")
        text = replace(in: text, pattern: #"(?<![\p{L}\p{N}])_([^_\n]+)_(?![\p{L}\p{N}])"#, with: "$1")

        // Collapse whitespace and tidy spacing before punctuation.
        text = replace(in: text, pattern: #"\s+"#, with: " ")
        text = replace(in: text, pattern: #"\s+([.,!?;:])"#, with: "$1")
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func replace(
        in input: String,
        pattern: String,
        with template: String,
        options: NSRegularExpression.Options = []
    ) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else {
            return input
        }
        let range = NSRange(input.startIndex..<input.endIndex, in: input)
        return regex.stringByReplacingMatches(in: input, options: [], range: range, withTemplate: template)
    }

    private static func matches(_ input: String, pattern: String) -> Bool {
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return false
        }
        let range = NSRange(input.startIndex..<input.endIndex, in: input)
        return regex.firstMatch(in: input, options: [], range: range) != nil
    }
}
