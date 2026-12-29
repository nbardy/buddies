import Foundation

/// Compact summary of a single tool invocation inside a typed or legacy `MessageBody`.
public struct ToolCallPartSummary: Sendable, Equatable {
    public let name: String
    public let input: JSONValue?
    public let displayText: String?
    public let status: String?

    public init(
        name: String,
        input: JSONValue? = nil,
        displayText: String? = nil,
        status: String? = nil
    ) {
        self.name = name
        self.input = input
        self.displayText = displayText
        self.status = status
    }

    public var formattedSummary: String {
        MessageBodyParser.formatToolUse(name: name, input: input, displayText: displayText)
    }

    public var isNonTerminalWarningStatus: Bool {
        guard let normalized = status?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !normalized.isEmpty else {
            return false
        }
        return normalized != "completed" && normalized != "done" && normalized != "success"
    }
}

/// Display-grouped content part mirroring `ChannelMarkdown.tsx` (`channelParts`).
/// Consecutive tool invocations and worker launch receipts fold into one collapsible `.toolCalls` row.
public enum GroupedMessageBodyPart: Sendable, Equatable {
    case text(String)
    case toolCalls(calls: [ToolCallPartSummary], workers: [BuddyWorkerThread])
    case tool(ToolCallPartSummary)
    case question(AskUserQuestion)
    case buddyBuilderResult(BuddyBuilderEvent)
    case buddyWorkerThread(BuddyWorkerThread)
    case expedition(id: String)
    case swarmLaunch(command: String)
    case unknown(kind: String)
}

/// Parser/decoder for typed `MessageBody` JSON payloads and legacy provider marker transcripts
/// inside channel post bodies. Mirrors `shared/src/legacy-content.ts` (`legacyBody`) and
/// `client/src/components/buddies/channel-data.ts` (`channelPostBody`).
public enum MessageBodyParser {
    private static let toolLinePrefixes: Set<Character> = [
        "📖", "✍", "✏", "⚡", "💻", "📂", "🔍", "🌐", "📓", "📝",
        "🔧", "▶", "📦", "🔀", "📁", "🔒", "🗑", "❌",
    ]

    private static let markerKinds: Set<String> = [
        "ask_user_question",
        "buddy_builder_result",
        "buddy_worker_thread",
        "buddy_team_configuration",
    ]

    private static let reviewResultStart = "<!-- unleashd:buddy-review-result -->"
    private static let reviewResultEnd = "<!-- /unleashd:buddy-review-result -->"

    /// Mirrors `channelPostBody` in `channel-data.ts`: owner posts stay literal markdown prose;
    /// Buddy replies decode typed JSON envelopes or legacy HTML-comment/emoji markers.
    public static func parse(post: Post) -> MessageBody {
        if post.author.isOwner {
            return .text(post.body)
        }
        if !post.author.isOwner && post.conversationId != nil {
            return parse(body: post.body, isBuddyReply: true)
        }
        let trimmed = post.body.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{"), trimmed.hasSuffix("}"),
           let decoded = decodeTypedJSON(trimmed) {
            return decoded
        }
        return .text(post.body)
    }

    /// Parses a raw post body string into a canonical `MessageBody`.
    /// - When `isBuddyReply` is `false`, returns `.text(body)` unchanged.
    /// - Otherwise tries typed JSON `MessageBody` decoding (including `tool_calls` part arrays),
    ///   then falls back to `legacyBody` marker/tool-line parsing, and finally plain `.text(body)`.
    public static func parse(body: String, isBuddyReply: Bool = true) -> MessageBody {
        guard isBuddyReply else {
            return .text(body)
        }

        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{"), trimmed.hasSuffix("}"),
           let decoded = decodeTypedJSON(trimmed) {
            return decoded
        }

        return decodeLegacyBody(body)
    }

