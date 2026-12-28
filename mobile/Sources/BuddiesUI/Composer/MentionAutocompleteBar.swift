import BuddiesWire
import SwiftUI

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Pure helpers for `@mention` detection, ranking, and wire-format insertion.
///
/// Exact server wire format verified in `crates/unleashd-server/src/buddies_mentions.rs`:
/// `[@<Name without [ or ]>](buddy:<id>)`
public enum MentionParser {
    public static let maxQueryLength = 40

    /// Formats a Buddy into the exact markdown link token expected by the Buddies server.
    public static func token(for buddy: Buddy) -> String {
        let sanitizedName = buddy.name
            .replacingOccurrences(of: "[", with: "")
            .replacingOccurrences(of: "]", with: "")
        return "[@\(sanitizedName)](buddy:\(buddy.id))"
    }

    /// Finds an active `@query` at the end of `text` (start of string or preceded by whitespace,
    /// up to `maxQueryLength` characters with no newline). Already-resolved tokens such as
    /// `[@Name](buddy:id)` are preceded by `[` and therefore never re-trigger.
    public static func activeMentionQuery(in text: String) -> (query: String, range: Range<String.Index>)? {
        guard let atIndex = text.lastIndex(of: "@") else { return nil }

        if atIndex > text.startIndex {
            let prevIndex = text.index(before: atIndex)
            guard text[prevIndex].isWhitespace else { return nil }
        }

        let afterAt = text.index(after: atIndex)
        let querySlice = text[afterAt..<text.endIndex]
        if querySlice.count > maxQueryLength { return nil }
        if querySlice.contains(where: { $0 == "\n" || $0 == "\r" }) { return nil }
        if querySlice.contains("](buddy:") { return nil }

        return (query: String(querySlice), range: atIndex..<text.endIndex)
    }

    /// Inserts a Buddy mention token (followed by a trailing space) replacing the active
    /// `@query` if present, or appending cleanly to `text` otherwise.
    public static func insertMention(buddy: Buddy, into text: String) -> String {
        let replacement = "\(token(for: buddy)) "
        if let active = activeMentionQuery(in: text) {
            var updated = text
            updated.replaceSubrange(active.range, with: replacement)
            return updated
        }
        if text.isEmpty {
            return replacement
        }
        let needsSpace = text.last.map { !$0.isWhitespace } ?? false
        return needsSpace ? "\(text) \(replacement)" : "\(text)\(replacement)"
    }

    /// Subsequence fuzzy match matching `client/src/components/buddies/channel-text.ts`.
    /// Higher scores favor word starts and consecutive runs. Returns `nil` if not a subsequence.
    public static func fuzzyScore(query: String, text: String) -> Double? {
        let needle = query.lowercased().filter { !$0.isWhitespace }
        let haystack = Array(text.lowercased())
        if needle.isEmpty { return 0 }

        var score = 0.0
        var previous = -2
        var position = 0

        for char in needle {
            guard let found = haystack[position...].firstIndex(of: char) else {
                return nil
            }
            let atWordStart = found == 0 || isWordBoundary(haystack[found - 1])
            score += (found == previous + 1) ? 6.0 : 1.0
            if atWordStart { score += 8.0 }
            if found == 0 { score += 4.0 }
            previous = found
            position = found + 1
        }

        return score - Double(haystack.count) * 0.05
    }

    /// Filters out archived Buddies and returns up to `limit` best matches for `query`.
    public static func matchingBuddies(query: String, in buddies: [Buddy], limit: Int = 8) -> [Buddy] {
        let scored: [(buddy: Buddy, score: Double)] = buddies.compactMap { buddy in
            guard !buddy.isArchived else { return nil }
            if let nameScore = fuzzyScore(query: query, text: buddy.name) {
                return (buddy, nameScore)
            }
            if let slugScore = fuzzyScore(query: query, text: buddy.slug) {
                return (buddy, slugScore - 2.0)
            }
            return nil
        }

        return scored
            .sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.buddy.name.localizedCaseInsensitiveCompare(rhs.buddy.name) == .orderedAscending
            }
            .prefix(limit)
            .map(\.buddy)
    }

    private static func isWordBoundary(_ char: Character) -> Bool {
        char.isWhitespace || char == "_" || char == "-" || char == "/" || char == "." || char == ":"
    }
}

