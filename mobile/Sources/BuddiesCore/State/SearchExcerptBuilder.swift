import Foundation

/// A context-windowed search excerpt with non-overlapping highlight ranges valid in `text`.
public struct SearchExcerpt: Sendable, Equatable {
    public let text: String
    public let highlightRanges: [Range<String.Index>]
    public let wasTrimmedLeading: Bool
    public let wasTrimmedTrailing: Bool

    public init(
        text: String,
        highlightRanges: [Range<String.Index>] = [],
        wasTrimmedLeading: Bool = false,
        wasTrimmedTrailing: Bool = false
    ) {
        self.text = text
        self.highlightRanges = highlightRanges
        self.wasTrimmedLeading = wasTrimmedLeading
        self.wasTrimmedTrailing = wasTrimmedTrailing
    }

    /// Matched substrings extracted from `highlightRanges`, in display order.
    public var matchedSubstrings: [String] {
        highlightRanges.map { String(text[$0]) }
    }
}

/// Pure, `Sendable` context-windowed excerpt and prefix/stem highlight engine matching
/// `client/src/components/buddies/search-excerpt.ts`.
public enum SearchExcerptBuilder: Sendable {
    public static let defaultMaxLength = 240
    public static let minimumTermLength = 2

    private static let suffixes = ["ing", "ed", "es", "s"]

    /// Extracts plain searchable terms from a query: ignores `OR`, `@author`, `-exclusion`,
    /// quote marks, and tokens shorter than `minimumTermLength`.
    public static func searchTerms(from query: String) -> [String] {
        var seen = Set<String>()
        var terms: [String] = []
        for raw in query.split(whereSeparator: \.isWhitespace) {
            let word = String(raw)
            if word == "OR" || word.hasPrefix("@") || word.hasPrefix("-") {
                continue
            }
            let cleaned = word.replacingOccurrences(of: "\"", with: "").lowercased()
            guard cleaned.count >= minimumTermLength else { continue }
            if seen.insert(cleaned).inserted {
                terms.append(cleaned)
            }
        }
        return terms
    }

    /// Matches `search-excerpt.ts`: `"posts"` → `"post"`, `"marketing"` → `"market"`.
    /// Never stems a word below 4 characters.
    public static func stem(_ word: String) -> String {
        for suffix in suffixes {
            if word.hasSuffix(suffix) && word.count - suffix.count >= 4 {
                return String(word.dropLast(suffix.count))
            }
        }
        return word
    }

    /// Centers a window of roughly `maxLength` characters around the earliest matching
    /// prefix/stem token, trims cleanly at word boundaries with Unicode ellipses, and returns
    /// non-overlapping highlight ranges valid inside the resulting `text`.
    public static func build(
        text: String,
        query: String,
        maxLength: Int = defaultMaxLength
    ) -> SearchExcerpt {
        let normalized = collapseWhitespace(text)
        guard !normalized.isEmpty else {
            return SearchExcerpt(text: "")
        }

        let safeMaxLength = max(24, maxLength)
        let stems = uniqueStems(from: query)
        let sourceMatches = stems.isEmpty ? [] : findMatches(in: normalized, stems: stems)

        let windowResult: (text: String, trimmedLeading: Bool, trimmedTrailing: Bool)
        if normalized.count <= safeMaxLength {
            windowResult = (normalized, false, false)
        } else {
            windowResult = sliceWindow(
                from: normalized,
                firstMatch: sourceMatches.first,
                maxLength: safeMaxLength
            )
        }

        let finalMatches = stems.isEmpty ? [] : findMatches(in: windowResult.text, stems: stems)
        return SearchExcerpt(
            text: windowResult.text,
            highlightRanges: finalMatches,
            wasTrimmedLeading: windowResult.trimmedLeading,
            wasTrimmedTrailing: windowResult.trimmedTrailing
        )
    }

    /// Convenience helper returning all highlight ranges for an already-windowed string.
    public static func highlightRanges(in text: String, query: String) -> [Range<String.Index>] {
        let stems = uniqueStems(from: query)
        guard !text.isEmpty, !stems.isEmpty else { return [] }
        return findMatches(in: text, stems: stems)
    }

    // MARK: - Internals

    private static func collapseWhitespace(_ text: String) -> String {
        text
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    private static func uniqueStems(from query: String) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for term in searchTerms(from: query) {
            let folded = fold(stem(term))
            guard folded.count >= minimumTermLength else { continue }
            if seen.insert(folded).inserted {
                result.append(folded)
            }
        }
        // Prefer longer stems first when multiple stems share a start index.
        return result.sorted { $0.count > $1.count }
    }

