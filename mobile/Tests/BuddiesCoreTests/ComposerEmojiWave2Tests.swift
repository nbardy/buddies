import BuddiesCore
import Foundation
import Testing

@Suite("EmojiCompletionEngine")
struct ComposerEmojiWave2Tests {
    private static let sampleCatalog: [EmojiCandidate] = [
        EmojiCandidate(emoji: "🔥", name: "fire", aliases: ["fire"], tags: ["burn", "hot"]),
        EmojiCandidate(emoji: "🚒", name: "fire_engine", aliases: ["fire_engine"], tags: ["truck"]),
        EmojiCandidate(emoji: "🧑‍🚒", name: "firefighter", aliases: ["firefighter"], tags: ["rescue"]),
        EmojiCandidate(emoji: "🐟", name: "fish", aliases: ["fish"], tags: ["sea"]),
        EmojiCandidate(emoji: "🎆", name: "fireworks", aliases: ["fireworks"], tags: ["celebration"]),
        EmojiCandidate(emoji: "❤️‍🔥", name: "heart_on_fire", aliases: ["heart_on_fire"], tags: ["love"]),
        EmojiCandidate(emoji: "🌶️", name: "hot_pepper", aliases: ["hot_pepper"], tags: ["spicy", "fire"]),
        EmojiCandidate(emoji: "🚀", name: "rocket", aliases: ["rocket"], tags: ["ship", "launch"]),
        EmojiCandidate(emoji: "😄", name: "smile", aliases: ["smile"], tags: ["happy"]),
        EmojiCandidate(emoji: "👍", name: "+1", aliases: ["+1", "thumbsup"], tags: ["approve"]),
        EmojiCandidate(emoji: "❤️", name: "heart", aliases: ["heart"], tags: ["love"]),
    ]

    @Test("detects :fire at start, after whitespace, and after opening brackets")
    func detectsValidTriggers() {
        let start = EmojiCompletionEngine.activeQuery(in: ":fire")
        #expect(start?.query == "fire")
        #expect(start.map { String(":fire"[$0.range]) } == ":fire")

        let afterSpace = EmojiCompletionEngine.activeQuery(in: "Ship it :fire")
        #expect(afterSpace?.query == "fire")

        let afterNewline = EmojiCompletionEngine.activeQuery(in: "Line one\n:ro")
        #expect(afterNewline?.query == "ro")

        for prefix in ["(", "[", "{"] {
            let draft = "\(prefix):fire"
            let trigger = EmojiCompletionEngine.activeQuery(in: draft)
            #expect(trigger?.query == "fire")
        }

        let plusOne = EmojiCompletionEngine.activeQuery(in: "looks good :+1")
        #expect(plusOne?.query == "+1")
    }

    @Test("enforces minimum query length and ignores closed shortcodes")
    func enforcesMinLengthAndClosed() {
        #expect(EmojiCompletionEngine.activeQuery(in: ":") == nil)
        #expect(EmojiCompletionEngine.activeQuery(in: ":f") == nil)
        #expect(EmojiCompletionEngine.activeQuery(in: ":fi")?.query == "fi")
        #expect(EmojiCompletionEngine.activeQuery(in: ":f", minQueryLength: 1)?.query == "f")
        #expect(EmojiCompletionEngine.activeQuery(in: ":", minQueryLength: 0)?.query == "")
        #expect(EmojiCompletionEngine.activeQuery(in: ":fire:") == nil)
        #expect(EmojiCompletionEngine.activeQuery(in: "done :fire: now") == nil)
    }

    @Test("skips URLs, ports, timestamps, and word-attached colons")
    func skipsURLsAndNonBoundaries() {
        #expect(EmojiCompletionEngine.activeQuery(in: "https://example.com:8080") == nil)
        #expect(EmojiCompletionEngine.activeQuery(in: "http://localhost:3000") == nil)
        #expect(EmojiCompletionEngine.activeQuery(in: "https://example.com/:fire") == nil)
        #expect(EmojiCompletionEngine.activeQuery(in: "Meet at 12:30") == nil)
        #expect(EmojiCompletionEngine.activeQuery(in: "foo:bar") == nil)

        // A valid trigger after a URL still activates.
        let afterURL = EmojiCompletionEngine.activeQuery(in: "See https://example.com:8080 :fire")
        #expect(afterURL?.query == "fire")
    }

