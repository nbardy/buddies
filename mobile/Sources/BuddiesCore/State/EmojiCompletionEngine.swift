import Foundation

/// Active `:shortcode` trigger detected before the caret in a composer draft.
public struct EmojiTrigger: Sendable, Equatable {
    /// Query text after the leading `:`, without the colon itself.
    public let query: String
    /// Range in the source draft covering `:<query>`.
    public let range: Range<String.Index>

    public init(query: String, range: Range<String.Index>) {
        self.query = query
        self.range = range
    }
}

/// Pure, `BuddiesCore`-resident emoji entry mirroring `EmojiChoice` in `BuddiesUI`.
public struct EmojiCandidate: Identifiable, Hashable, Sendable {
    public let emoji: String
    public let name: String
    public let aliases: [String]
    public let tags: [String]

    public var id: String { name }

    public init(emoji: String, name: String, aliases: [String], tags: [String] = []) {
        self.emoji = emoji
        self.name = name
        self.aliases = aliases
        self.tags = tags
    }
}

// Pattern: one-definition (docs/patterns.md#one-definition)
// Mirrors the trigger, code-span, and ranking rules of `client/src/components/buddies/emoji-completion.ts`
// so `BuddiesCoreTests` and `BuddiesUI`'s `EmojiAutocompleteBar` share one engine.
public enum EmojiCompletionEngine {
    public static let defaultMinQueryLength = 2

    public static let defaultFavorites: [String] = [
        "smile",
        "thumbsup",
        "heart",
        "tada",
        "rocket",
        "eyes",
        "fire",
        "white_check_mark",
    ]

    /// Detects an active `:query` trigger ending at `caret` (defaults to end of `text`).
    /// Skips URLs (`https://example.com:8080`), timestamps (`12:30`), inline code spans
    /// (`` `...` ``), and fenced code blocks (```` ``` ```` / `~~~`).
    public static func activeQuery(
        in text: String,
        caret: String.Index? = nil,
        minQueryLength: Int = defaultMinQueryLength
    ) -> EmojiTrigger? {
        let end = caret ?? text.endIndex
        guard end > text.startIndex else { return nil }

        // Walk backward over valid shortcode characters `[a-zA-Z0-9_+-]`.
        var cursor = end
        var queryLength = 0
        while cursor > text.startIndex {
            let prev = text.index(before: cursor)
            if isQueryCharacter(text[prev]) {
                cursor = prev
                queryLength += 1
            } else {
                break
            }
        }

        guard queryLength >= minQueryLength else { return nil }
        guard cursor > text.startIndex else { return nil }

        let colonIndex = text.index(before: cursor)
        guard text[colonIndex] == ":" else { return nil }

        // Boundary check: `:` must sit at the start of text or after whitespace / opening bracket.
        // URLs (`https://example.com:8080`, `https://x.com/:fire`) and times (`12:30`) fail here.
        if colonIndex > text.startIndex {
            let beforeColon = text[text.index(before: colonIndex)]
            guard isTriggerBoundary(beforeColon) else { return nil }
        }

        // Skip triggers inside unclosed inline code spans or fenced code blocks.
        if isInsideCode(in: text, at: colonIndex) {
            return nil
        }

        let query = String(text[cursor..<end])
        return EmojiTrigger(query: query, range: colonIndex..<end)
    }

    /// Ranks emoji candidates matching `query`, prioritizing:
    /// exact alias > prefix alias > substring alias > tag match,
    /// then descending usage frequency, then alphabetical primary name.
    /// An empty query shows recently used emoji first followed by `favorites`.
    public static func rank(
        query: String,
        in candidates: [EmojiCandidate],
        usage: [String: Int] = [:],
        favorites: [String] = defaultFavorites,
        limit: Int = 8
    ) -> [EmojiCandidate] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var stripped = trimmed[...]
        while stripped.first == ":" {
            stripped = stripped.dropFirst()
        }
        let needle = stripped.lowercased()

