import Foundation
import SwiftUI

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

// MARK: - Cross-Platform Clipboard Helper

public struct ClipboardHelper {
    @MainActor
    public static func copy(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.string = text
        #elseif os(macOS)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        #endif
    }
}

// MARK: - Block AST

public enum MarkdownBlock: Sendable, Equatable, Identifiable {
    case heading(id: Int, level: Int, text: String)
    case paragraph(id: Int, text: String)
    case codeBlock(id: Int, language: String?, code: String)
    case quote(id: Int, text: String)
    case bulletList(id: Int, items: [String])
    case orderedList(id: Int, items: [(number: Int, text: String)])
    case image(id: Int, alt: String, source: String)
    case divider(id: Int)

    public var id: Int {
        switch self {
        case .heading(let id, _, _),
             .paragraph(let id, _),
             .codeBlock(let id, _, _),
             .quote(let id, _),
             .bulletList(let id, _),
             .orderedList(let id, _),
             .image(let id, _, _),
             .divider(let id):
            return id
        }
    }

    public static func == (lhs: MarkdownBlock, rhs: MarkdownBlock) -> Bool {
        switch (lhs, rhs) {
        case (.heading(let lId, let lLevel, let lText), .heading(let rId, let rLevel, let rText)):
            return lId == rId && lLevel == rLevel && lText == rText
        case (.paragraph(let lId, let lText), .paragraph(let rId, let rText)):
            return lId == rId && lText == rText
        case (.codeBlock(let lId, let lLang, let lCode), .codeBlock(let rId, let rLang, let rCode)):
            return lId == rId && lLang == rLang && lCode == rCode
        case (.quote(let lId, let lText), .quote(let rId, let rText)):
            return lId == rId && lText == rText
        case (.bulletList(let lId, let lItems), .bulletList(let rId, let rItems)):
            return lId == rId && lItems == rItems
        case (.orderedList(let lId, let lItems), .orderedList(let rId, let rItems)):
            guard lId == rId, lItems.count == rItems.count else { return false }
            return zip(lItems, rItems).allSatisfy { $0.0.number == $0.1.number && $0.0.text == $0.1.text }
        case (.image(let lId, let lAlt, let lSrc), .image(let rId, let rAlt, let rSrc)):
            return lId == rId && lAlt == rAlt && lSrc == rSrc
        case (.divider(let lId), .divider(let rId)):
            return lId == rId
        default:
            return false
        }
    }
}

// MARK: - Block & Inline Parser

public enum MarkdownBlockParser {
    public static func parse(_ source: String) -> [MarkdownBlock] {
        guard !source.isEmpty else { return [] }

        let lines = normalizeLines(source)
        var blocks: [MarkdownBlock] = []
        var nextId = 0

        func emit(_ make: (Int) -> MarkdownBlock) {
            blocks.append(make(nextId))
            nextId += 1
        }

        var paragraphLines: [String] = []
        var quoteLines: [String] = []
        var bulletItems: [String] = []
        var orderedItems: [(number: Int, text: String)] = []

        func flushParagraph() {
            guard !paragraphLines.isEmpty else { return }
            let joined = paragraphLines.joined(separator: "\n")
            paragraphLines.removeAll(keepingCapacity: true)
            if !joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                emit { .paragraph(id: $0, text: joined) }
            }
        }

        func flushQuote() {
            guard !quoteLines.isEmpty else { return }
            let joined = quoteLines.joined(separator: "\n")
            quoteLines.removeAll(keepingCapacity: true)
            emit { .quote(id: $0, text: joined) }
        }

        func flushBulletList() {
            guard !bulletItems.isEmpty else { return }
            let items = bulletItems
            bulletItems.removeAll(keepingCapacity: true)
            emit { .bulletList(id: $0, items: items) }
        }

        func flushOrderedList() {
            guard !orderedItems.isEmpty else { return }
            let items = orderedItems
            orderedItems.removeAll(keepingCapacity: true)
            emit { .orderedList(id: $0, items: items) }
        }

        func flushAll() {
            flushParagraph()
            flushQuote()
            flushBulletList()
            flushOrderedList()
        }

