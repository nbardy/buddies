import BuddiesCore
import BuddiesWire
import Foundation

/// What a mentioned Buddy's reply will run on, as its composer chip shows it. Port of the
/// desktop `MentionChoice` (`client/src/components/buddies/channel-text.ts`): the chip starts at
/// the Buddy's seat in this thread, not an independent default, so a pick is a change from what
/// would run anyway.
public enum MentionReplyChoice: Sendable, Equatable {
    /// The owner's pick in this draft; the only kind sent as `mentionConfigs`.
    case chosen(ConversationConfig)
    /// The Buddy's latest seat in this thread: what its next reply runs on.
    case seat(ConversationConfig)
    /// A profile that names its harness, for a Buddy with no seat here yet.
    case profile(ConversationConfig)
    /// An unpinned profile with no seat: the server runs it on the install's agent, which this
    /// app does not read, so the chip says "Default" rather than guess.
    case serverDefault
    /// The Buddy's resolved provider is missing/uninstalled in the loaded catalog, or the catalog
    /// has no available harnesses at all. The reply would fail, so the chip warns explicitly.
    case noAgent(provider: String?)
    /// A Buddy whose model/harness cannot be resolved to any known provider in the loaded catalog.
    case unreported
    case loading
    /// The thread's seats could not be read. Send still works (the server resolves the seat);
    /// the chip is a retry.
    case failed

    public static func resolve(
        buddy: Buddy,
        picks: [String: ConversationConfig],
        seats: ThreadSeatsState,
        catalog: ProviderCatalog?
    ) -> MentionReplyChoice {
        if let pick = picks[buddy.id] { return .chosen(pick) }
        switch seats {
        case .idle, .loading:
            return .loading
        case .failed:
            return .failed
        case .loaded(let seats):
            if let seat = seats.first(where: { $0.buddyId == buddy.id }) { return .seat(seat.config) }
            if let explicit = buddy.provider?.trimmingCharacters(in: .whitespacesAndNewlines),
               !explicit.isEmpty,
               let catalog,
               !catalog.providers.contains(where: { $0.id == explicit }) {
                return .noAgent(provider: explicit)
            }
            if let config = profileConfig(of: buddy, catalog: catalog) {
                return .profile(config)
            }
            if let catalog {
                if let model = buddy.model?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !model.isEmpty,
                   !catalog.providers.contains(where: { $0.models.contains { $0.id == model } }) {
                    return .unreported
                }
                if catalog.providers.isEmpty {
                    return .noAgent(provider: nil)
                }
            }
            return .serverDefault
        }
    }

    /// The config the picker opens at; nil when there is nothing known to start from.
    public var config: ConversationConfig? {
        switch self {
        case .chosen(let config), .seat(let config), .profile(let config): config
        case .serverDefault, .noAgent, .unreported, .loading, .failed: nil
        }
    }

    public var isChosen: Bool {
        if case .chosen = self { return true }
        return false
    }

    public var isSeat: Bool {
        if case .seat = self { return true }
        return false
    }

    /// Matches desktop `ChannelComposer.tsx`: loading, unreported, and no-agent chips are disabled.
    public var isInteractive: Bool {
        switch self {
        case .loading, .noAgent, .unreported: false
        case .chosen, .seat, .profile, .serverDefault, .failed: true
        }
    }

    public var isWarning: Bool {
        if case .noAgent = self { return true }
        return false
    }

    public var chipHint: String {
        switch self {
        case .loading:
            "Loading this thread’s reply model"
        case .failed:
            "Could not read this thread’s reply model. Tap to retry; Send still works."
        case .unreported:
            "This Buddy runs on a harness the picker does not know"
        case .noAgent(let provider):
            if let provider, !provider.isEmpty {
                "Provider \(provider) is not installed on this server, so this Buddy cannot reply."
            } else {
                "No agent is installed, so this Buddy cannot reply. Install Claude Code or Codex from Setup."
            }
        case .chosen, .seat, .profile, .serverDefault:
            "Choose the model for this reply"
        }
    }