    /// Groups consecutive `.tool` and `.buddyWorkerThread` parts into `.toolCalls`, skipping
    /// whitespace-only `.text` separators between them (`ChannelMarkdown.tsx` `channelParts`).
    public static func groupParts(_ body: MessageBody) -> [GroupedMessageBodyPart] {
        switch body {
        case .text(let text):
            return [.text(text)]
        case .parts(let parts):
            var result: [GroupedMessageBodyPart] = []
            for part in parts {
                if case .text(let text) = part,
                   text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   let last = result.last,
                   case .toolCalls = last {
                    continue
                }

                switch part {
                case .tool(let name, let input, let displayText, let status):
                    let summary = ToolCallPartSummary(
                        name: name,
                        input: input,
                        displayText: displayText,
                        status: status
                    )
                    if let last = result.last,
                       case let .toolCalls(calls, workers) = last {
                        result[result.count - 1] = .toolCalls(calls: calls + [summary], workers: workers)
                    } else {
                        result.append(.toolCalls(calls: [summary], workers: []))
                    }

                case .buddyWorkerThread(let thread):
                    if let last = result.last,
                       case let .toolCalls(calls, workers) = last {
                        result[result.count - 1] = .toolCalls(calls: calls, workers: workers + [thread])
                    } else {
                        result.append(.toolCalls(calls: [], workers: [thread]))
                    }

                case .text(let text):
                    result.append(.text(text))

                case .question(let question):
                    result.append(.question(question))

                case .buddyBuilderResult(let event):
                    result.append(.buddyBuilderResult(event))

                case .expedition(let id):
                    result.append(.expedition(id: id))

                case .swarmLaunch(let command):
                    result.append(.swarmLaunch(command: command))

                case .unknown(let kind):
                    result.append(.unknown(kind: kind))
                }
            }
            return result
        }
    }

    /// Formats a tool invocation for display in a collapsible tool-calls disclosure row.
    public static func formatToolUse(name: String, input: JSONValue?, displayText: String?) -> String {
        if let displayText = displayText?.trimmingCharacters(in: .whitespacesAndNewlines),
           !displayText.isEmpty {
            let lower = displayText.lowercased()
            let nameLower = name.lowercased()
            if lower == nameLower || lower == "\(nameLower):" {
                return name
            }
            if lower.hasPrefix("\(nameLower):") {
                let suffix = displayText.dropFirst(name.count + 1).trimmingCharacters(in: .whitespacesAndNewlines)
                return suffix.isEmpty ? name : "\(name) \(suffix)"
            }
            return displayText
        }

        if let input {
            switch input {
            case .string(let text):
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return "\(name) \(trimmed)"
                }
            case .object(let dict):
                for key in ["command", "cmd", "file_path", "path", "pattern", "query", "url", "title"] {
                    if let value = dict[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !value.isEmpty {
                        return "\(name) \(value)"
                    }
                }
            default:
                break
            }
        }

        return name
    }

    // MARK: - Typed JSON Decoding

    private struct ExtendedToolCallsPayload: Decodable {
        let t: String
        let calls: [ExtendedToolCallItem]?
        let workers: [BuddyWorkerThread]?
    }

    private struct ExtendedToolCallItem: Decodable {
        let name: String
        let input: JSONValue?
        let displayText: String?
        let status: String?
    }

    private struct ExtendedMessageBodyEnvelope: Decodable {
        let t: String
        let text: String?
        let parts: [ExtendedPartEnvelope]?
    }

    private struct ExtendedPartEnvelope: Decodable {
        let rawValue: JSONValue
        let tag: String?

        init(from decoder: any Decoder) throws {
            let value = try JSONValue(from: decoder)
            self.rawValue = value
            self.tag = value["t"]?.stringValue
        }
    }