        var index = 0
        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // 1. Fenced code block (handles unclosed fences gracefully during streaming)
            if let fence = parseFenceOpening(trimmed) {
                flushAll()
                var codeLines: [String] = []
                index += 1
                while index < lines.count {
                    let candidate = lines[index]
                    let candidateTrimmed = candidate.trimmingCharacters(in: .whitespaces)
                    if isFenceClosing(candidateTrimmed, char: fence.char, minCount: fence.count) {
                        index += 1
                        break
                    }
                    codeLines.append(candidate)
                    index += 1
                }
                let code = codeLines.joined(separator: "\n")
                emit { .codeBlock(id: $0, language: fence.language, code: code) }
                continue
            }

            // 2. Blank line
            if trimmed.isEmpty {
                flushAll()
                index += 1
                continue
            }

            // 3. Divider / horizontal rule
            if isDivider(trimmed) {
                flushAll()
                emit { .divider(id: $0) }
                index += 1
                continue
            }

            // 4. Heading
            if let heading = parseHeading(trimmed) {
                flushAll()
                emit { .heading(id: $0, level: heading.level, text: heading.text) }
                index += 1
                continue
            }

            // 5. Standalone image
            if let image = parseStandaloneImage(trimmed) {
                flushAll()
                emit { .image(id: $0, alt: image.alt, source: image.source) }
                index += 1
                continue
            }

            // 6. Blockquote
            if let quoteContent = parseQuoteLine(trimmed) {
                flushParagraph()
                flushBulletList()
                flushOrderedList()
                quoteLines.append(quoteContent)
                index += 1
                continue
            }

            // 7. Unordered bullet list
            if let item = parseBulletItem(line) {
                flushParagraph()
                flushQuote()
                flushOrderedList()
                bulletItems.append(item)
                index += 1
                continue
            }

            // 8. Ordered list
            if let item = parseOrderedItem(line) {
                flushParagraph()
                flushQuote()
                flushBulletList()
                orderedItems.append(item)
                index += 1
                continue
            }