    public func label(catalog: ProviderCatalog?) -> String {
        switch self {
        case .loading: "Loading model…"
        case .failed: "Model unavailable · retry"
        case .serverDefault: "Default"
        case .unreported: "default"
        case .noAgent(let provider):
            if let provider, !provider.isEmpty {
                "Needs \(provider)"
            } else {
                "Needs an agent"
            }
        case .chosen(let config), .seat(let config), .profile(let config):
            Self.summary(of: config, catalog: catalog)
        }
    }

    /// Family name from a model display name (words without digits, e.g. "GPT-6.3 Astra" -> "Astra").
    /// Matches web `buddyModelLabel` (`client/src/views/config/config-options.ts`).
    public static func familyName(of displayName: String) -> String {
        displayName
            .split(separator: " ")
            .filter { !$0.contains(where: \.isNumber) }
            .joined(separator: " ")
    }

    /// A pinned profile's config, mapped like the server's seat creation
    /// (`shared/src/config-mapping.ts` `buddyExecutionPreferences`): an explicit provider, or a
    /// model that exactly one catalog harness lists. Nil for an unpinned profile.
    static func profileConfig(of buddy: Buddy, catalog: ProviderCatalog?) -> ConversationConfig? {
        let model = buddy.model.flatMap { $0.isEmpty ? nil : $0 }
        let provider: String?
        if let explicit = buddy.provider, !explicit.isEmpty {
            provider = explicit
        } else if let model {
            let matches = catalog?.providers.filter { $0.models.contains { $0.id == model } } ?? []
            provider = matches.count == 1 ? matches[0].id : nil
        } else {
            provider = nil
        }
        guard let provider else { return nil }
        let effort = buddy.reasoningEffort.flatMap { $0.isEmpty ? nil : $0 }
        return ConversationConfig(
            provider: provider,
            model: model.map { ModelSelection.explicit(modelId: $0, exact: buddy.modelExact == true ? true : nil) } ?? .default,
            reasoning: effort.map { ReasoningSelection.explicit(effort: $0) } ?? .default
        )
    }

    /// "Model · effort", naming the model that actually runs: an unpinned model rolls to its
    /// family's newest (`supersededBy`, docs/patterns.md#model-family).
    static func summary(of config: ConversationConfig, catalog: ProviderCatalog?) -> String {
        let provider = catalog?.providers.first { $0.id == config.provider }
        let name: String
        switch config.model {
        case .default:
            let id = provider?.defaultModelId
            name = provider?.models.first { $0.id == id }?.displayName ?? id ?? provider?.displayName ?? config.provider
        case .explicit(let id, let exact):
            let named = provider?.models.first { $0.id == id }
            if exact == true {
                name = "\(named?.displayName ?? id) (pinned)"
            } else if let latest = provider?.models.first(where: { $0.id == named?.supersededBy }) {
                let family = familyName(of: latest.displayName)
                name = "\(latest.displayName) (auto-latest\(family.isEmpty ? "" : " \(family)"))"
            } else {
                name = named?.displayName ?? id
            }
        }
        let effort: String? = switch config.reasoning {
        case .explicit(let effort): effort
        case .disabled: "no reasoning"
        case .default: nil
        }
        return effort.map { "\(name) · \($0)" } ?? name
    }

    /// The picks to send with `text`: only Buddies it still mentions, because the server refuses
    /// a `mentionConfigs` entry for a Buddy the post does not mention.
    public static func mentionConfigs(
        for text: String,
        picks: [String: ConversationConfig]
    ) -> [OwnerPostMentionConfig] {
        MentionParser.mentionedIds(in: text).compactMap { id in
            picks[id].map { OwnerPostMentionConfig(buddyId: id, config: $0) }
        }
    }
}

/// A resolved piece of a channel post body, matching `shared/src/body-references.ts`.
public enum BodyPiece: Sendable, Equatable {
    case text(raw: String)
    case opaque(raw: String)
    case buddy(raw: String, id: String, label: String)
    case task(raw: String, id: String, label: String)
}

public struct ResolvedMention: Sendable, Equatable {
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

/// Output of resolving explicit tokens and exact `@Name` references against a workspace roster.
public struct ReferenceResolution: Sendable, Equatable {
    public let body: String
    public let mentioned: [ResolvedMention]
    public let ambiguous: [String]
    /// Explicit `[@Label](buddy:id)` tokens whose id is not on the roster: Send is blocked.
    public let foreign: [String]

