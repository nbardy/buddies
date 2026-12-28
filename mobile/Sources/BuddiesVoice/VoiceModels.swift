import FluidAudio
import Foundation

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
