import BuddiesWire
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

public enum MarkdownTableAlignment: Sendable, Equatable {
    case leading
    case center
    case trailing
}

public struct MarkdownListItem: Sendable, Equatable {
    /// Logical nesting depth starting at `0`, regardless of 2-space, 4-space, or tab indent.
    public let depth: Int
    /// Non-nil for ordered items (`1.`, `2)`), nil for unordered bullets (`-`, `*`, `+`).
    public let number: Int?
    public let text: String

    public init(depth: Int = 0, number: Int? = nil, text: String) {
        self.depth = depth
        self.number = number
        self.text = text
    }
}

public enum MarkdownInlineSegment: Sendable, Equatable {
    case text(String)
    case media(alt: String, source: String)
}

public enum MarkdownBlock: Sendable, Equatable, Identifiable {
    case heading(id: Int, level: Int, text: String)
    case paragraph(id: Int, text: String)
    case codeBlock(id: Int, language: String?, code: String)
    case quote(id: Int, text: String)
    case bulletList(id: Int, items: [MarkdownListItem])
    case orderedList(id: Int, items: [MarkdownListItem])
    case table(id: Int, headers: [String], alignments: [MarkdownTableAlignment], rows: [[String]])
    case image(id: Int, alt: String, source: String)
    case taskCard(id: Int, taskId: String, title: String)
    case divider(id: Int)