        let ranked: [EmojiCandidate]
        if needle.isEmpty {
            let used = candidates
                .filter { (usage[$0.emoji] ?? 0) > 0 }
                .sorted { lhs, rhs in
                    let lu = usage[lhs.emoji] ?? 0
                    let ru = usage[rhs.emoji] ?? 0
                    if lu != ru { return lu > ru }
                    return lhs.name < rhs.name
                }
            let defaults = favorites.flatMap { favorite in
                candidates.filter { $0.aliases.contains(favorite) }
            }
            var seen = Set<String>()
            ranked = (used + defaults).filter { seen.insert($0.emoji).inserted }
        } else {
            let scored: [(candidate: EmojiCandidate, tier: Int)] = candidates.compactMap { entry in
                if entry.aliases.contains(where: { $0.lowercased() == needle }) {
                    return (entry, 0)
                }
                if entry.aliases.contains(where: { $0.lowercased().hasPrefix(needle) }) {
                    return (entry, 1)
                }
                if entry.aliases.contains(where: { $0.lowercased().contains(needle) }) {
                    return (entry, 2)
                }
                if entry.tags.contains(where: { $0.lowercased().contains(needle) }) {
                    return (entry, 3)
                }
                return nil
            }
            ranked = scored
                .sorted { lhs, rhs in
                    if lhs.tier != rhs.tier { return lhs.tier < rhs.tier }
                    let lu = usage[lhs.candidate.emoji] ?? 0
                    let ru = usage[rhs.candidate.emoji] ?? 0
                    if lu != ru { return lu > ru }
                    return lhs.candidate.name < rhs.candidate.name
                }
                .map(\.candidate)
        }