    private static func fold(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }

    private static func isWordCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber
    }

    /// Scans `text` for non-overlapping word-start matches whose folded prefix starts with any
    /// stem in `stems`, extending each match to the end of its contiguous word.
    private static func findMatches(in text: String, stems: [String]) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        var index = text.startIndex

        while index < text.endIndex {
            let ch = text[index]
            let isStartOfWord: Bool
            if !isWordCharacter(ch) {
                isStartOfWord = false
            } else if index == text.startIndex {
                isStartOfWord = true
            } else {
                let prev = text.index(before: index)
                isStartOfWord = !isWordCharacter(text[prev])
            }

            if isStartOfWord {
                // Find the full word span `[index, wordEnd)`.
                var wordEnd = text.index(after: index)
                while wordEnd < text.endIndex, isWordCharacter(text[wordEnd]) {
                    wordEnd = text.index(after: wordEnd)
                }

                let word = String(text[index..<wordEnd])
                let foldedWord = fold(word)
                if stems.contains(where: { foldedWord.hasPrefix($0) }) {
                    ranges.append(index..<wordEnd)
                    index = wordEnd
                    continue
                }
                index = wordEnd
                continue
            }

            index = text.index(after: index)
        }

        return ranges
    }

    private static func sliceWindow(
        from text: String,
        firstMatch: Range<String.Index>?,
        maxLength: Int
    ) -> (text: String, trimmedLeading: Bool, trimmedTrailing: Bool) {
        let totalCount = text.count
        let startOffset: Int
        if let firstMatch {
            let matchOffset = text.distance(from: text.startIndex, to: firstMatch.lowerBound)
            let desiredLead = maxLength / 3
            let rawStart = max(0, matchOffset - desiredLead)
            startOffset = min(rawStart, max(0, totalCount - maxLength))
        } else {
            startOffset = 0
        }

        var startIndex = text.index(text.startIndex, offsetBy: startOffset)
        var endIndex = text.index(startIndex, offsetBy: min(maxLength, totalCount - startOffset))

        // Trim forward from a mid-word start to the next word boundary, without discarding the match.
        if startIndex > text.startIndex {
            let limitIndex = firstMatch?.lowerBound ?? endIndex
            var candidate = startIndex
            let prev = text.index(before: candidate)
            if isWordCharacter(text[candidate]) && isWordCharacter(text[prev]) {
                while candidate < limitIndex && isWordCharacter(text[candidate]) {
                    candidate = text.index(after: candidate)
                }
                while candidate < limitIndex && candidate < endIndex && text[candidate].isWhitespace {
                    candidate = text.index(after: candidate)
                }
                if candidate < limitIndex && candidate < endIndex {
                    startIndex = candidate
                }
            } else {
                while startIndex < limitIndex && startIndex < endIndex && text[startIndex].isWhitespace {
                    startIndex = text.index(after: startIndex)
                }
            }
        }

        // Trim backward from a mid-word end to the previous word boundary, without clipping the match.
        if endIndex < text.endIndex {
            let minEnd = firstMatch?.upperBound ?? startIndex
            var candidate = endIndex
            let prev = text.index(before: candidate)
            if isWordCharacter(text[candidate]) && isWordCharacter(text[prev]) {
                while candidate > minEnd {
                    let before = text.index(before: candidate)
                    if !isWordCharacter(text[before]) {
                        break
                    }
                    candidate = before
                }
                if candidate > minEnd {
                    endIndex = candidate
                }
            }
            while endIndex > minEnd && endIndex > startIndex {
                let before = text.index(before: endIndex)
                if !text[before].isWhitespace {
                    break
                }
                endIndex = before
            }
        }

        // Final trim of outer punctuation/whitespace if trimming left trailing spaces.
        while startIndex < endIndex && text[startIndex].isWhitespace {
            startIndex = text.index(after: startIndex)
        }
        while endIndex > startIndex && text[text.index(before: endIndex)].isWhitespace {
            endIndex = text.index(before: endIndex)
        }

        let trimmedLeading = startIndex > text.startIndex
        let trimmedTrailing = endIndex < text.endIndex
        let core = String(text[startIndex..<endIndex])
        let decorated = "\(trimmedLeading ? "…" : "")\(core)\(trimmedTrailing ? "…" : "")"
        return (decorated, trimmedLeading, trimmedTrailing)
    }
}
