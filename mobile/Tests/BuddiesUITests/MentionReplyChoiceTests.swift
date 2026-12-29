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
        let catalog = PreviewFixtures.providerCatalog

        #expect(MentionReplyChoice.resolve(buddy: pinned, picks: ["a": Self.opus], seats: .loaded([seat]), catalog: catalog) == .chosen(Self.opus))
        #expect(MentionReplyChoice.resolve(buddy: pinned, picks: [:], seats: .loaded([seat]), catalog: catalog) == .seat(Self.astra))
        #expect(MentionReplyChoice.resolve(buddy: pinned, picks: [:], seats: .loaded([]), catalog: catalog) == .profile(Self.opus))
        #expect(MentionReplyChoice.resolve(buddy: Self.buddy("u"), picks: [:], seats: .loaded([]), catalog: catalog) == .serverDefault)
        #expect(MentionReplyChoice.resolve(buddy: pinned, picks: [:], seats: .idle, catalog: catalog) == .loading)
        #expect(MentionReplyChoice.resolve(buddy: pinned, picks: [:], seats: .failed("x"), catalog: catalog) == .failed)
    }
}
