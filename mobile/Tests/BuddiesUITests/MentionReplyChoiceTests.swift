import BuddiesCore
import BuddiesUI
import BuddiesWire
import Testing

@Suite("MentionReplyChoice")
struct MentionReplyChoiceTests {
    private static func buddy(_ id: String, provider: String? = nil, model: String? = nil) -> Buddy {
        Buddy(
            id: id, workspaceId: "ws", slug: id, name: id.capitalized, role: "Engineer",
            status: .active, provider: provider, model: model, maxActiveRuns: 1,
            createdAt: "2026-01-01T00:00:00Z"
        )
    }

    private static let opus = ConversationConfig(provider: "claude", model: .explicit(modelId: "claude-opus-5"))
    private static let astra = ConversationConfig(provider: "codex", model: .explicit(modelId: "gpt-6.3-astra"))

    // The server refuses the whole post when mentionConfigs names a Buddy the body does not
    // mention, so a pick for a mention the owner deleted must not be sent.
    @Test("sends picks only for Buddies the text still mentions, in mention order, once each")
    func sentPicksFollowTheText() {
        let text = "[@Bo](buddy:b) and [@Al](buddy:a), again [@Bo](buddy:b)"
        let picks = ["a": Self.opus, "b": Self.astra, "gone": Self.opus]
        let sent = MentionReplyChoice.mentionConfigs(for: text, picks: picks)
        #expect(sent == [
            OwnerPostMentionConfig(buddyId: "b", config: Self.astra),
            OwnerPostMentionConfig(buddyId: "a", config: Self.opus),
        ])
    }

    @Test("a pick beats the thread seat, which beats the profile; unpinned with no seat is Default")
    func precedence() {
        let pinned = Self.buddy("a", provider: "claude", model: "claude-opus-5")
        let seat = ThreadSeat(buddyId: "a", config: Self.astra)
        let catalog = ProviderCatalog(
            revision: "test",
            providers: [
                CatalogProvider(
                    id: "claude",
                    displayName: "Claude Code",
                    shortName: "Claude",
                    models: [
                        CatalogModel(id: "claude-sonnet-5", displayName: "Claude Sonnet 5"),
                        CatalogModel(id: "claude-opus-5", displayName: "Claude Opus 5"),
                    ],
                    defaultModelId: "claude-sonnet-5"
                ),
                CatalogProvider(
                    id: "codex",
                    displayName: "Codex",
                    shortName: "Codex",
                    models: [
                        CatalogModel(id: "gpt-6.3-astra", displayName: "GPT-6.3 Astra"),
                    ],
                    defaultModelId: "gpt-6.3-astra"
                ),
            ]
        )

        #expect(MentionReplyChoice.resolve(buddy: pinned, picks: ["a": Self.opus], seats: .loaded([seat]), catalog: catalog) == .chosen(Self.opus))
        #expect(MentionReplyChoice.resolve(buddy: pinned, picks: [:], seats: .loaded([seat]), catalog: catalog) == .seat(Self.astra))
        #expect(MentionReplyChoice.resolve(buddy: pinned, picks: [:], seats: .loaded([]), catalog: catalog) == .profile(Self.opus))
        #expect(MentionReplyChoice.resolve(buddy: Self.buddy("u"), picks: [:], seats: .loaded([]), catalog: catalog) == .serverDefault)
        #expect(MentionReplyChoice.resolve(buddy: pinned, picks: [:], seats: .idle, catalog: catalog) == .loading)
        #expect(MentionReplyChoice.resolve(buddy: pinned, picks: [:], seats: .failed("x"), catalog: catalog) == .failed)
    }

    @Test("resolves unique exact @Name, blocks foreign ids without retargeting, and flags ambiguous names")
    func referenceResolutionGuards() {
        let lead = Buddy(
            id: "b-local", workspaceId: "ws", slug: "lead", name: "Lead", role: "Lead",
            status: .active, maxActiveRuns: 1, createdAt: "2026-01-01T00:00:00Z"
        )
        let alex1 = Buddy(
            id: "b-a1", workspaceId: "ws", slug: "alex-1", name: "Alex", role: "Eng",
            status: .active, maxActiveRuns: 1, createdAt: "2026-01-01T00:00:00Z"
        )
        let alex2 = Buddy(
            id: "b-a2", workspaceId: "ws", slug: "alex-2", name: "Alex", role: "Ops",
            status: .active, maxActiveRuns: 1, createdAt: "2026-01-01T00:00:00Z"
        )
        let roster = [lead, alex1, alex2]

        // Foreign explicit id stays untouched and is reported even when a local Buddy shares the name.
        let foreign = MentionParser.resolveReferences(in: "ask [@Lead](buddy:b-other)", buddies: roster)
        #expect(foreign.foreign == ["@Lead"])
        #expect(foreign.mentioned.isEmpty)
        #expect(foreign.body == "ask [@Lead](buddy:b-other)")

        // Ambiguous exact name warns and stays text.
        let ambiguous = MentionParser.resolveReferences(in: "hi @Alex", buddies: roster)
        #expect(ambiguous.ambiguous == ["@Alex"])
        #expect(ambiguous.mentioned.isEmpty)
        #expect(ambiguous.body == "hi @Alex")

        // Unique exact name resolves on send; code spans and emails stay untouched.
        let resolved = MentionParser.resolveReferences(
            in: "ping @Lead, keep `@Lead` and lead@example.com",
            buddies: roster
        )
        #expect(resolved.foreign.isEmpty)
        #expect(resolved.ambiguous.isEmpty)
        #expect(resolved.body == "ping [@Lead](buddy:b-local), keep `@Lead` and lead@example.com")
        #expect(resolved.mentioned.map(\.id) == ["b-local"])
    }

    @Test("summary appends auto-latest family name for superseded unpinned models")
    func summaryIncludesAutoLatest() {
        let catalog = ProviderCatalog(
            revision: "test",
            providers: [
                CatalogProvider(
                    id: "codex",
                    displayName: "Codex",
                    shortName: "Codex",
                    models: [
                        CatalogModel(id: "gpt-6.2-astra", displayName: "GPT-6.2 Astra", supersededBy: "gpt-6.3-astra"),
                        CatalogModel(id: "gpt-6.3-astra", displayName: "GPT-6.3 Astra"),
                    ],
                    defaultModelId: "gpt-6.3-astra",
                    supportsRequiredMcp: true
                ),
            ]
        )
        let unpinned = MentionReplyChoice.profile(
            ConversationConfig(provider: "codex", model: .explicit(modelId: "gpt-6.2-astra"))
        )
        let pinned = MentionReplyChoice.profile(
            ConversationConfig(provider: "codex", model: .explicit(modelId: "gpt-6.2-astra", exact: true))
        )
        #expect(unpinned.label(catalog: catalog) == "GPT-6.3 Astra (auto-latest Astra)")
        #expect(pinned.label(catalog: catalog) == "GPT-6.2 Astra (pinned)")
    }

    @Test("read-only reasons match group DMs (>2 members) and archived channels")
    func readOnlyReasons() {
        let groupDm = Channel(
            id: "c1", workspaceId: "ws",
            kind: .direct(members: [.owner, .buddy(id: "a"), .buddy(id: "b")]),
            createdBy: .owner, createdAt: "2026-01-01T00:00:00Z"
        )
        let oneToOne = Channel(
            id: "c2", workspaceId: "ws",
            kind: .direct(members: [.owner, .buddy(id: "a")]),
            createdBy: .owner, createdAt: "2026-01-01T00:00:00Z"
        )
        let archived = Channel(
            archivedAt: "2026-02-01T00:00:00Z", id: "c3", workspaceId: "ws",
            kind: .public(name: "old", purpose: ""),
            createdBy: .owner, createdAt: "2026-01-01T00:00:00Z"
        )
        #expect(ComposerReadOnlyReason.forChannel(groupDm) == .groupDM)
        #expect(ComposerReadOnlyReason.forChannel(groupDm)?.notice?.contains("read-only") == true)
        #expect(ComposerReadOnlyReason.forChannel(oneToOne) == nil)
        #expect(ComposerReadOnlyReason.forChannel(archived) == .archived)
        #expect(ComposerReadOnlyReason.forChannel(archived)?.notice == nil)
    }
}