            // 9. Paragraph line
            flushQuote()
            flushBulletList()
            flushOrderedList()
            paragraphLines.append(line)
            index += 1
        }

        flushAll()
        return blocks
    }

    public static func renderInline(_ text: String) -> AttributedString {
        renderInline(text, theme: nil)
    }

    public static func renderInline(_ text: String, theme: ResolvedTheme?) -> AttributedString {
        guard !text.isEmpty else { return AttributedString() }

        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible
        )

        var attributed: AttributedString
        if let parsed = try? AttributedString(markdown: text, options: options) {
            attributed = parsed
        } else {
            attributed = AttributedString(text)
        }

        var mentionUpdates: [(Range<AttributedString.Index>, InlinePresentationIntent)] = []
        var codeRanges: [Range<AttributedString.Index>] = []
        var linkRanges: [Range<AttributedString.Index>] = []

        for run in attributed.runs {
            if let link = run.link {
                if link.scheme?.lowercased() == "buddy" {
                    var intent = run.inlinePresentationIntent ?? []
                    intent.insert(.stronglyEmphasized)
                    mentionUpdates.append((run.range, intent))
                } else {
                    linkRanges.append(run.range)
                }
            } else if run.inlinePresentationIntent?.contains(.code) == true {
                codeRanges.append(run.range)
            }
        }

        let codeBg = theme?.rawTextBright.withAlpha(0.11).color ?? Color.primary.opacity(0.08)
        let linkFg = theme?.user ?? Color.accentColor
        let mentionFg = theme?.textBright ?? Color.accentColor
        let mentionBg = theme?.userSoft ?? Color.accentColor.opacity(0.18)

        for range in codeRanges {
            attributed[range].backgroundColor = codeBg
            if let theme {
                attributed[range].foregroundColor = theme.textEmphasis
            }
        }

        for range in linkRanges {
            attributed[range].foregroundColor = linkFg
        }

        for (range, intent) in mentionUpdates {
            attributed[range].foregroundColor = mentionFg
            attributed[range].backgroundColor = mentionBg
            attributed[range].inlinePresentationIntent = intent
        }

        return attributed
    }

    public static func shouldCollapse(
        _ source: String,
        lineThreshold: Int = 14,
        charThreshold: Int = 900
    ) -> Bool {
        if source.count > charThreshold {
            return true
        }
        guard !source.isEmpty else { return false }
        return normalizeLines(source).count > lineThreshold
    }

    public static func previewText(_ source: String, maxChars: Int = 520) -> String {
        guard maxChars > 0 else { return "" }
        guard !source.isEmpty else { return "" }

        let maxPreviewLines = 10
        let lines = normalizeLines(source)
        let needsLineTrim = lines.count > maxPreviewLines
        let needsCharTrim = source.count > maxChars

        guard needsLineTrim || needsCharTrim else {
            return source
        }

        var candidate = needsLineTrim
            ? lines.prefix(maxPreviewLines).joined(separator: "\n")
            : source

        if candidate.count > maxChars {
            let cutoff = candidate.index(candidate.startIndex, offsetBy: maxChars)
            let prefix = candidate[..<cutoff]
            let minimumWordBreak = Int(Double(maxChars) * 0.6)

            if let breakIndex = prefix.lastIndex(where: { $0.isWhitespace || $0.isNewline }),
               prefix.distance(from: prefix.startIndex, to: breakIndex) >= minimumWordBreak {
                candidate = String(prefix[..<breakIndex])
            } else {
                candidate = String(prefix)
            }
        }

        candidate = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty else { return "…" }

        // Close any unclosed fenced code block so collapsed previews render cleanly.
        if let openFence = unclosedFence(in: candidate) {
            candidate += "\n" + String(repeating: openFence.char, count: openFence.count)
        }

        return candidate + "\n…"
    }

    // MARK: - Line Helpers

    private struct FenceInfo {
        let char: Character
        let count: Int
        let language: String?
    }

    private static func normalizeLines(_ source: String) -> [String] {
        source
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
    }

    private static func parseFenceOpening(_ trimmed: String) -> FenceInfo? {
        guard let first = trimmed.first, first == "`" || first == "~" else {
            return nil
        }

        var count = 0
        var idx = trimmed.startIndex
        while idx < trimmed.endIndex, trimmed[idx] == first {
            count += 1
            idx = trimmed.index(after: idx)
        }
        guard count >= 3 else { return nil }

        let rest = trimmed[idx...].trimmingCharacters(in: .whitespaces)
        // Backtick info strings cannot contain backticks (CommonMark inline code rule).
        if first == "`", rest.contains("`") {
            return nil
        }

        let language: String?
        if rest.isEmpty {
            language = nil
        } else {
            let token = rest.split(whereSeparator: { $0.isWhitespace }).first.map(String.init)
            language = token?.isEmpty == false ? token : nil
        }

        return FenceInfo(char: first, count: count, language: language)
    }

    private static func isFenceClosing(_ trimmed: String, char: Character, minCount: Int) -> Bool {
        guard let first = trimmed.first, first == char else { return false }

        var count = 0
        var idx = trimmed.startIndex
        while idx < trimmed.endIndex, trimmed[idx] == char {
            count += 1
            idx = trimmed.index(after: idx)
        }
        guard count >= minCount else { return false }

        return trimmed[idx...].allSatisfy(\.isWhitespace)
    }

    private static func unclosedFence(in text: String) -> FenceInfo? {
        var open: FenceInfo?
        for line in normalizeLines(text) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let current = open {
                if isFenceClosing(trimmed, char: current.char, minCount: current.count) {
                    open = nil
                }
            } else if let opened = parseFenceOpening(trimmed) {
                open = opened
            }
        }
        return open
    }

    private static func isDivider(_ trimmed: String) -> Bool {
        let nonSpace = trimmed.filter { $0 != " " && $0 != "\t" }
        guard nonSpace.count >= 3, let marker = nonSpace.first else { return false }
        guard marker == "-" || marker == "*" || marker == "_" else { return false }
        return nonSpace.allSatisfy { $0 == marker }
    }

    private static func parseHeading(_ trimmed: String) -> (level: Int, text: String)? {
        guard trimmed.first == "#" else { return nil }

        var level = 0
        var idx = trimmed.startIndex
        while idx < trimmed.endIndex, trimmed[idx] == "#" {
            level += 1
            idx = trimmed.index(after: idx)
        }
        guard (1...6).contains(level) else { return nil }

        if idx == trimmed.endIndex {
            return (level, "")
        }
        guard trimmed[idx] == " " || trimmed[idx] == "\t" else {
            return nil
        }

        var content = trimmed[idx...].trimmingCharacters(in: .whitespaces)

        // Strip optional closing ATX hashes when preceded by whitespace.
        var end = content.endIndex
        while end > content.startIndex, content[content.index(before: end)] == "#" {
            end = content.index(before: end)
        }
        if end < content.endIndex {
            if end == content.startIndex {
                content = ""
            } else if content[content.index(before: end)].isWhitespace {
                content = content[..<end].trimmingCharacters(in: .whitespaces)
            }
        }

        return (level, content)
    }

    private static func parseQuoteLine(_ trimmed: String) -> String? {
        guard trimmed.first == ">" else { return nil }
        let after = trimmed.index(after: trimmed.startIndex)
        guard after < trimmed.endIndex else { return "" }
        if trimmed[after] == " " {
            return String(trimmed[trimmed.index(after: after)...])
        }
        return String(trimmed[after...])
    }

    private static func parseBulletItem(_ line: String) -> String? {
        let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
        guard let first = trimmed.first, first == "-" || first == "*" || first == "+" else {
            return nil
        }
        let afterMarker = trimmed.index(after: trimmed.startIndex)
        guard afterMarker < trimmed.endIndex, trimmed[afterMarker] == " " || trimmed[afterMarker] == "\t" else {
            return nil
        }
        return trimmed[trimmed.index(after: afterMarker)...].trimmingCharacters(in: .whitespaces)
    }

    private static func parseOrderedItem(_ line: String) -> (number: Int, text: String)? {
        let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
        var digitEnd = trimmed.startIndex
        var digitCount = 0

        while digitEnd < trimmed.endIndex, trimmed[digitEnd].isNumber, trimmed[digitEnd].isASCII {
            digitCount += 1
            if digitCount > 9 { return nil }
            digitEnd = trimmed.index(after: digitEnd)
        }

        guard digitCount > 0, digitEnd < trimmed.endIndex else { return nil }
        let delimiter = trimmed[digitEnd]
        guard delimiter == "." || delimiter == ")" else { return nil }

        let afterDelimiter = trimmed.index(after: digitEnd)
        guard afterDelimiter < trimmed.endIndex, trimmed[afterDelimiter] == " " || trimmed[afterDelimiter] == "\t" else {
            return nil
        }
        guard let number = Int(trimmed[..<digitEnd]) else { return nil }

        let text = trimmed[trimmed.index(after: afterDelimiter)...].trimmingCharacters(in: .whitespaces)
        return (number, text)
    }

    private static func parseStandaloneImage(_ trimmed: String) -> (alt: String, source: String)? {
        guard trimmed.hasPrefix("![") else { return nil }

        var idx = trimmed.index(trimmed.startIndex, offsetBy: 2)
        let altStart = idx
        var bracketDepth = 1
        var isEscaped = false

        while idx < trimmed.endIndex {
            let ch = trimmed[idx]
            if isEscaped {
                isEscaped = false
            } else if ch == "\\" {
                isEscaped = true
            } else if ch == "[" {
                bracketDepth += 1
            } else if ch == "]" {
                bracketDepth -= 1
                if bracketDepth == 0 {
                    break
                }
            }
            idx = trimmed.index(after: idx)
        }

        guard bracketDepth == 0, idx < trimmed.endIndex else { return nil }
        let alt = String(trimmed[altStart..<idx])

        let openParen = trimmed.index(after: idx)
        guard openParen < trimmed.endIndex, trimmed[openParen] == "(" else { return nil }

        var srcIdx = trimmed.index(after: openParen)
        while srcIdx < trimmed.endIndex, trimmed[srcIdx].isWhitespace {
            srcIdx = trimmed.index(after: srcIdx)
        }
        guard srcIdx < trimmed.endIndex else { return nil }

        let source: String
        if trimmed[srcIdx] == "<" {
            let start = trimmed.index(after: srcIdx)
            guard let closeAngle = trimmed[start...].firstIndex(of: ">") else { return nil }
            source = String(trimmed[start..<closeAngle])
            srcIdx = trimmed.index(after: closeAngle)
        } else {
            let start = srcIdx
            var parenDepth = 0
            while srcIdx < trimmed.endIndex {
                let ch = trimmed[srcIdx]
                if ch == "(" {
                    parenDepth += 1
                } else if ch == ")" {
                    if parenDepth == 0 {
                        break
                    }
                    parenDepth -= 1
                } else if ch.isWhitespace, parenDepth == 0 {
                    break
                }
                srcIdx = trimmed.index(after: srcIdx)
            }
            guard parenDepth == 0 else { return nil }
            source = String(trimmed[start..<srcIdx])
        }

        guard !source.isEmpty else { return nil }

        // Advance past optional quoted title to matching closing parenthesis.
        while srcIdx < trimmed.endIndex, trimmed[srcIdx].isWhitespace {
            srcIdx = trimmed.index(after: srcIdx)
        }
        if srcIdx < trimmed.endIndex, trimmed[srcIdx] == "\"" || trimmed[srcIdx] == "'" {
            let quote = trimmed[srcIdx]
            srcIdx = trimmed.index(after: srcIdx)
            var escaped = false
            while srcIdx < trimmed.endIndex {
                let ch = trimmed[srcIdx]
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == quote {
                    srcIdx = trimmed.index(after: srcIdx)
                    break
                }
                srcIdx = trimmed.index(after: srcIdx)
            }
            while srcIdx < trimmed.endIndex, trimmed[srcIdx].isWhitespace {
                srcIdx = trimmed.index(after: srcIdx)
            }
        }

        guard srcIdx < trimmed.endIndex, trimmed[srcIdx] == ")" else { return nil }
        let trailing = trimmed.index(after: srcIdx)
        guard trimmed[trailing...].allSatisfy(\.isWhitespace) else { return nil }

        return (alt, source)
    }
}