    public init(
        body: String,
        mentioned: [ResolvedMention],
        ambiguous: [String],
        foreign: [String]
    ) {
        self.body = body
        self.mentioned = mentioned
        self.ambiguous = ambiguous
        self.foreign = foreign
    }
}

extension MentionParser {
    private static let spanRegex = try! NSRegularExpression(
        pattern: #"(```[\s\S]*?```|~~~[\s\S]*?~~~|`[^`\n]*`)|\[([^\]]*)\]\(([^)]*)\)"#
    )
    private static let schemeRegex = try! NSRegularExpression(
        pattern: #"^(buddy|task):([A-Za-z0-9_-]+)$"#
    )
    private static let atRegex = try! NSRegularExpression(
        pattern: #"(^|[^\w@./-])@"#
    )

    /// Splits a Markdown post body into ordered pieces skipping code fences/spans and non-app links.
    public static func bodyPieces(in body: String) -> [BodyPiece] {
        let ns = body as NSString
        let fullRange = NSRange(location: 0, length: ns.length)
        var pieces: [BodyPiece] = []
        var cursor = 0

        for match in spanRegex.matches(in: body, range: fullRange) {
            if match.range.location > cursor {
                let textRange = NSRange(location: cursor, length: match.range.location - cursor)
                pieces.append(.text(raw: ns.substring(with: textRange)))
            }
            let raw = ns.substring(with: match.range)
            if match.range(at: 1).location != NSNotFound {
                pieces.append(.opaque(raw: raw))
            } else {
                let label = ns.substring(with: match.range(at: 2))
                let destination = ns.substring(with: match.range(at: 3))
                pieces.append(linkPiece(raw: raw, label: label, destination: destination))
            }
            cursor = match.range.location + match.range.length
        }
        if cursor < ns.length {
            pieces.append(.text(raw: ns.substring(from: cursor)))
        }
        return pieces
    }

    private static func linkPiece(raw: String, label: String, destination: String) -> BodyPiece {
        let nsDest = destination as NSString
        let destRange = NSRange(location: 0, length: nsDest.length)
        guard let scheme = schemeRegex.firstMatch(in: destination, range: destRange) else {
            return .opaque(raw: raw)
        }
        let kind = nsDest.substring(with: scheme.range(at: 1))
        let id = nsDest.substring(with: scheme.range(at: 2))
        if kind == "task" {
            return .task(raw: raw, id: id, label: label)
        }
        if label.count > 1 && label.hasPrefix("@") {
            return .buddy(raw: raw, id: id, label: String(label.dropFirst()))
        }
        return .opaque(raw: raw)
    }