    @Test("skips unclosed inline code spans and fenced code blocks")
    func skipsCodeSpansAndFences() {
        #expect(EmojiCompletionEngine.activeQuery(in: "`inline :fire") == nil)
        #expect(EmojiCompletionEngine.activeQuery(in: "``double ` :fire") == nil)
        #expect(EmojiCompletionEngine.activeQuery(in: "```\n:fire") == nil)
        #expect(EmojiCompletionEngine.activeQuery(in: "```swift\nlet map = :fire") == nil)
        #expect(EmojiCompletionEngine.activeQuery(in: "~~~\n:fire") == nil)
        #expect(EmojiCompletionEngine.activeQuery(in: "```swift\n`x`\n:fire") == nil)

        // Triggers outside closed code spans/fences remain active.
        #expect(EmojiCompletionEngine.activeQuery(in: "`a:b` :fire")?.query == "fire")
        #expect(EmojiCompletionEngine.activeQuery(in: "``inner ` tick`` :fire")?.query == "fire")
        #expect(EmojiCompletionEngine.activeQuery(in: "```\nlet x = :ignored\n```\n:fire")?.query == "fire")
        #expect(EmojiCompletionEngine.activeQuery(in: "~~~\nblock\n~~~\n:fire")?.query == "fire")
        #expect(EmojiCompletionEngine.activeQuery(in: "```code``` :fire")?.query == "fire")
    }

    @Test("ranks exact > prefix > substring > tag and uses frequency to order ties")
    func frequencyAndMatchRanking() {
        // Exact alias beats more-used prefix match; within prefix tier, usage wins.
        let usage = [
            "🎆": 10, // fireworks (prefix)
            "🚒": 3,  // fire_engine (prefix)
            "🐟": 8,  // fish (not matching "fire")
        ]
        let fireRanked = EmojiCompletionEngine.rank(
            query: "fire",
            in: Self.sampleCatalog,
            usage: usage,
            limit: 8
        )
        #expect(fireRanked.map(\.name) == [
            "fire",          // exact (tier 0)
            "fireworks",     // prefix (tier 1), usage 10
            "fire_engine",   // prefix (tier 1), usage 3
            "firefighter",   // prefix (tier 1), usage 0
            "heart_on_fire", // substring alias (tier 2)
            "hot_pepper",    // tag match (tier 3)
        ])

        // Shared prefix `:fi`: higher usage promotes `fish` above unused `fire`.
        let fiRanked = EmojiCompletionEngine.rank(
            query: "fi",
            in: Self.sampleCatalog,
            usage: ["🐟": 8, "🔥": 1],
            limit: 4
        )
        #expect(fiRanked.first?.name == "fish")
        #expect(fiRanked.dropFirst().first?.name == "fire")

        // Empty query puts recently used emoji first, then favorites without duplicates.
        // Note: `thumbsup` is an alias on `+1` in `sampleCatalog`.
        let emptyRanked = EmojiCompletionEngine.rank(
            query: "",
            in: Self.sampleCatalog,
            usage: ["🚀": 5, "😄": 2],
            limit: 4
        )
        #expect(emptyRanked.map(\.name) == ["rocket", "smile", "+1", "heart"])
    }

    @Test("splices selected emoji cleanly into draft replacing :query")
    func replacementSplicing() {
        let draft = "Deploying now :fi"
        let replaced = EmojiCompletionEngine.insertEmoji("🔥", into: draft)
        #expect(replaced == "Deploying now 🔥 ")

        // No active trigger leaves draft untouched.
        let unchanged = "https://example.com:8080"
        #expect(EmojiCompletionEngine.insertEmoji("🔥", into: unchanged) == unchanged)

        // Mid-string caret splice avoids doubling trailing whitespace.
        let mid = "Hello :fi world"
        let caret = mid.index(mid.startIndex, offsetBy: 9)
        let trigger = EmojiCompletionEngine.activeQuery(in: mid, caret: caret)
        #expect(trigger != nil)
        let spliced = trigger.map { EmojiCompletionEngine.splice(emoji: "🔥", into: mid, replacing: $0) }
        #expect(spliced == "Hello 🔥 world")
    }
}