/// Horizontal scrollable pill strip shown above the composer when typing `@...`.
public struct MentionAutocompleteBar: View {
    public let query: String
    public let buddies: [Buddy]
    public let onSelect: (Buddy) -> Void

    public init(
        query: String,
        buddies: [Buddy],
        onSelect: @escaping (Buddy) -> Void
    ) {
        self.query = query
        self.buddies = buddies
        self.onSelect = onSelect
    }

    private var matches: [Buddy] {
        MentionParser.matchingBuddies(query: query, in: buddies)
    }

    public var body: some View {
        let currentMatches = matches
        if !currentMatches.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 8) {
                    ForEach(currentMatches) { buddy in
                        Button {
                            #if os(iOS)
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            #endif
                            onSelect(buddy)
                        } label: {
                            MentionPill(buddy: buddy)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(
                            buddy.role.isEmpty
                                ? "Mention \(buddy.name)"
                                : "Mention \(buddy.name), \(buddy.role)"
                        )
                        .accessibilityHint("Inserts Buddy mention token")
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            }
            .frame(maxHeight: 54)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

private struct MentionPill: View {
    let buddy: Buddy

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(Self.badgeColor(for: buddy.id))
                .frame(width: 28, height: 28)
                .overlay {
                    Text(Self.initials(for: buddy.name))
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                }

            VStack(alignment: .leading, spacing: 1) {
                Text(buddy.name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                if !buddy.role.isEmpty {
                    Text(buddy.role)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.leading, 6)
        .padding(.trailing, 12)
        .padding(.vertical, 5)
        .background(Self.pillBackground, in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(Self.pillBorder, lineWidth: 0.75)
        )
    }

    private static var pillBackground: Color {
        #if os(iOS)
        Color(uiColor: .secondarySystemGroupedBackground)
        #elseif os(macOS)
        Color(nsColor: .controlBackgroundColor)
        #else
        Color.secondary.opacity(0.12)
        #endif
    }

    private static var pillBorder: Color {
        #if os(iOS)
        Color(uiColor: .separator).opacity(0.5)
        #elseif os(macOS)
        Color(nsColor: .separatorColor).opacity(0.55)
        #else
        Color.secondary.opacity(0.3)
        #endif
    }

    private static func initials(for name: String) -> String {
        let parts = name
            .split(whereSeparator: { $0.isWhitespace || $0 == "_" || $0 == "-" })
            .prefix(2)
        let letters = parts.compactMap { $0.first.map(String.init) }.joined()
        if !letters.isEmpty {
            return letters.uppercased()
        }
        return String(name.prefix(2)).uppercased()
    }

    private static let palette: [Color] = [
        Color(red: 0.23, green: 0.45, blue: 0.78),
        Color(red: 0.16, green: 0.56, blue: 0.53),
        Color(red: 0.56, green: 0.36, blue: 0.72),
        Color(red: 0.74, green: 0.42, blue: 0.22),
        Color(red: 0.26, green: 0.55, blue: 0.36),
        Color(red: 0.72, green: 0.30, blue: 0.46),
        Color(red: 0.35, green: 0.42, blue: 0.74),
        Color(red: 0.62, green: 0.49, blue: 0.19),
    ]

    private static func badgeColor(for seed: String) -> Color {
        var hash: UInt64 = 5381
        for byte in seed.utf8 {
            hash = ((hash << 5) &+ hash) &+ UInt64(byte)
        }
        return palette[Int(hash % UInt64(palette.count))]
    }
}