// MARK: - SwiftUI Renderer

public struct MarkdownContentView: View {
    @Environment(\.buddiesTheme) private var theme

    private let markdown: String
    private let collapsible: Bool
    private let resolveMediaURL: ((String) -> URL?)?
    private let onOpenImage: ((URL, String) -> Void)?

    @State private var isExpanded = false

    public init(
        _ markdown: String,
        collapsible: Bool = false,
        resolveMediaURL: ((String) -> URL?)? = nil,
        onOpenImage: ((URL, String) -> Void)? = nil
    ) {
        self.markdown = markdown
        self.collapsible = collapsible
        self.resolveMediaURL = resolveMediaURL
        self.onOpenImage = onOpenImage
    }

    private var canCollapse: Bool {
        collapsible && MarkdownBlockParser.shouldCollapse(markdown)
    }

    private var displayedMarkdown: String {
        canCollapse && !isExpanded
            ? MarkdownBlockParser.previewText(markdown)
            : markdown
    }

    public var body: some View {
        let blocks = MarkdownBlockParser.parse(displayedMarkdown)
        let isCollapsed = canCollapse && !isExpanded

        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(blocks) { block in
                    blockView(block)
                }
            }
            .modifier(CollapsedFadeMask(active: isCollapsed))

            if canCollapse {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        isExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 5) {
                        Text(isExpanded ? "Show less" : "Show more")
                            .font(.system(size: 12.5, weight: .semibold))
                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 10, weight: .bold))
                    }
                    .foregroundStyle(theme.primary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5.5)
                    .background(theme.primarySoft, in: Capsule(style: .continuous))
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(theme.primary.opacity(0.28), lineWidth: 0.75)
                    )
                    .contentShape(Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
                .padding(.top, isCollapsed ? 0 : 2)
                .accessibilityLabel(isExpanded ? "Show less" : "Show more")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func blockView(_ block: MarkdownBlock) -> some View {
        switch block {
        case .heading(_, let level, let text):
            Text(MarkdownBlockParser.renderInline(text, theme: theme))
                .font(headingFont(for: level))
                .foregroundStyle(level >= 5 ? theme.textSecondary : theme.textBright)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .padding(.top, level <= 2 ? 4 : 2)

        case .paragraph(_, let text):
            Text(MarkdownBlockParser.renderInline(text, theme: theme))
                .font(BuddiesTheme.postBodyFont)
                .foregroundStyle(theme.textPrimary)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)

        case .codeBlock(_, let language, let code):
            MarkdownCodeBlockView(language: language, code: code)

        case .quote(_, let text):
            Text(MarkdownBlockParser.renderInline(text, theme: theme))
                .font(BuddiesTheme.postBodyFont)
                .foregroundStyle(theme.textSecondary)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 13)
                .padding(.trailing, 10)
                .padding(.vertical, 7)
                .background(
                    theme.rawTextBright.withAlpha(0.03).color,
                    in: UnevenRoundedRectangle(
                        topLeadingRadius: 2,
                        bottomLeadingRadius: 2,
                        bottomTrailingRadius: BuddiesTheme.Radius.xs,
                        topTrailingRadius: BuddiesTheme.Radius.xs,
                        style: .continuous
                    )
                )
                .overlay(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(theme.borderEmphasis)
                        .frame(width: 3)
                }

        case .bulletList(_, let items):
            VStack(alignment: .leading, spacing: 5) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    if let task = Self.parseTaskListItem(item) {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: task.isChecked ? "checkmark.square.fill" : "square")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(task.isChecked ? theme.success : theme.textMuted)
                                .frame(width: 16, alignment: .center)
                                .padding(.top, 2.5)
                                .accessibilityLabel(task.isChecked ? "Completed" : "Incomplete")

                            Text(MarkdownBlockParser.renderInline(task.text, theme: theme))
                                .font(BuddiesTheme.postBodyFont)
                                .foregroundStyle(task.isChecked ? theme.textSecondary : theme.textPrimary)
                                .lineSpacing(2.5)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                        }
                    } else {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text("•")
                                .foregroundStyle(theme.textMuted)
                                .frame(width: 12, alignment: .center)

                            Text(MarkdownBlockParser.renderInline(item, theme: theme))
                                .font(BuddiesTheme.postBodyFont)
                                .foregroundStyle(theme.textPrimary)
                                .lineSpacing(2.5)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                        }
                    }
                }
            }

        case .orderedList(_, let items):
            VStack(alignment: .leading, spacing: 5) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("\(item.number).")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(theme.textMuted)
                            .frame(minWidth: 20, alignment: .trailing)

                        Text(MarkdownBlockParser.renderInline(item.text, theme: theme))
                            .font(BuddiesTheme.postBodyFont)
                            .foregroundStyle(theme.textPrimary)
                            .lineSpacing(2.5)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                }
            }

        case .image(_, let alt, let source):
            MarkdownImageView(
                alt: alt,
                source: source,
                resolveMediaURL: resolveMediaURL,
                onOpenImage: onOpenImage
            )

        case .divider:
            Rectangle()
                .fill(theme.borderSubtle)
                .frame(height: 1)
                .padding(.vertical, 4)
        }
    }

    private func headingFont(for level: Int) -> Font {
        switch level {
        case 1: return .system(size: 19, weight: .bold)
        case 2: return .system(size: 17, weight: .bold)
        case 3: return .system(size: 15.5, weight: .bold)
        default: return .system(size: 15, weight: .semibold)
        }
    }

    private static func parseTaskListItem(_ item: String) -> (isChecked: Bool, text: String)? {
        if item.hasPrefix("[ ] ") {
            return (false, String(item.dropFirst(4)))
        }
        if item.hasPrefix("[x] ") || item.hasPrefix("[X] ") {
            return (true, String(item.dropFirst(4)))
        }
        return nil
    }
}