    private static func decodeTypedJSON(_ trimmed: String) -> MessageBody? {
        guard let data = trimmed.data(using: .utf8) else { return nil }
        let decoder = JSONDecoder()

        if let direct = try? decoder.decode(MessageBody.self, from: data),
           let expanded = expandToolCallsIfNeeded(direct) {
            return expanded
        }

        guard let envelope = try? decoder.decode(ExtendedMessageBodyEnvelope.self, from: data) else {
            return nil
        }

        if envelope.t == "text", let text = envelope.text {
            return .text(text)
        }

        guard envelope.t == "parts", let rawParts = envelope.parts, !rawParts.isEmpty else {
            return nil
        }

        let encoder = JSONEncoder()
        var decodedParts: [ContentPart] = []
        for item in rawParts {
            guard let itemData = try? encoder.encode(item.rawValue) else {
                continue
            }
            if item.tag == "tool_calls",
               let group = try? decoder.decode(ExtendedToolCallsPayload.self, from: itemData) {
                for call in group.calls ?? [] {
                    decodedParts.append(.tool(
                        name: call.name,
                        input: call.input,
                        displayText: call.displayText,
                        status: call.status
                    ))
                }
                for worker in group.workers ?? [] {
                    decodedParts.append(.buddyWorkerThread(worker))
                }
            } else if let part = try? decoder.decode(ContentPart.self, from: itemData) {
                decodedParts.append(part)
            } else if let tag = item.tag, !tag.isEmpty {
                decodedParts.append(.unknown(kind: tag))
            }
        }

        guard !decodedParts.isEmpty else { return nil }
        if decodedParts.count == 1, case .text(let only) = decodedParts[0] {
            return .text(only)
        }
        return .parts(decodedParts)
    }

    /// Standard `MessageBody` decodes unknown tags like `"tool_calls"` to `.unknown("tool_calls")`
    /// inside `ContentPart`, so only use the direct decode path when no part is `"tool_calls"`.
    private static func expandToolCallsIfNeeded(_ direct: MessageBody) -> MessageBody? {
        if case .parts(let parts) = direct {
            if parts.contains(where: { part in
                if case .unknown(let kind) = part { return kind == "tool_calls" }
                return false
            }) {
                return nil
            }
        }
        return direct
    }

    // MARK: - Legacy Marker & Tool-Line Parsing

    private static func decodeLegacyBody(_ content: String) -> MessageBody {
        guard !content.isEmpty else { return .text("") }

        let markerParts = extractMarkers(from: content)
        var typed: [ContentPart] = []

        for part in markerParts {
            guard case .text(let segment) = part else {
                typed.append(part)
                continue
            }
            typed.append(contentsOf: extractToolLines(from: segment))
        }

        if typed.isEmpty {
            return .text("")
        }
        if typed.count == 1, case .text(let only) = typed[0] {
            return .text(only)
        }
        return .parts(typed)
    }

    private static func extractMarkers(from content: String) -> [ContentPart] {
        guard content.contains("<!--") else {
            return content.isEmpty ? [] : [.text(content)]
        }

        let fences = fencedUTF16Ranges(in: content)
        func isInFence(_ index: String.Index) -> Bool {
            let utf16Offset = index.utf16Offset(in: content)
            return fences.contains { utf16Offset >= $0.lowerBound && utf16Offset < $0.upperBound }
        }

        var parts: [ContentPart] = []
        var cursor = content.startIndex
        var searchStart = content.startIndex

        while let commentOpen = content.range(of: "<!--", range: searchStart..<content.endIndex) {
            if isInFence(commentOpen.lowerBound) {
                searchStart = commentOpen.upperBound
                continue
            }

            // Hidden review-result block: <!-- unleashd:buddy-review-result --> ... <!-- /unleashd:buddy-review-result -->
            if content[commentOpen.lowerBound...].hasPrefix(reviewResultStart),
               let endRange = content.range(of: reviewResultEnd, range: commentOpen.upperBound..<content.endIndex) {
                let textStart = stripPrecedingMCPToolLine(in: content, before: commentOpen.lowerBound, minBound: cursor)
                if textStart > cursor {
                    parts.append(.text(String(content[cursor..<textStart])))
                }
                cursor = endRange.upperBound
                searchStart = endRange.upperBound
                continue
            }

            guard let commentClose = content.range(of: "-->", range: commentOpen.upperBound..<content.endIndex) else {
                break
            }

            let inner = content[commentOpen.upperBound..<commentClose.lowerBound]
                .trimmingCharacters(in: .whitespacesAndNewlines)

            guard let colonIndex = inner.firstIndex(of: ":") else {
                searchStart = commentClose.upperBound
                continue
            }

            let kind = inner[..<colonIndex].trimmingCharacters(in: .whitespacesAndNewlines)
            guard markerKinds.contains(kind) else {
                searchStart = commentClose.upperBound
                continue
            }

            let payload = inner[inner.index(after: colonIndex)...].trimmingCharacters(in: .whitespacesAndNewlines)
            let textStart = stripPrecedingMCPToolLine(in: content, before: commentOpen.lowerBound, minBound: cursor)
            if textStart > cursor {
                parts.append(.text(String(content[cursor..<textStart])))
            }

            if let decoded = decodeMarker(kind: kind, payload: payload) {
                parts.append(decoded)
            }

            cursor = commentClose.upperBound
            searchStart = commentClose.upperBound
        }

        if cursor < content.endIndex {
            parts.append(.text(String(content[cursor...])))
        }

        return parts
    }