        return Array(ranked.prefix(max(0, limit)))
    }

    /// Replaces `trigger.range` in `text` with `emoji`, appending a single trailing space
    /// unless `appendTrailingSpace` is false or whitespace already follows the trigger.
    public static func splice(
        emoji: String,
        into text: String,
        replacing trigger: EmojiTrigger,
        appendTrailingSpace: Bool = true
    ) -> String {
        let alreadyFollowedBySpace = trigger.range.upperBound < text.endIndex
            && text[trigger.range.upperBound].isWhitespace
        let suffix = (appendTrailingSpace && !alreadyFollowedBySpace) ? " " : ""
        var updated = text
        updated.replaceSubrange(trigger.range, with: emoji + suffix)
        return updated
    }

    /// Detects the active `:query` at the end of `text` and replaces it with `emoji`.
    /// Returns `text` unchanged if no trigger is active.
    public static func insertEmoji(
        _ emoji: String,
        into text: String,
        minQueryLength: Int = defaultMinQueryLength,
        appendTrailingSpace: Bool = true
    ) -> String {
        guard let trigger = activeQuery(in: text, minQueryLength: minQueryLength) else {
            return text
        }
        return splice(
            emoji: emoji,
            into: text,
            replacing: trigger,
            appendTrailingSpace: appendTrailingSpace
        )
    }

    // MARK: - Private scanning helpers

    private static func isQueryCharacter(_ char: Character) -> Bool {
        guard let scalar = char.unicodeScalars.first, char.unicodeScalars.count == 1 else {
            return false
        }
        let v = scalar.value
        return (v >= 48 && v <= 57)   // 0-9
            || (v >= 65 && v <= 90)   // A-Z
            || (v >= 97 && v <= 122)  // a-z
            || v == 95                // _
            || v == 43                // +
            || v == 45                // -
    }

    private static func isTriggerBoundary(_ char: Character) -> Bool {
        char.isWhitespace || char == "(" || char == "[" || char == "{"
    }

    /// Left-to-right scan over `text[..<target]` tracking CommonMark fenced code blocks
    /// (```` ``` ```` / `~~~`) and inline backtick spans (matching delimiter run lengths).
    private static func isInsideCode(in text: String, at target: String.Index) -> Bool {
        var index = text.startIndex
        var inFence: (marker: Character, count: Int)? = nil
        var inlineTickCount = 0
        var atLineStart = true

        while index < target {
            if let fence = inFence {
                if atLineStart, let lineEnd = closingFenceEnd(
                    in: text,
                    from: index,
                    limit: target,
                    marker: fence.marker,
                    minCount: fence.count
                ) {
                    inFence = nil
                    index = lineEnd
                    atLineStart = true
                    continue
                }
                let ch = text[index]
                atLineStart = (ch == "\n" || ch == "\r")
                index = text.index(after: index)
                continue
            }

            if inlineTickCount == 0, atLineStart, let opening = openingFence(in: text, from: index, limit: target) {
                inFence = (opening.marker, opening.count)
                index = opening.lineEnd
                atLineStart = true
                continue
            }

            let ch = text[index]
            if ch == "`" {
                let runEnd = advanceWhile(in: text, from: index, limit: target, matching: "`")
                let runLength = text.distance(from: index, to: runEnd)
                if inlineTickCount == 0 {
                    inlineTickCount = runLength
                } else if inlineTickCount == runLength {
                    inlineTickCount = 0
                }
                index = runEnd
                atLineStart = false
                continue
            }

            atLineStart = (ch == "\n" || ch == "\r")
            index = text.index(after: index)
        }

        return inFence != nil || inlineTickCount > 0
    }

    private static func advanceWhile(
        in text: String,
        from start: String.Index,
        limit: String.Index,
        matching char: Character
    ) -> String.Index {
        var cursor = start
        while cursor < limit, text[cursor] == char {
            cursor = text.index(after: cursor)
        }
        return cursor
    }

    private static func skipLeadingIndent(
        in text: String,
        from start: String.Index,
        limit: String.Index
    ) -> String.Index {
        var cursor = start
        var spaces = 0
        while cursor < limit, text[cursor] == " ", spaces < 3 {
            cursor = text.index(after: cursor)
            spaces += 1
        }
        return cursor
    }

    private static func openingFence(
        in text: String,
        from start: String.Index,
        limit: String.Index
    ) -> (marker: Character, count: Int, lineEnd: String.Index)? {
        let markerStart = skipLeadingIndent(in: text, from: start, limit: limit)
        guard markerStart < limit else { return nil }
        let marker = text[markerStart]
        guard marker == "`" || marker == "~" else { return nil }

        let runEnd = advanceWhile(in: text, from: markerStart, limit: limit, matching: marker)
        let count = text.distance(from: markerStart, to: runEnd)
        guard count >= 3 else { return nil }

        // Advance to end of line. Per CommonMark, a backtick fence info string cannot contain backticks
        // (otherwise ```` ```code``` ```` is an inline code span, not a fenced block).
        var cursor = runEnd
        while cursor < limit {
            let ch = text[cursor]
            if ch == "\n" || ch == "\r" {
                return (marker, count, text.index(after: cursor))
            }
            if marker == "`" && ch == "`" {
                return nil
            }
            cursor = text.index(after: cursor)
        }
        return (marker, count, limit)
    }

    private static func closingFenceEnd(
        in text: String,
        from start: String.Index,
        limit: String.Index,
        marker: Character,
        minCount: Int
    ) -> String.Index? {
        let markerStart = skipLeadingIndent(in: text, from: start, limit: limit)
        guard markerStart < limit, text[markerStart] == marker else { return nil }

        let runEnd = advanceWhile(in: text, from: markerStart, limit: limit, matching: marker)
        let count = text.distance(from: markerStart, to: runEnd)
        guard count >= minCount else { return nil }

        var cursor = runEnd
        while cursor < limit {
            let ch = text[cursor]
            if ch == "\n" || ch == "\r" {
                return text.index(after: cursor)
            }
            if ch != " " && ch != "\t" {
                return nil
            }
            cursor = text.index(after: cursor)
        }
        return limit
    }
}