private struct CollapsedFadeMask: ViewModifier {
    let active: Bool

    func body(content: Content) -> some View {
        if active {
            content.mask(
                LinearGradient(
                    stops: [
                        .init(color: .black, location: 0.0),
                        .init(color: .black, location: 0.74),
                        .init(color: .black.opacity(0.15), location: 1.0),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
        } else {
            content
        }
    }
}

// MARK: - Code Block View

private struct MarkdownCodeBlockView: View {
    @Environment(\.buddiesTheme) private var theme

    let language: String?
    let code: String

    @State private var copied = false
    @State private var resetTask: Task<Void, Never>?

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: BuddiesTheme.Radius.sm, style: .continuous)

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(headerTitle)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(theme.textSecondary)
                    .lineLimit(1)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(theme.rawTextBright.withAlpha(0.06).color, in: Capsule(style: .continuous))
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(theme.borderSubtle, lineWidth: 0.5)
                    )

                Spacer(minLength: 8)

                Button(action: copyCode) {
                    HStack(spacing: 4) {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 10.5, weight: .semibold))
                            .contentTransition(.symbolEffect(.replace))
                        Text(copied ? "Copied" : "Copy")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(copied ? theme.success : theme.textSecondary)
                    .padding(.vertical, 3.5)
                    .padding(.horizontal, 8)
                    .background(
                        copied ? theme.successSoft : theme.rawTextBright.withAlpha(0.06).color,
                        in: Capsule(style: .continuous)
                    )
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(copied ? theme.success.opacity(0.42) : theme.borderSubtle, lineWidth: 0.75)
                    )
                    .contentShape(Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(copied ? "Copied" : "Copy code")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(theme.elevSurface2)

            Rectangle()
                .fill(theme.borderSubtle)
                .frame(height: 1)

            ScrollView(.horizontal, showsIndicators: true) {
                Text(code.isEmpty ? " " : code)
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(theme.textEmphasis)
                    .lineSpacing(2.5)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
            }
        }
        .background(theme.codeBackground)
        .clipShape(shape)
        .overlay {
            shape
                .strokeBorder(
                    LinearGradient(
                        stops: [
                            .init(color: theme.specularTop, location: 0.0),
                            .init(color: .clear, location: 0.22),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 1
                )
                .allowsHitTesting(false)
        }
        .overlay {
            shape
                .strokeBorder(theme.borderSubtle, lineWidth: 1)
                .allowsHitTesting(false)
        }
        .shadow(
            color: Color.black.opacity(theme.keyShadowOpacity * 0.65),
            radius: 2,
            x: 0,
            y: 1
        )
        .shadow(
            color: Color.black.opacity(theme.ambientShadowOpacity * 0.6),
            radius: 6,
            x: 0,
            y: 3
        )
        .onDisappear {
            resetTask?.cancel()
            resetTask = nil
        }
    }

    private var headerTitle: String {
        if let language, !language.trimmingCharacters(in: .whitespaces).isEmpty {
            return language.lowercased()
        }
        return "code"
    }

    private func copyCode() {
        ClipboardHelper.copy(code)
        Haptics.impact(.light)

        withAnimation(.spring(response: 0.25, dampingFraction: 0.8)) {
            copied = true
        }

        resetTask?.cancel()
        resetTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1600))
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.2)) {
                copied = false
            }
        }
    }
}

