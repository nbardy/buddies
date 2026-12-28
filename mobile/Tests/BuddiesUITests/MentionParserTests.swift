import BuddiesUI
import BuddiesWire
import Foundation
import Testing

@Suite("MentionParser")
struct MentionParserTests {
    private static func makeBuddy(
        id: String,
        slug: String,
        name: String,
        role: String = "Engineer",
        status: BuddyStatus = .active
    ) -> Buddy {
        Buddy(
            id: id,
            workspaceId: "ws-1",
            slug: slug,
            name: name,
            role: role,
            status: status,
            maxActiveRuns: 2,
            createdAt: "2026-01-01T00:00:00Z"
        )
    }

    @Test("token formats exact server wire syntax and strips brackets from names")
    func tokenFormatting() {
        let normal = Self.makeBuddy(id: "b-1", slug: "atlas", name: "Atlas Prime")
        #expect(MentionParser.token(for: normal) == "[@Atlas Prime](buddy:b-1)")

        let bracketed = Self.makeBuddy(id: "b-2", slug: "lead", name: "Nova [Lead]")
        #expect(MentionParser.token(for: bracketed) == "[@Nova Lead](buddy:b-2)")
    }

    @Test("activeMentionQuery detects valid mentions and ignores invalid contexts")
    func activeMentionQueryDetection() {
        let start = MentionParser.activeMentionQuery(in: "@al")
        #expect(start?.query == "al")

        let bare = MentionParser.activeMentionQuery(in: "@")
        #expect(bare?.query == "")

        let afterSpace = MentionParser.activeMentionQuery(in: "Hello @bo")
        #expect(afterSpace?.query == "bo")

        let afterTab = MentionParser.activeMentionQuery(in: "Hello\t@nova")
        #expect(afterTab?.query == "nova")

        let secondMention = MentionParser.activeMentionQuery(in: "[@Alice](buddy:b1) @ch")
        #expect(secondMention?.query == "ch")

        let exactLimit = "@" + String(repeating: "a", count: MentionParser.maxQueryLength)
        #expect(MentionParser.activeMentionQuery(in: exactLimit)?.query.count == MentionParser.maxQueryLength)

        // Ignored cases
        #expect(MentionParser.activeMentionQuery(in: "foo@bar") == nil)
        #expect(MentionParser.activeMentionQuery(in: "email me at user@example.com") == nil)
        #expect(MentionParser.activeMentionQuery(in: "[@Alice](buddy:b1)") == nil)
        #expect(MentionParser.activeMentionQuery(in: "[@Alice](buddy:b1) hello") == nil)
        #expect(MentionParser.activeMentionQuery(in: "@first\nsecond") == nil)

        let overLimit = "@" + String(repeating: "a", count: MentionParser.maxQueryLength + 1)
        #expect(MentionParser.activeMentionQuery(in: overLimit) == nil)
    }

    @Test("insertMention replaces active query or appends cleanly with trailing space")
    func insertMentionBehavior() {
        let atlas = Self.makeBuddy(id: "b-atlas", slug: "atlas", name: "Atlas")

        #expect(
            MentionParser.insertMention(buddy: atlas, into: "Hey @at") == "Hey [@Atlas](buddy:b-atlas) "
        )
        #expect(
            MentionParser.insertMention(buddy: atlas, into: "@") == "[@Atlas](buddy:b-atlas) "
        )
        #expect(
            MentionParser.insertMention(buddy: atlas, into: "") == "[@Atlas](buddy:b-atlas) "
        )
        #expect(
            MentionParser.insertMention(buddy: atlas, into: "Hello") == "Hello [@Atlas](buddy:b-atlas) "
        )
        #expect(
            MentionParser.insertMention(buddy: atlas, into: "Hello ") == "Hello [@Atlas](buddy:b-atlas) "
        )
    }

    @Test("matchingBuddies excludes archived buddies and ranks fuzzy matches")
    func matchingBuddiesRankingAndArchiveFilter() {
        let buddies = [
            Self.makeBuddy(id: "1", slug: "arch", name: "Alpha Archived", status: .archived),
            Self.makeBuddy(id: "2", slug: "ops", name: "Brand Analyst"),
            Self.makeBuddy(id: "3", slug: "sre", name: "Alpha"),
            Self.makeBuddy(id: "4", slug: "slug-only", name: "Sentinel", status: .active),
            Self.makeBuddy(id: "5", slug: "qa", name: "Calm"),
        ]

        let matches = MentionParser.matchingBuddies(query: "al", in: buddies)
        #expect(!matches.contains(where: { $0.id == "1" }))
        #expect(matches.first?.id == "3")
        #expect(matches.contains(where: { $0.id == "2" }))
        #expect(matches.contains(where: { $0.id == "5" }))

        let emptyQueryMatches = MentionParser.matchingBuddies(query: "", in: buddies)
        #expect(!emptyQueryMatches.contains(where: { $0.id == "1" }))
        #expect(emptyQueryMatches.count == 4)

        let limited = MentionParser.matchingBuddies(query: "", in: buddies, limit: 2)
        #expect(limited.count == 2)

        let slugMatches = MentionParser.matchingBuddies(query: "slug-only", in: buddies)
        #expect(slugMatches.map(\.id) == ["4"])
    }
}