    /// Strips an optional preceding `🔧 mcp_tool\n` line attached to a legacy marker comment.
    private static func stripPrecedingMCPToolLine(
        in content: String,
        before markerStart: String.Index,
        minBound: String.Index
    ) -> String.Index {
        guard markerStart > minBound else { return markerStart }
        let prefix = content[minBound..<markerStart]
        // Walk back over whitespace immediately before the marker.
        var idx = prefix.endIndex
        var sawNewline = false
        while idx > prefix.startIndex {
            let prev = prefix.index(before: idx)
            let ch = prefix[prev]
            if ch == "\n" || ch == "\r" {
                sawNewline = true
                idx = prev
            } else if ch == " " || ch == "\t" {
                idx = prev
            } else {
                break
            }
        }
        guard sawNewline, idx > prefix.startIndex else { return markerStart }

        let lineStart = prefix[..<idx].lastIndex(of: "\n").map { prefix.index(after: $0) } ?? prefix.startIndex
        let line = prefix[lineStart..<idx].trimmingCharacters(in: .whitespaces)
        if line == "🔧 mcp_tool" || line == "🔧  mcp_tool" {
            return lineStart
        }
        return markerStart
    }

    private static func decodeMarker(kind: String, payload: String) -> ContentPart? {
        let decoder = JSONDecoder()
        switch kind {
        case "ask_user_question":
            guard let data = payload.data(using: .utf8),
                  let question = try? decoder.decode(AskUserQuestion.self, from: data) else {
                return nil
            }
            return .question(question)

        case "buddy_builder_result":
            let jsonString = payload.removingPercentEncoding ?? payload
            guard let data = jsonString.data(using: .utf8),
                  let event = try? decoder.decode(BuddyBuilderEvent.self, from: data) else {
                return nil
            }
            return .buddyBuilderResult(event)

        case "buddy_worker_thread":
            let jsonString = payload.removingPercentEncoding ?? payload
            guard let data = jsonString.data(using: .utf8),
                  let thread = try? decoder.decode(BuddyWorkerThread.self, from: data) else {
                return nil
            }
            return .buddyWorkerThread(thread)

        case "buddy_team_configuration":
            return nil

        default:
            return nil
        }
    }

    private static func extractToolLines(from text: String) -> [ContentPart] {
        guard !text.isEmpty else { return [] }

        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        var parts: [ContentPart] = []
        var textLines: [Substring] = []
        var fenceMarker: Character?
        var fenceLength = 0

        func flushText() {
            guard !textLines.isEmpty else { return }
            let joined = textLines.joined(separator: "\n")
            textLines.removeAll(keepingCapacity: true)
            if !joined.isEmpty {
                parts.append(.text(joined))
            }
        }

        for line in lines {
            let lineString = String(line)
            let wasFenced = fenceMarker != nil
            if let fence = parseFenceMarker(lineString) {
                if fenceMarker == nil {
                    fenceMarker = fence.char
                    fenceLength = fence.length
                } else if fence.char == fenceMarker, fence.length >= fenceLength, fence.infoIsEmpty {
                    fenceMarker = nil
                    fenceLength = 0
                }
            }

            if !wasFenced, fenceMarker == nil, let tool = parseLegacyToolLine(lineString) {
                flushText()
                parts.append(tool)
            } else {
                textLines.append(line)
            }
        }

        flushText()
        return parts
    }