    public var id: Int {
        switch self {
        case .heading(let id, _, _),
             .paragraph(let id, _),
             .codeBlock(let id, _, _),
             .quote(let id, _),
             .bulletList(let id, _),
             .orderedList(let id, _),
             .table(let id, _, _, _),
             .image(let id, _, _),
             .taskCard(let id, _, _),
             .divider(let id):
            return id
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
        var bulletItems: [MarkdownListItem] = []
        var orderedItems: [MarkdownListItem] = []
        // Tracks leading column widths so 2-space, 4-space, and tab indents share one depth rule.
        var listIndentStack: [Int] = []

        func flushParagraph() {
            guard !paragraphLines.isEmpty else { return }
            let joined = paragraphLines.joined(separator: "\n")
            paragraphLines.removeAll(keepingCapacity: true)
            let trimmed = joined.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            // A paragraph containing only `[Title](task:<id>)` becomes a standalone card.
            if let task = parseStandaloneTaskLink(trimmed) {
                emit { .taskCard(id: $0, taskId: task.id, title: task.title) }
            } else {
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
            listIndentStack.removeAll(keepingCapacity: true)
            emit { .bulletList(id: $0, items: items) }
        }

        func flushOrderedList() {
            guard !orderedItems.isEmpty else { return }
            let items = orderedItems
            orderedItems.removeAll(keepingCapacity: true)
            listIndentStack.removeAll(keepingCapacity: true)
            emit { .orderedList(id: $0, items: items) }
        }

        func flushAll() {
            flushParagraph()
            flushQuote()
            flushBulletList()
            flushOrderedList()
        }

        func depth(for indent: Int) -> Int {
            if let last = listIndentStack.last {
                if indent > last {
                    listIndentStack.append(indent)
                } else {
                    while let top = listIndentStack.last, top > indent, listIndentStack.count > 1 {
                        listIndentStack.removeLast()
                    }
                    if let top = listIndentStack.last, indent < top {
                        listIndentStack[listIndentStack.count - 1] = indent
                    }
                }
            } else {
                listIndentStack.append(indent)
            }
            return listIndentStack.count - 1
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

            // 5. GFM pipe table (requires header + matching alignment separator row)
            if index + 1 < lines.count, let parsedTable = parseTable(lines: lines, startingAt: index) {
                flushAll()
                emit {
                    .table(
                        id: $0,
                        headers: parsedTable.headers,
                        alignments: parsedTable.alignments,
                        rows: parsedTable.rows
                    )
                }
                index = parsedTable.nextIndex
                continue
            }

            // 6. Standalone image / video / non-media embed
            if let image = parseStandaloneImage(trimmed) {
                flushAll()
                emit { .image(id: $0, alt: image.alt, source: image.source) }
                index += 1
                continue
            }

            // 7. Blockquote
            if let quoteContent = parseQuoteLine(trimmed) {
                flushParagraph()
                flushBulletList()
                flushOrderedList()
                quoteLines.append(quoteContent)
                index += 1
                continue
            }

            // 8. Unordered bullet list (indented bullets stay attached to an active ordered list)
            if let item = parseBulletItem(line) {
                flushParagraph()
                flushQuote()
                let isNestedInOrdered = !orderedItems.isEmpty
                    && item.indent > (listIndentStack.first ?? 0)
                if isNestedInOrdered {
                    orderedItems.append(MarkdownListItem(depth: depth(for: item.indent), number: nil, text: item.text))
                } else {
                    flushOrderedList()
                    bulletItems.append(MarkdownListItem(depth: depth(for: item.indent), number: nil, text: item.text))
                }
                index += 1
                continue
            }

            // 9. Ordered list (indented ordered items stay attached to an active bullet list)
            if let item = parseOrderedItem(line) {
                flushParagraph()
                flushQuote()
                let isNestedInBullet = !bulletItems.isEmpty
                    && item.indent > (listIndentStack.first ?? 0)
                if isNestedInBullet {
                    bulletItems.append(MarkdownListItem(depth: depth(for: item.indent), number: item.number, text: item.text))
                } else {
                    flushBulletList()
                    orderedItems.append(MarkdownListItem(depth: depth(for: item.indent), number: item.number, text: item.text))
                }
                index += 1
                continue
            }

            // 10. Paragraph line
            flushQuote()
            flushBulletList()
            flushOrderedList()
            paragraphLines.append(line)
            index += 1
        }

        flushAll()
        return blocks
    }

    public static func renderInline(
        _ text: String,
        theme: ResolvedTheme? = nil,
        buddyNames: [String: String] = [:],
        taskStatuses: [String: TaskStatus] = [:],
        taskStatusLookup: ((String) -> TaskStatus?)? = nil
    ) -> AttributedString {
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

        let codeBg = theme?.rawTextBright.withAlpha(0.11).color ?? Color.primary.opacity(0.08)
        let linkFg = theme?.user ?? Color.accentColor
        let mentionFg = theme?.textBright ?? Color.accentColor
        let mentionBg = theme?.userSoft ?? Color.accentColor.opacity(0.18)
        let taskBg = theme?.elevSurface2 ?? Color.secondary.opacity(0.14)
        let taskFg = theme?.textBright ?? Color.primary

        enum InlineEdit {
            case code(Range<AttributedString.Index>)
            case link(Range<AttributedString.Index>, replacementURL: URL?)
            case mention(Range<AttributedString.Index>, InlinePresentationIntent, displayText: String?)
            case task(Range<AttributedString.Index>, InlinePresentationIntent, status: TaskStatus?)
        }

        var edits: [InlineEdit] = []

        for run in attributed.runs {
            if let link = run.link {
                let scheme = link.scheme?.lowercased()
                if scheme == "buddy" {
                    var intent = run.inlinePresentationIntent ?? []
                    intent.insert(.stronglyEmphasized)
                    let buddyId = appSchemeIdentifier(from: link, scheme: "buddy")
                    let displayText = buddyId.flatMap { buddyNames[$0] }.map { name -> String in
                        name.hasPrefix("@") ? name : "@\(name)"
                    }
                    edits.append(.mention(run.range, intent, displayText: displayText))
                } else if scheme == "task" {
                    var intent = run.inlinePresentationIntent ?? []
                    intent.insert(.stronglyEmphasized)
                    let taskId = appSchemeIdentifier(from: link, scheme: "task")
                    let resolvedStatus = taskId.flatMap { taskStatusLookup?($0) ?? taskStatuses[$0] }
                    edits.append(.task(run.range, intent, status: resolvedStatus))
                } else if let localPath = MarkdownMediaClassifier.extractLocalFilePath(from: link) {
                    // Rewrite scheme-less local paths so SwiftUI's OpenURLAction always fires on tap.
                    edits.append(.link(run.range, replacementURL: MarkdownMediaClassifier.localFileLinkURL(for: localPath)))
                } else {
                    edits.append(.link(run.range, replacementURL: nil))
                }
            } else if run.inlinePresentationIntent?.contains(.code) == true {
                edits.append(.code(run.range))
            }
        }

        // Apply mutations in reverse order so earlier Range<AttributedString.Index> values stay valid.
        for edit in edits.reversed() {
            switch edit {
            case .code(let range):
                attributed[range].backgroundColor = codeBg
                if let theme {
                    attributed[range].foregroundColor = theme.textEmphasis
                }

            case .link(let range, let replacementURL):
                attributed[range].foregroundColor = linkFg
                if let replacementURL {
                    attributed[range].link = replacementURL
                }

            case .mention(let range, let intent, let displayText):
                if let displayText {
                    var replacement = AttributedString(displayText)
                    replacement.link = attributed[range].link
                    replacement.foregroundColor = mentionFg
                    replacement.backgroundColor = mentionBg
                    replacement.inlinePresentationIntent = intent
                    attributed.replaceSubrange(range, with: replacement)
                } else {
                    attributed[range].foregroundColor = mentionFg
                    attributed[range].backgroundColor = mentionBg
                    attributed[range].inlinePresentationIntent = intent
                }

            case .task(let range, let intent, let status):
                let statusView = MarkdownTaskStatusView.forStatus(status)
                let link = attributed[range].link
                let labelText = String(attributed[range].characters)

                var glyph = AttributedString("\(statusView.glyph) ")
                glyph.foregroundColor = statusView.color(in: theme)
                glyph.backgroundColor = taskBg
                glyph.inlinePresentationIntent = intent
                glyph.link = link

                var title = AttributedString(labelText)
                title.foregroundColor = status == nil ? (theme?.textMuted ?? Color.secondary) : taskFg
                title.backgroundColor = taskBg
                title.inlinePresentationIntent = intent
                title.link = link

                glyph.append(title)
                attributed.replaceSubrange(range, with: glyph)
            }
        }

        return attributed
    }

    /// Splits running prose around inline image/video `![alt](source)` tokens while leaving
    /// code spans intact. Non-media `![alt](source)` tokens become inline clickable links.
    public static func splitInlineMedia(_ text: String) -> [MarkdownInlineSegment] {
        guard text.contains("![") else { return [.text(text)] }

        var segments: [MarkdownInlineSegment] = []
        var textBuffer = ""
        var index = text.startIndex
        var inCodeSpan = false
        var codeTickCount = 0

        func flushText() {
            guard !textBuffer.isEmpty else { return }
            segments.append(.text(textBuffer))
            textBuffer.removeAll(keepingCapacity: true)
        }

        while index < text.endIndex {
            let ch = text[index]

            if ch == "`" {
                var ticks = 0
                var tickEnd = index
                while tickEnd < text.endIndex, text[tickEnd] == "`" {
                    ticks += 1
                    tickEnd = text.index(after: tickEnd)
                }
                if !inCodeSpan {
                    inCodeSpan = true
                    codeTickCount = ticks
                } else if ticks == codeTickCount {
                    inCodeSpan = false
                    codeTickCount = 0
                }
                textBuffer.append(contentsOf: text[index..<tickEnd])
                index = tickEnd
                continue
            }

            if !inCodeSpan, ch == "\\", text.index(after: index) < text.endIndex {
                let next = text.index(after: index)
                textBuffer.append(contentsOf: text[index...next])
                index = text.index(after: next)
                continue
            }

            if !inCodeSpan,
               ch == "!",
               let match = parseImageToken(in: text, from: index) {
                if MarkdownMediaClassifier.isImageSource(match.source)
                    || MarkdownMediaClassifier.isVideoSource(match.source) {
                    flushText()
                    segments.append(.media(alt: match.alt, source: match.source))
                } else {
                    // Non-image/video `![alt](path)` renders inline as a clickable file link.
                    let label = MarkdownMediaClassifier.fileDisplayLabel(alt: match.alt, source: match.source)
                        .replacingOccurrences(of: "[", with: "")
                        .replacingOccurrences(of: "]", with: "")
                    let destination: String
                    if let localPath = MarkdownMediaClassifier.extractLocalFilePath(from: match.source),
                       let internalURL = MarkdownMediaClassifier.localFileLinkURL(for: localPath) {
                        destination = internalURL.absoluteString
                    } else if match.source.contains(" ") || match.source.contains("(") || match.source.contains(")") {
                        destination = "<\(match.source)>"
                    } else {
                        destination = match.source
                    }
                    textBuffer.append("[\(label)](\(destination))")
                }
                index = match.nextIndex
                continue
            }

            textBuffer.append(ch)
            index = text.index(after: index)
        }

        flushText()
        return segments
    }

    /// Returns `(id, title)` if `trimmed` is solely a single `[Title](task:<id>)` markdown link.
    public static func parseStandaloneTaskLink(_ trimmed: String) -> (id: String, title: String)? {
        guard trimmed.hasPrefix("["), !trimmed.hasPrefix("![") else { return nil }
        guard let closeBracket = findClosingBracket(in: trimmed, openIndex: trimmed.startIndex) else {
            return nil
        }
        let openParen = trimmed.index(after: closeBracket)
        guard openParen < trimmed.endIndex, trimmed[openParen] == "(" else { return nil }
        guard let closeParen = trimmed[openParen...].firstIndex(of: ")") else { return nil }
        let trailing = trimmed.index(after: closeParen)
        guard trimmed[trailing...].allSatisfy(\.isWhitespace) else { return nil }

        let title = String(trimmed[trimmed.index(after: trimmed.startIndex)..<closeBracket])
        let dest = String(trimmed[trimmed.index(after: openParen)..<closeParen])
            .trimmingCharacters(in: .whitespaces)
        guard dest.lowercased().hasPrefix("task:") else { return nil }
        let id = String(dest.dropFirst("task:".count))
        guard !id.isEmpty, !id.contains(where: \.isWhitespace) else { return nil }
        return (id: id, title: title)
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

    private struct ParsedTable {
        let headers: [String]
        let alignments: [MarkdownTableAlignment]
        let rows: [[String]]
        let nextIndex: Int
    }

    private static func appSchemeIdentifier(from url: URL, scheme: String) -> String? {
        let prefix = "\(scheme):"
        let raw = url.absoluteString
        guard raw.lowercased().hasPrefix(prefix) else { return nil }
        let suffix = String(raw.dropFirst(prefix.count))
        let decoded = suffix.removingPercentEncoding ?? suffix
        return decoded.isEmpty ? nil : decoded
    }

    private static func normalizeLines(_ source: String) -> [String] {
        source
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
    }

    private static func leadingIndentWidth(_ line: String) -> Int {
        var width = 0
        for ch in line {
            if ch == " " {
                width += 1
            } else if ch == "\t" {
                width += 2
            } else {
                break
            }
        }
        return width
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

    private static func parseTable(lines: [String], startingAt start: Int) -> ParsedTable? {
        let headerTrimmed = lines[start].trimmingCharacters(in: .whitespaces)
        let separatorTrimmed = lines[start + 1].trimmingCharacters(in: .whitespaces)
        guard headerTrimmed.contains("|"), separatorTrimmed.contains("|") else { return nil }

        let headers = splitTableRow(headerTrimmed)
        let separatorCells = splitTableRow(separatorTrimmed)
        guard !headers.isEmpty, headers.count == separatorCells.count else { return nil }

        var alignments: [MarkdownTableAlignment] = []
        alignments.reserveCapacity(separatorCells.count)
        for cell in separatorCells {
            guard let alignment = parseTableAlignment(cell) else { return nil }
            alignments.append(alignment)
        }

        var rows: [[String]] = []
        var cursor = start + 2
        while cursor < lines.count {
            let rowTrimmed = lines[cursor].trimmingCharacters(in: .whitespaces)
            if rowTrimmed.isEmpty
                || !rowTrimmed.contains("|")
                || parseFenceOpening(rowTrimmed) != nil
                || isDivider(rowTrimmed)
                || parseHeading(rowTrimmed) != nil {
                break
            }
            var cells = splitTableRow(rowTrimmed)
            if cells.count < headers.count {
                cells.append(contentsOf: Array(repeating: "", count: headers.count - cells.count))
            } else if cells.count > headers.count {
                cells = Array(cells.prefix(headers.count))
            }
            rows.append(cells)
            cursor += 1
        }

        return ParsedTable(headers: headers, alignments: alignments, rows: rows, nextIndex: cursor)
    }

    /// Splits a GFM pipe table row while keeping escaped `\|` and pipes inside backtick spans intact.
    private static func splitTableRow(_ trimmed: String) -> [String] {
        var slice = trimmed
        if slice.hasPrefix("|") {
            slice.removeFirst()
        }
        if slice.hasSuffix("|"), !isEscaped(slice, at: slice.index(before: slice.endIndex)) {
            slice.removeLast()
        }

        var cells: [String] = []
        var current = ""
        var index = slice.startIndex
        var inCodeSpan = false
        var codeTickCount = 0

        while index < slice.endIndex {
            let ch = slice[index]

            if ch == "`" {
                var ticks = 0
                var tickEnd = index
                while tickEnd < slice.endIndex, slice[tickEnd] == "`" {
                    ticks += 1
                    tickEnd = slice.index(after: tickEnd)
                }
                if !inCodeSpan {
                    inCodeSpan = true
                    codeTickCount = ticks
                } else if ticks == codeTickCount {
                    inCodeSpan = false
                    codeTickCount = 0
                }
                current.append(contentsOf: slice[index..<tickEnd])
                index = tickEnd
                continue
            }

            if !inCodeSpan, ch == "\\", slice.index(after: index) < slice.endIndex {
                let next = slice.index(after: index)
                if slice[next] == "|" {
                    current.append("|")
                    index = slice.index(after: next)
                    continue
                }
            }

            if !inCodeSpan, ch == "|" {
                cells.append(current.trimmingCharacters(in: .whitespaces))
                current.removeAll(keepingCapacity: true)
                index = slice.index(after: index)
                continue
            }

            current.append(ch)
            index = slice.index(after: index)
        }

        cells.append(current.trimmingCharacters(in: .whitespaces))
        return cells
    }

    private static func isEscaped(_ string: String, at index: String.Index) -> Bool {
        var backslashes = 0
        var cursor = index
        while cursor > string.startIndex {
            let prev = string.index(before: cursor)
            if string[prev] == "\\" {
                backslashes += 1
                cursor = prev
            } else {
                break
            }
        }
        return backslashes % 2 == 1
    }

    private static func parseTableAlignment(_ cell: String) -> MarkdownTableAlignment? {
        guard !cell.isEmpty else { return nil }
        let leadingColon = cell.hasPrefix(":")
        let trailingColon = cell.hasSuffix(":")
        var middle = cell[...]
        if leadingColon { middle = middle.dropFirst() }
        if trailingColon, !middle.isEmpty { middle = middle.dropLast() }
        guard !middle.isEmpty, middle.allSatisfy({ $0 == "-" }) else { return nil }
        if leadingColon && trailingColon { return .center }
        if trailingColon { return .trailing }
        return .leading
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

    private static func parseBulletItem(_ line: String) -> (indent: Int, text: String)? {
        let indent = leadingIndentWidth(line)
        let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
        guard let first = trimmed.first, first == "-" || first == "*" || first == "+" else {
            return nil
        }
        let afterMarker = trimmed.index(after: trimmed.startIndex)
        guard afterMarker < trimmed.endIndex, trimmed[afterMarker] == " " || trimmed[afterMarker] == "\t" else {
            return nil
        }
        let text = trimmed[trimmed.index(after: afterMarker)...].trimmingCharacters(in: .whitespaces)
        return (indent, text)
    }

    private static func parseOrderedItem(_ line: String) -> (indent: Int, number: Int, text: String)? {
        let indent = leadingIndentWidth(line)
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
        return (indent, number, text)
    }

    private static func findClosingBracket(in text: String, openIndex: String.Index) -> String.Index? {
        var idx = text.index(after: openIndex)
        var bracketDepth = 1
        var isEscaped = false

        while idx < text.endIndex {
            let ch = text[idx]
            if isEscaped {
                isEscaped = false
            } else if ch == "\\" {
                isEscaped = true
            } else if ch == "[" {
                bracketDepth += 1
            } else if ch == "]" {
                bracketDepth -= 1
                if bracketDepth == 0 {
                    return idx
                }
            }
            idx = text.index(after: idx)
        }
        return nil
    }

    private static func parseImageToken(
        in text: String,
        from start: String.Index
    ) -> (alt: String, source: String, nextIndex: String.Index)? {
        guard start < text.endIndex, text[start] == "!" else { return nil }
        let openBracket = text.index(after: start)
        guard openBracket < text.endIndex, text[openBracket] == "[" else { return nil }

        guard let closeBracket = findClosingBracket(in: text, openIndex: openBracket) else {
            return nil
        }
        let alt = String(text[text.index(after: openBracket)..<closeBracket])

        let openParen = text.index(after: closeBracket)
        guard openParen < text.endIndex, text[openParen] == "(" else { return nil }

        var srcIdx = text.index(after: openParen)
        while srcIdx < text.endIndex, text[srcIdx].isWhitespace {
            srcIdx = text.index(after: srcIdx)
        }
        guard srcIdx < text.endIndex else { return nil }

        let source: String
        if text[srcIdx] == "<" {
            let angleStart = text.index(after: srcIdx)
            guard let closeAngle = text[angleStart...].firstIndex(of: ">") else { return nil }
            source = String(text[angleStart..<closeAngle])
            srcIdx = text.index(after: closeAngle)
        } else {
            let srcStart = srcIdx
            var parenDepth = 0
            while srcIdx < text.endIndex {
                let ch = text[srcIdx]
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
                srcIdx = text.index(after: srcIdx)
            }
            guard parenDepth == 0 else { return nil }
            source = String(text[srcStart..<srcIdx])
        }

        guard !source.isEmpty else { return nil }

        // Advance past optional quoted title to matching closing parenthesis.
        while srcIdx < text.endIndex, text[srcIdx].isWhitespace {
            srcIdx = text.index(after: srcIdx)
        }
        if srcIdx < text.endIndex, text[srcIdx] == "\"" || text[srcIdx] == "'" {
            let quote = text[srcIdx]
            srcIdx = text.index(after: srcIdx)
            var escaped = false
            while srcIdx < text.endIndex {
                let ch = text[srcIdx]
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == quote {
                    srcIdx = text.index(after: srcIdx)
                    break
                }
                srcIdx = text.index(after: srcIdx)
            }
            while srcIdx < text.endIndex, text[srcIdx].isWhitespace {
                srcIdx = text.index(after: srcIdx)
            }
        }

        guard srcIdx < text.endIndex, text[srcIdx] == ")" else { return nil }
        return (alt, source, text.index(after: srcIdx))
    }

    private static func parseStandaloneImage(_ trimmed: String) -> (alt: String, source: String)? {
        guard let match = parseImageToken(in: trimmed, from: trimmed.startIndex) else {
            return nil
        }
        guard trimmed[match.nextIndex...].allSatisfy(\.isWhitespace) else { return nil }
        return (match.alt, match.source)
    }
}

// MARK: - Live Task Status Environment Lookup

/// Optional environment provider so feed hosts can supply live `TaskStatus` values for
/// `[Title](task:<id>)` chips without threading a store through every intermediate view.
public struct TaskStatusLookup: Sendable {
    private let lookup: @MainActor @Sendable (String) -> TaskStatus?

    public init(_ lookup: @escaping @MainActor @Sendable (String) -> TaskStatus?) {
        self.lookup = lookup
    }

    @MainActor
    public func callAsFunction(_ taskId: String) -> TaskStatus? {
        lookup(taskId)
    }
}

private struct TaskStatusLookupKey: EnvironmentKey {
    static let defaultValue: TaskStatusLookup? = nil
}

extension EnvironmentValues {
    // Use EnvironmentKey instead of @Entry so Command Line Tools `swift test` builds without SwiftUIMacros.
    public var taskStatusLookup: TaskStatusLookup? {
        get { self[TaskStatusLookupKey.self] }
        set { self[TaskStatusLookupKey.self] = newValue }
    }
}

// MARK: - SwiftUI Renderer

public struct MarkdownContentView: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.openDestination) private var openDestination
    @Environment(\.taskStatusLookup) private var envTaskStatusLookup

    private let markdown: String
    private let collapsible: Bool
    private let resolveMediaURL: ((String) -> URL?)?
    private let onOpenImage: ((URL, String) -> Void)?
    private let buddyNames: [String: String]
    private let taskStatuses: [String: TaskStatus]
    private let taskStatusLookup: ((String) -> TaskStatus?)?

    @State private var isExpanded = false

    /// - Parameters:
    ///   - buddyNames: Optional `[buddyId: currentName]` map so `@mention` pills show current names.
    ///   - taskStatuses: Optional `[taskId: TaskStatus]` map for Task chip glyphs/tones; an absent id renders a neutral chip.
    ///   - taskStatusLookup: Optional dynamic lookup closure for live Task chip statuses (overrides `taskStatuses` and environment lookup).
    public init(
        _ markdown: String,
        collapsible: Bool = false,
        resolveMediaURL: ((String) -> URL?)? = nil,
        onOpenImage: ((URL, String) -> Void)? = nil,
        buddyNames: [String: String] = [:],
        taskStatuses: [String: TaskStatus] = [:],
        taskStatusLookup: ((String) -> TaskStatus?)? = nil
    ) {
        self.markdown = markdown
        self.collapsible = collapsible
        self.resolveMediaURL = resolveMediaURL
        self.onOpenImage = onOpenImage
        self.buddyNames = buddyNames
        self.taskStatuses = taskStatuses
        self.taskStatusLookup = taskStatusLookup
    }

    private func resolvedTaskStatus(for taskId: String) -> TaskStatus? {
        taskStatusLookup?(taskId) ?? taskStatuses[taskId] ?? envTaskStatusLookup?(taskId)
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
        .environment(\.openURL, OpenURLAction { url in
            handleOpenURL(url)
        })
    }

    private func handleOpenURL(_ url: URL) -> OpenURLAction.Result {
        if let scheme = url.scheme?.lowercased() {
            if scheme == "buddy" {
                let raw = url.absoluteString
                let id = String(raw.dropFirst("buddy:".count))
                let decoded = id.removingPercentEncoding ?? id
                if !decoded.isEmpty {
                    openDestination(.buddy(id: decoded))
                    return .handled
                }
            } else if scheme == "task" {
                let raw = url.absoluteString
                let id = String(raw.dropFirst("task:".count))
                let decoded = id.removingPercentEncoding ?? id
                if !decoded.isEmpty {
                    openDestination(.task(id: decoded))
                    return .handled
                }
            }
        }

        if let localPath = MarkdownMediaClassifier.extractLocalFilePath(from: url) {
            openDestination(.file(path: localPath))
            return .handled
        }

        return .systemAction
    }

    @ViewBuilder
    private func blockView(_ block: MarkdownBlock) -> some View {
        switch block {
        case .heading(_, let level, let text):
            Text(inlineText(text))
                .font(headingFont(for: level))
                .foregroundStyle(level >= 5 ? theme.textSecondary : theme.textBright)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .padding(.top, level <= 2 ? 4 : 2)

        case .paragraph(_, let text):
            richTextView(
                text,
                font: BuddiesTheme.postBodyFont,
                color: theme.textPrimary,
                lineSpacing: 3
            )

        case .codeBlock(_, let language, let code):
            MarkdownCodeBlockView(language: language, code: code)

        case .quote(_, let text):
            richTextView(
                text,
                font: BuddiesTheme.postBodyFont,
                color: theme.textSecondary,
                lineSpacing: 3
            )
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
            listView(items)

        case .orderedList(_, let items):
            listView(items)

        case .table(_, let headers, let alignments, let rows):
            MarkdownTableView(
                headers: headers,
                alignments: alignments,
                rows: rows,
                buddyNames: buddyNames,
                taskStatuses: resolvedTableTaskStatuses(headers: headers, rows: rows)
            )

        case .image(_, let alt, let source):
            mediaView(alt: alt, source: source)

        case .taskCard(_, let taskId, let title):
            MarkdownTaskCardView(
                taskId: taskId,
                title: title,
                status: resolvedTaskStatus(for: taskId)
            )

        case .divider:
            Rectangle()
                .fill(theme.borderSubtle)
                .frame(height: 1)
                .padding(.vertical, 4)
        }
    }

    @ViewBuilder
    private func listView(_ items: [MarkdownListItem]) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                let leadingIndent = CGFloat(min(item.depth, 6) * 18)
                if let task = MarkdownBlockParser.parseStandaloneTaskLink(
                    item.text.trimmingCharacters(in: .whitespaces)
                ) {
                    MarkdownTaskCardView(
                        taskId: task.id,
                        title: task.title,
                        status: resolvedTaskStatus(for: task.id)
                    )
                    .padding(.leading, leadingIndent)
                } else if let checkbox = Self.parseTaskListItem(item.text) {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: checkbox.isChecked ? "checkmark.square.fill" : "square")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(checkbox.isChecked ? theme.success : theme.textMuted)
                            .frame(width: 16, alignment: .center)
                            .padding(.top, 2.5)
                            .accessibilityLabel(checkbox.isChecked ? "Completed" : "Incomplete")

                        richTextView(
                            checkbox.text,
                            font: BuddiesTheme.postBodyFont,
                            color: checkbox.isChecked ? theme.textSecondary : theme.textPrimary,
                            lineSpacing: 2.5
                        )
                    }
                    .padding(.leading, leadingIndent)
                } else if let number = item.number {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("\(number).")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(theme.textMuted)
                            .frame(minWidth: 20, alignment: .trailing)

                        richTextView(
                            item.text,
                            font: BuddiesTheme.postBodyFont,
                            color: theme.textPrimary,
                            lineSpacing: 2.5
                        )
                    }
                    .padding(.leading, leadingIndent)
                } else {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(bulletGlyph(for: item.depth))
                            .foregroundStyle(theme.textMuted)
                            .frame(width: 12, alignment: .center)

                        richTextView(
                            item.text,
                            font: BuddiesTheme.postBodyFont,
                            color: theme.textPrimary,
                            lineSpacing: 2.5
                        )
                    }
                    .padding(.leading, leadingIndent)
                }
            }
        }
    }

    @ViewBuilder
    private func richTextView(
        _ text: String,
        font: Font,
        color: Color,
        lineSpacing: CGFloat
    ) -> some View {
        let segments = MarkdownBlockParser.splitInlineMedia(text)
        if segments.count == 1, case .text(let only) = segments[0] {
            Text(inlineText(only))
                .font(font)
                .foregroundStyle(color)
                .lineSpacing(lineSpacing)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
                    switch segment {
                    case .text(let slice):
                        let trimmed = slice.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty {
                            Text(inlineText(slice.trimmingCharacters(in: CharacterSet(charactersIn: "\n"))))
                                .font(font)
                                .foregroundStyle(color)
                                .lineSpacing(lineSpacing)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                        }
                    case .media(let alt, let source):
                        mediaView(alt: alt, source: source)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func mediaView(alt: String, source: String) -> some View {
        if MarkdownMediaClassifier.isVideoSource(source) {
            MarkdownVideoView(
                alt: alt,
                source: source,
                resolveMediaURL: resolveMediaURL
            )
        } else if MarkdownMediaClassifier.isImageSource(source) {
            MarkdownImageView(
                alt: alt,
                source: source,
                resolveMediaURL: resolveMediaURL,
                onOpenImage: onOpenImage
            )
        } else {
            MarkdownFileLinkView(alt: alt, source: source)
        }
    }

    private func inlineText(_ text: String) -> AttributedString {
        MarkdownBlockParser.renderInline(
            text,
            theme: theme,
            buddyNames: buddyNames,
            taskStatuses: taskStatuses,
            taskStatusLookup: { resolvedTaskStatus(for: $0) }
        )
    }

    private func resolvedTableTaskStatuses(headers: [String], rows: [[String]]) -> [String: TaskStatus] {
        guard taskStatusLookup != nil || envTaskStatusLookup != nil else {
            return taskStatuses
        }
        var merged = taskStatuses
        for cell in headers + rows.flatMap({ $0 }) {
            var searchStart = cell.startIndex
            while let range = cell.range(of: "(task:", options: .caseInsensitive, range: searchStart..<cell.endIndex) {
                let idStart = range.upperBound
                guard let closeParen = cell[idStart...].firstIndex(of: ")") else { break }
                let rawId = String(cell[idStart..<closeParen]).trimmingCharacters(in: .whitespaces)
                let decoded = rawId.removingPercentEncoding ?? rawId
                if !decoded.isEmpty, let status = resolvedTaskStatus(for: decoded) {
                    merged[decoded] = status
                }
                searchStart = cell.index(after: closeParen)
            }
        }
        return merged
    }

    private func bulletGlyph(for depth: Int) -> String {
        switch depth % 3 {
        case 0: return "•"
        case 1: return "◦"
        default: return "▪"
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