    /// Resolves explicit tokens and exact unique `@Name` mentions against `buddies`.
    /// Foreign `buddy:<id>` tokens stay untouched and are never retargeted to a same-named local Buddy.
    public static func resolveReferences(in body: String, buddies: [Buddy]) -> ReferenceResolution {
        let buddiesById = Dictionary(buddies.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        // Longest name first so "@Wave_sim CEO" never half-matches "@Wave_sim".
        let sortedRoster = buddies.sorted { $0.name.count > $1.name.count }
        var nameCounts: [String: Int] = [:]
        for buddy in buddies {
            nameCounts[buddy.name.lowercased(), default: 0] += 1
        }

        var out = ""
        var prose = ""
        var mentioned: [ResolvedMention] = []
        var mentionedSeen = Set<String>()
        var ambiguous: [String] = []
        var ambiguousSeen = Set<String>()
        var foreign: [String] = []
        var foreignSeen = Set<String>()

        func recordMention(_ buddy: Buddy) {
            if mentionedSeen.insert(buddy.id).inserted {
                mentioned.append(ResolvedMention(id: buddy.id, name: buddy.name))
            }
        }

        func flushProse() {
            guard !prose.isEmpty else { return }
            let ns = prose as NSString
            let fullRange = NSRange(location: 0, length: ns.length)
            var cursor = 0
            var lastEnd = 0

            for match in atRegex.matches(in: prose, range: fullRange) {
                let prefixLen = match.range(at: 1).length
                let atLoc = match.range.location + prefixLen
                if atLoc < lastEnd { continue }
                let afterAt = atLoc + 1
                let rest = ns.substring(from: afterAt)
                let restLower = rest.lowercased()

                let quotedEnd: Int?
                let quotedCandidate: String?
                if rest.hasPrefix("\""), let closeIdx = rest.dropFirst().firstIndex(of: "\"") {
                    let inner = String(rest[rest.index(after: rest.startIndex)..<closeIdx])
                    quotedCandidate = inner.lowercased()
                    quotedEnd = (String(rest[...closeIdx]) as NSString).length
                } else {
                    quotedCandidate = nil
                    quotedEnd = nil
                }

                let matchedBuddy = sortedRoster.first { buddy in
                    let target = buddy.name.lowercased()
                    if let quotedCandidate {
                        return quotedCandidate == target
                    }
                    guard restLower.hasPrefix(target) else { return false }
                    let afterMatch = restLower.index(restLower.startIndex, offsetBy: target.count, limitedBy: restLower.endIndex)
                    guard let afterMatch, afterMatch < restLower.endIndex else { return true }
                    let nextChar = restLower[afterMatch]
                    return !isWordChar(nextChar)
                }

                guard let buddy = matchedBuddy else { continue }
                let displayTag = "@\(buddy.name)"
                if (nameCounts[buddy.name.lowercased()] ?? 0) > 1 {
                    if ambiguousSeen.insert(displayTag).inserted {
                        ambiguous.append(displayTag)
                    }
                    continue
                }

                let matchedLen = quotedEnd ?? (buddy.name as NSString).length
                let totalLen = 1 + matchedLen
                if atLoc > cursor {
                    out += ns.substring(with: NSRange(location: cursor, length: atLoc - cursor))
                }
                out += token(for: buddy)
                recordMention(buddy)
                cursor = atLoc + totalLen
                lastEnd = cursor
            }

            if cursor < ns.length {
                out += ns.substring(from: cursor)
            }
            prose = ""
        }

        for piece in bodyPieces(in: body) {
            switch piece {
            case .text(let raw):
                prose += raw
            case .opaque(let raw), .task(let raw, _, _):
                flushProse()
                out += raw
            case .buddy(let raw, let id, let label):
                flushProse()
                if let current = buddiesById[id] {
                    out += token(for: current)
                    recordMention(current)
                } else {
                    let tag = "@\(label)"
                    if foreignSeen.insert(tag).inserted {
                        foreign.append(tag)
                    }
                    out += raw
                }
            }
        }
        flushProse()

        return ReferenceResolution(
            body: out,
            mentioned: mentioned,
            ambiguous: ambiguous,
            foreign: foreign
        )
    }

    private static func isWordChar(_ char: Character) -> Bool {
        char.isLetter || char.isNumber || char == "_"
    }

    /// The Buddy ids the draft's `[@Name](buddy:id)` tokens mention, in order, once each.
    public static func mentionedIds(in text: String) -> [String] {
        var seen = Set<String>()
        return bodyPieces(in: text).compactMap { piece in
            guard case .buddy(_, let id, _) = piece else { return nil }
            return seen.insert(id).inserted ? id : nil
        }
    }

    /// The workspace Buddies the draft mentions (tokens and exact unique `@Name`s), in order.
    public static func mentionedBuddies(in text: String, among buddies: [Buddy]) -> [Buddy] {
        let byId = Dictionary(buddies.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return resolveReferences(in: text, buddies: buddies).mentioned.compactMap { byId[$0.id] }
    }

    /// Explicit Buddy tokens whose id is not in `buddies` (removed, archived, or external).
    public static func foreignMentions(in text: String, buddies: [Buddy]) -> [String] {
        resolveReferences(in: text, buddies: buddies).foreign
    }

    /// Exact `@Name` spans matching more than one Buddy in `buddies`.
    public static func ambiguousNames(in text: String, buddies: [Buddy]) -> [String] {
        resolveReferences(in: text, buddies: buddies).ambiguous
    }

    /// The canonical post body to send: exact unique `@Name`s become tokens and known tokens update labels.
    public static func sendBody(for text: String, buddies: [Buddy]) -> String {
        resolveReferences(in: text, buddies: buddies).body.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