// MARK: - Inline Image View

private struct MarkdownImageView: View {
    @Environment(\.buddiesTheme) private var theme

    let alt: String
    let source: String
    let resolveMediaURL: ((String) -> URL?)?
    let onOpenImage: ((URL, String) -> Void)?

    private var resolvedURL: URL? {
        if let resolveMediaURL {
            return resolveMediaURL(source)
        }
        guard let url = URL(string: source),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return nil
        }
        return url
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let url = resolvedURL {
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let image):
                        imageView(image, url: url)
                    case .failure:
                        placeholderCard(subtitle: "Unable to load image")
                    case .empty:
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(theme.elevSurface1)
                            .frame(maxWidth: .infinity)
                            .frame(height: 140)
                            .overlay {
                                ProgressView()
                                    .tint(theme.textMuted)
                            }
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(theme.borderSubtle, lineWidth: 1)
                                    .allowsHitTesting(false)
                            )
                    @unknown default:
                        placeholderCard(subtitle: "Unable to load image")
                    }
                }
            } else {
                placeholderCard(subtitle: "Image unavailable")
            }

            if !alt.isEmpty {
                Text(alt)
                    .font(.caption)
                    .foregroundStyle(theme.textMuted)
                    .lineLimit(2)
            }
        }
    }

    @ViewBuilder
    private func imageView(_ image: Image, url: URL) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let styled = image
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(maxHeight: 360)
            .background(theme.elevSurface1, in: shape)
            .clipShape(shape)
            .overlay(
                shape
                    .strokeBorder(theme.borderSubtle, lineWidth: 1)
                    .allowsHitTesting(false)
            )
            .shadow(
                color: Color.black.opacity(theme.keyShadowOpacity * 0.6),
                radius: 3,
                x: 0,
                y: 1.5
            )
            .shadow(
                color: Color.black.opacity(theme.ambientShadowOpacity * 0.55),
                radius: 8,
                x: 0,
                y: 3
            )

        if let onOpenImage {
            Button {
                onOpenImage(url, alt)
            } label: {
                styled
            }
            .buttonStyle(.plain)
            .contentShape(shape)
            .accessibilityLabel(alt.isEmpty ? "Open image" : "Open image: \(alt)")
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            styled
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func placeholderCard(subtitle: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "photo")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(theme.textMuted)
                .frame(width: 34, height: 34)
                .background(theme.elevSurface2, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(theme.borderSubtle, lineWidth: 0.5)
                        .allowsHitTesting(false)
                )

            VStack(alignment: .leading, spacing: 2) {
                Text(alt.isEmpty ? fallbackTitle : alt)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(theme.textPrimary)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(theme.textMuted)
            }

            Spacer(minLength: 0)
        }
        .padding(12)
        .buddiesElevation(.level1, cornerRadius: 10)
    }

    private var fallbackTitle: String {
        let lastComponent = (source as NSString).lastPathComponent
        return lastComponent.isEmpty ? "Image" : lastComponent
    }
}
