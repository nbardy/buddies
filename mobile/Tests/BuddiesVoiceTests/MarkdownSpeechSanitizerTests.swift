import BuddiesVoice
import Foundation
import Testing

@Suite("MarkdownSpeechSanitizer")
struct MarkdownSpeechSanitizerTests {
    @Test("Returns empty string for empty input")
    func emptyInput() {
        #expect(MarkdownSpeechSanitizer.sanitize("") == "")
    }

    @Test("Replaces closed fenced code blocks with spoken cue")
    func closedFencedCodeBlocks() {
        let backtickFence = """
        Before
        ```swift
        let answer = 42
        print(answer)
        ```
        After
        """
        #expect(MarkdownSpeechSanitizer.sanitize(backtickFence) == "Before code block omitted. After")

        let tildeFence = """
        Start
        ~~~bash
        echo "hello"
        ~~~
        End
        """
        #expect(MarkdownSpeechSanitizer.sanitize(tildeFence) == "Start code block omitted. End")
    }

    @Test("Replaces unclosed trailing fenced code blocks during streaming")
    func unclosedFencedCodeBlocks() {
        let unclosedBacktick = "Look at this:\n```swift\nfunc run() {\n    return\n"
        #expect(MarkdownSpeechSanitizer.sanitize(unclosedBacktick) == "Look at this: code block omitted.")

        let unclosedTilde = "Snippet:\n~~~python\ndef f():\n    pass"
        #expect(MarkdownSpeechSanitizer.sanitize(unclosedTilde) == "Snippet: code block omitted.")
    }

    @Test("Strips inline code backticks while preserving contents")
    func inlineCodeBackticks() {
        let input = "Run `swift test` and check `Result<Int, Error>`."
        #expect(MarkdownSpeechSanitizer.sanitize(input) == "Run swift test and check Result<Int, Error>.")
    }

    @Test("Converts Buddies mentions to plain names")
    func buddyMentions() {
        let input = "Hey [@Atlas Prime](buddy:buddy-123) and [@Nova](buddy:n1), please review."
        #expect(MarkdownSpeechSanitizer.sanitize(input) == "Hey Atlas Prime and Nova, please review.")
    }

    @Test("Extracts labels from markdown links and alt text from images")
    func linksAndImages() {
        let input = "See [the docs](https://example.com/docs) and ![architecture diagram](/tmp/arch.png)."
        #expect(MarkdownSpeechSanitizer.sanitize(input) == "See the docs and architecture diagram.")

        let emptyAlt = "Look: ![](/tmp/blank.png) done."
        #expect(MarkdownSpeechSanitizer.sanitize(emptyAlt) == "Look: done.")
    }

    @Test("Strips raw URLs, autolinks, and www links")
    func rawURLsAndAutolinks() {
        let input = "Visit https://example.com/path or http://foo.bar/baz or www.example.org and <mailto:hi@example.com> now."
        #expect(MarkdownSpeechSanitizer.sanitize(input) == "Visit or or and now.")
    }

    @Test("Strips headings, bullets, ordered lists, blockquotes, and emphasis markers")
    func structuralAndEmphasisMarkers() {
        let input = """
        # Main Title
        ## Sub Title
        > Quoted **important** note
        - First *italic* item
        * Second ***bold italic*** item
        + [x] Completed ~~old~~ task
        1. Ordered __underline__ step
        2) Another _emphasized_ step
        ---
        """
        let expected = "Main Title Sub Title Quoted important note First italic item Second bold italic item Completed old task Ordered underline step Another emphasized step"
        #expect(MarkdownSpeechSanitizer.sanitize(input) == expected)
    }

    @Test("Preserves snake_case identifiers while removing standalone underscore emphasis")
    func preservesSnakeCase() {
        let input = "Use `my_func_name` or plain foo_bar_baz with _real emphasis_ and __strong_name__."
        #expect(MarkdownSpeechSanitizer.sanitize(input) == "Use my_func_name or plain foo_bar_baz with real emphasis and strong_name.")
    }

    @Test("Strips HTML tags and comments without touching math comparisons")
    func htmlAndMath() {
        let input = "Hello <!-- hidden --><b>world</b> where a < b and c > d."
        #expect(MarkdownSpeechSanitizer.sanitize(input) == "Hello world where a < b and c > d.")
    }

    @Test("Handles CRLF, table separators, and collapses whitespace before punctuation")
    func whitespaceAndTables() {
        let input = "Header A | Header B\r\n---|---\r\nCell 1   |   Cell 2  !\r\n\r\nDone   ."
        #expect(MarkdownSpeechSanitizer.sanitize(input) == "Header A Header B Cell 1 Cell 2! Done.")
    }
}
