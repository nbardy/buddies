import BuddiesCore
import BuddiesWire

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
            return profileConfig(of: buddy, catalog: catalog).map(MentionReplyChoice.profile) ?? .serverDefault
        }
    }

    /// The config the picker opens at; nil when there is nothing known to start from.
    public var config: ConversationConfig? {
        switch self {
        case .chosen(let config), .seat(let config), .profile(let config): config
        case .serverDefault, .loading, .failed: nil
        }
    }

    public var isChosen: Bool {
        if case .chosen = self { return true }
        return false
    }

    public func label(catalog: ProviderCatalog?) -> String {
        switch self {
        case .loading: "Loading model…"
        case .failed: "Model unavailable · retry"
        case .serverDefault: "Default"
        case .chosen(let config), .seat(let config), .profile(let config):
            Self.summary(of: config, catalog: catalog)
        }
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
    /// family's newest (`supersededBy`, docs/patterns.md#model-family). Shorter than the desktop's
    /// "(auto-latest …)" so a chip fits a phone row.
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
            } else {
                let latest = provider?.models.first { $0.id == named?.supersededBy }
                name = latest?.displayName ?? named?.displayName ?? id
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

extension MentionParser {
    /// The Buddy ids the draft's `[@Name](buddy:id)` tokens mention, in order, once each.
    public static func mentionedIds(in text: String) -> [String] {
        var seen = Set<String>()
        return text.matches(of: /\[@[^\]]*\]\(buddy:([^)\s]+)\)/).compactMap { match in
            let id = String(match.1)
            return seen.insert(id).inserted ? id : nil
        }
    }

    /// The workspace Buddies the draft mentions, in order (desktop `mentionedBuddies`).
    public static func mentionedBuddies(in text: String, among buddies: [Buddy]) -> [Buddy] {
        mentionedIds(in: text).compactMap { id in buddies.first { $0.id == id } }
    }
}
