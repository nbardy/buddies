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

/// Desktop-unified `@mention` picker tray (`.channel-composer-picker` in
/// `ChannelComposer.css`) displayed above the composer when typing `@...`.
public struct MentionAutocompleteBar: View {
    @Environment(\.buddiesTheme) private var theme

    public let query: String
    public let buddies: [Buddy]
    public let onSelect: (Buddy) -> Void

    private static let rowHeight: CGFloat = 38
    private static let maxVisibleRows = 5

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
            Group {
                if currentMatches.count <= Self.maxVisibleRows {
                    pickerRows(currentMatches)
                } else {
                    ScrollView(.vertical, showsIndicators: true) {
                        pickerRows(currentMatches)
                    }
                    .frame(height: Self.rowHeight * CGFloat(Self.maxVisibleRows) + 12)
                }
            }
            .padding(5)
            .buddiesElevation(
                .level3,
                cornerRadius: 11,
                showBorder: true,
                borderColor: theme.borderDefault,
                specularTop: true
            )
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    private func pickerRows(_ currentMatches: [Buddy]) -> some View {
        LazyVStack(spacing: 2) {
            ForEach(currentMatches) { buddy in
                Button {
                    Haptics.impact(.light)
                    onSelect(buddy)
                } label: {
                    MentionRow(buddy: buddy)
                }
                .buttonStyle(MentionRowButtonStyle())
                .accessibilityLabel(
                    buddy.role.isEmpty
                        ? "Mention \(buddy.name)"
                        : "Mention \(buddy.name), \(buddy.role)"
                )
                .accessibilityHint("Inserts Buddy mention token")
            }
        }
    }
}

private struct MentionRow: View {
    @Environment(\.buddiesTheme) private var theme
    let buddy: Buddy

    var body: some View {
        HStack(spacing: 10) {
            AvatarView(buddy: buddy, size: 24)

            Text(buddy.name)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(theme.textBright)
                .lineLimit(1)

            if !buddy.role.isEmpty {
                // Desktop ChannelComposer.css uses 72% primary ink for >=4.5:1 on elevSurface3.
                Text(buddy.role)
                    .font(.system(size: 12))
                    .foregroundStyle(theme.textPrimary.opacity(0.72))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .frame(height: 36)
        .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
}

private struct MentionRowButtonStyle: ButtonStyle {
    @Environment(\.buddiesTheme) private var theme
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                backgroundColor(isPressed: configuration.isPressed),
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
            .scaleEffect(configuration.isPressed ? 0.985 : 1.0)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
            .animation(.easeOut(duration: 0.1), value: isHovered)
            #if os(macOS) || os(iOS)
            .onHover { hovering in
                isHovered = hovering
            }
            #endif
    }

    private func backgroundColor(isPressed: Bool) -> Color {
        if isPressed {
            return theme.user.opacity(0.24)
        }
        if isHovered {
            return theme.user.opacity(0.14)
        }
        return .clear
    }
}