    private static func parseLegacyToolLine(_ line: String) -> ContentPart? {
        guard let first = line.first else { return nil }
        // Match base scalar so variation selectors (e.g. U+FE0F on ✍️, ✏️, ▶️, 🗑️) match cleanly.
        guard let firstScalar = first.unicodeScalars.first,
              let matched = toolLinePrefixes.first(where: { $0.unicodeScalars.first == firstScalar }) else {
            return nil
        }
        _ = matched

        let afterEmoji = line.index(after: line.startIndex)
        guard afterEmoji < line.endIndex else { return nil }
        guard line[afterEmoji] == " " || line[afterEmoji] == "\t" else { return nil }

        let rest = line[afterEmoji...].drop(while: { $0 == " " || $0 == "\t" })
        guard !rest.isEmpty else { return nil }

        let name: String
        let displayText: String?
        if let wsIndex = rest.firstIndex(where: { $0 == " " || $0 == "\t" }) {
            name = String(rest[..<wsIndex])
            let trailing = rest[wsIndex...].trimmingCharacters(in: .whitespaces)
            displayText = trailing.isEmpty ? nil : trailing
        } else {
            name = String(rest)
            displayText = nil
        }

        guard !name.isEmpty else { return nil }
        return .tool(name: name, input: nil, displayText: displayText, status: nil)
    }

    private static func parseFenceMarker(_ line: String) -> (char: Character, length: Int, infoIsEmpty: Bool)? {
        var idx = line.startIndex
        var leadingSpaces = 0
        while idx < line.endIndex, line[idx] == " ", leadingSpaces < 3 {
            leadingSpaces += 1
            idx = line.index(after: idx)
        }
        guard idx < line.endIndex, line[idx] == "`" || line[idx] == "~" else {
            return nil
        }
        let marker = line[idx]
        var count = 0
        while idx < line.endIndex, line[idx] == marker {
            count += 1
            idx = line.index(after: idx)
        }
        guard count >= 3 else { return nil }
        let info = line[idx...].trimmingCharacters(in: .whitespaces)
        return (marker, count, info.isEmpty)
    }

    private static func fencedUTF16Ranges(in content: String) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        var fenceMarker: Character?
        var fenceLength = 0
        var offset = 0

        for line in content.split(separator: "\n", omittingEmptySubsequences: false) {
            let lineLen = line.utf16.count + 1
            let wasFenced = fenceMarker != nil
            if let fence = parseFenceMarker(String(line)) {
                if fenceMarker == nil {
                    fenceMarker = fence.char
                    fenceLength = fence.length
                } else if fence.char == fenceMarker, fence.length >= fenceLength, fence.infoIsEmpty {
                    fenceMarker = nil
                    fenceLength = 0
                }
            }
            if wasFenced || fenceMarker != nil {
                ranges.append(offset..<(offset + lineLen))
            }
            offset += lineLen
        }
        return ranges
    }
}

/// Extracts typed evidence references (such as `expedition:<id>`) from `Post.evidence`.
public enum PostEvidenceParser {
    public static let expeditionPrefix = "expedition:"

    /// Returns deduplicated, non-empty expedition IDs in original order.
    public static func expeditionIds(from evidence: [String]) -> [String] {
        var seen: Set<String> = []
        var ids: [String] = []
        for entry in evidence {
            let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix(expeditionPrefix) else { continue }
            let id = String(trimmed.dropFirst(expeditionPrefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, seen.insert(id).inserted else { continue }
            ids.append(id)
        }
        return ids
    }

    /// Returns the first `expedition:<id>` reference ID, matching `expeditionOfPost` in `expedition-data.ts`.
    public static func firstExpeditionId(from evidence: [String]) -> String? {
        expeditionIds(from: evidence).first
    }

    /// Returns evidence entries that are NOT `expedition:<id>` references so cards and raw rows never duplicate.
    public static func nonExpeditionEntries(from evidence: [String]) -> [String] {
        evidence.filter { entry in
            let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix(expeditionPrefix) else { return true }
            let id = String(trimmed.dropFirst(expeditionPrefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            return id.isEmpty
        }
    }
}
