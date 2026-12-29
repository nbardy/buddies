@testable import BuddiesUI
import BuddiesWire
import Foundation
import SwiftUI
import Testing

@Suite("MarkdownBlockParser")
struct MarkdownBlockParserTests {
    @Test("Thread topics skip leading links only when a readable title follows")
    @MainActor
    func threadTopicPrefersTextAfterLinks() {
        let link = "https://www.figma.com/community/icons?utm_source=test"
        let topic = "\(link) Icon dataset"
        #expect(ChannelFeedHelpers.plainSnippet(from: topic, topic: true) == "Icon dataset")
        #expect(ChannelFeedHelpers.plainSnippet(from: topic) == "figma.com/community/icons Icon dataset")
        #expect(ChannelFeedHelpers.plainSnippet(from: "\(link)\nhttp://example.org/docs", topic: true)
                == "figma.com/community/icons example.org/docs")
        #expect(ChannelFeedHelpers.plainSnippet(from: "[@Lead](buddy:b) \(link) — **Icons** at \(link)", topic: true)
                == "Icons at figma.com/community/icons")
        #expect(ChannelFeedHelpers.plainSnippet(from: "[Icon dataset](\(link)) update", topic: true) == "Icon dataset update")
    }

    @Test("Thread previews preserve labels and count only unread replies")
    @MainActor
    func threadPreviewAndUnreadCounts() {
        let markdown = "[@Chief Scientist](buddy:buddy_abc) **Resume** step 16,000\nhttps://www.figma.com/community/icons?x=1"
        #expect(ChannelFeedHelpers.plainSnippet(from: markdown) == "@Chief Scientist Resume step 16,000 figma.com/community/icons")
        #expect(ChannelFeedHelpers.plainSnippet(from: "![](/files/example.png)") == "Image")
        #expect(ChannelFeedHelpers.plainSnippet(from: "![Specimen](/files/example.png)") == "Specimen")
        let channel = Channel(id: "ch", workspaceId: "ws", kind: .public(name: "general", purpose: ""),
                              createdBy: .owner, createdAt: "2026-12-29T00:00:00Z")
        let post = Post(id: "p", channelId: "ch", author: .owner, body: "Test",
                        createdAt: "2026-12-29T00:00:00Z", ord: "0001")
        var row = FollowedThread(channel: channel, root: post, replies: 31, participants: [.owner],
                                 tail: .unread(hidden: 30, posts: [post]))
        #expect(FollowedThreadRow.status(row) == "1 unread")
        row.tail = .unread(hidden: 11, posts: Array(repeating: post, count: 20))
        #expect(FollowedThreadRow.status(row) == "20+ unread")
        row.unread = 24
        #expect(FollowedThreadRow.status(row) == "24 unread")
        #expect(ChannelFeedHelpers.plainSnippet(from: markdown, topic: true) == "Resume step 16,000 figma.com/community/icons")
        row.unread = 0
        row.tail = .caughtUp(hidden: 29, posts: [post, post])
        #expect(FollowedThreadRow.status(row) == "31 replies")
        row.channel.kind = .direct(members: [.owner, .buddy(id: "b")])
        row.root.request = .awaiting
        #expect(!row.needsOwnerReply)
        row.root.author = .buddy(id: "b")
        #expect(row.needsOwnerReply)
    }

    @Test("Returns empty array for empty input")
    func emptyInput() {
        #expect(MarkdownBlockParser.parse("").isEmpty)
    }

    @Test("Parses headings levels 1 through 6 and strips optional closing hashes")
    func headingsOneThroughSix() {
        let source = """
        # One
        ## Two
        ### Three
        #### Four
        ##### Five
        ###### Six ###
        ####### Not a heading
        """
        let blocks = MarkdownBlockParser.parse(source)
        #expect(blocks.count == 7)
        #expect(blocks[0] == .heading(id: 0, level: 1, text: "One"))
        #expect(blocks[1] == .heading(id: 1, level: 2, text: "Two"))
        #expect(blocks[2] == .heading(id: 2, level: 3, text: "Three"))
        #expect(blocks[3] == .heading(id: 3, level: 4, text: "Four"))
        #expect(blocks[4] == .heading(id: 4, level: 5, text: "Five"))
        #expect(blocks[5] == .heading(id: 5, level: 6, text: "Six"))
        #expect(blocks[6] == .paragraph(id: 6, text: "####### Not a heading"))
    }

    @Test("Parses paragraphs across single and multiple lines")
    func paragraphs() {
        let source = """
        Line one
        Line two

        Second paragraph
        """
        let blocks = MarkdownBlockParser.parse(source)
        #expect(blocks == [
            .paragraph(id: 0, text: "Line one\nLine two"),
            .paragraph(id: 1, text: "Second paragraph"),
        ])
    }

    @Test("Parses closed and unclosed streaming fenced code blocks for backticks and tildes")
    func fencedCodeBlocks() {
        let closedBacktick = """
        ```swift
        let x = 1
        ```
        """
        #expect(MarkdownBlockParser.parse(closedBacktick) == [
            .codeBlock(id: 0, language: "swift", code: "let x = 1"),
        ])

        let unclosedBacktick = "```swift\nfunc stream() {\n    print(1)"
        #expect(MarkdownBlockParser.parse(unclosedBacktick) == [
            .codeBlock(id: 0, language: "swift", code: "func stream() {\n    print(1)"),
        ])

        let closedTilde = "~~~python\nprint('hi')\n~~~"
        #expect(MarkdownBlockParser.parse(closedTilde) == [
            .codeBlock(id: 0, language: "python", code: "print('hi')"),
        ])

        let unclosedTilde = "~~~sh\necho hi"
        #expect(MarkdownBlockParser.parse(unclosedTilde) == [
            .codeBlock(id: 0, language: "sh", code: "echo hi"),
        ])
    }

    @Test("Parses blockquotes, bullet lists, ordered lists, images, and dividers")
    func allBlockKinds() {
        let source = """
        > First quote line
        > Second quote line

        - Alpha
        * Beta
        + Gamma

        1. First
        2) Second

        ![Diagram](https://example.com/diagram.png "Architecture")

        ---
        ***
        ___
        """
        let blocks = MarkdownBlockParser.parse(source)
        #expect(blocks.count == 7)
        #expect(blocks[0] == .quote(id: 0, text: "First quote line\nSecond quote line"))
        #expect(blocks[1] == .bulletList(id: 1, items: ["Alpha", "Beta", "Gamma"]))
        #expect(blocks[2] == .orderedList(id: 2, items: [(number: 1, text: "First"), (number: 2, text: "Second")]))
        #expect(blocks[3] == .image(id: 3, alt: "Diagram", source: "https://example.com/diagram.png"))
        #expect(blocks[4] == .divider(id: 4))
        #expect(blocks[5] == .divider(id: 5))
        #expect(blocks[6] == .divider(id: 6))
    }

    @Test("renderInline styles buddy mentions, links, and inline code")
    func renderInlineStyling() {
        let rendered = MarkdownBlockParser.renderInline(
            "Ping [@Atlas](buddy:b-1), read [docs](https://example.com), run `ls`."
        )

        var sawMention = false
        var sawLink = false
        var sawCode = false

        for run in rendered.runs {
            let slice = String(rendered[run.range].characters)
            if slice == "@Atlas" {
                sawMention = true
                #expect(run.link?.scheme == "buddy")
                #expect(run.inlinePresentationIntent?.contains(.stronglyEmphasized) == true)
                #expect(run.foregroundColor == .accentColor)
            } else if slice == "docs" {
                sawLink = true
                #expect(run.link == URL(string: "https://example.com"))
                #expect(run.foregroundColor == .accentColor)
            } else if slice == "ls" {
                sawCode = true
                #expect(run.inlinePresentationIntent?.contains(.code) == true)
                #expect(run.backgroundColor != nil)
            }
        }

        #expect(sawMention)
        #expect(sawLink)
        #expect(sawCode)
        #expect(MarkdownBlockParser.renderInline("").characters.isEmpty)
    }

    @Test("shouldCollapse respects line and character thresholds")
    func shouldCollapseThresholds() {
        #expect(!MarkdownBlockParser.shouldCollapse(""))
        #expect(!MarkdownBlockParser.shouldCollapse("Short note"))

        let fourteenLines = (1...14).map { "Line \($0)" }.joined(separator: "\n")
        let fifteenLines = (1...15).map { "Line \($0)" }.joined(separator: "\n")
        #expect(!MarkdownBlockParser.shouldCollapse(fourteenLines))
        #expect(MarkdownBlockParser.shouldCollapse(fifteenLines))

        let atCharLimit = String(repeating: "a", count: 900)
        let overCharLimit = String(repeating: "a", count: 901)
        #expect(!MarkdownBlockParser.shouldCollapse(atCharLimit))
        #expect(MarkdownBlockParser.shouldCollapse(overCharLimit))

        #expect(MarkdownBlockParser.shouldCollapse("a\nb\nc", lineThreshold: 2))
        #expect(MarkdownBlockParser.shouldCollapse("abcdef", charThreshold: 5))
    }

    @Test("previewText preserves short text, trims long text, and auto-closes unclosed code fences")
    func previewTextBehavior() {
        #expect(MarkdownBlockParser.previewText("") == "")
        #expect(MarkdownBlockParser.previewText("Hello", maxChars: 0) == "")
        #expect(MarkdownBlockParser.previewText("Short text") == "Short text")

        let longProse = Array(repeating: "word", count: 200).joined(separator: " ")
        let prosePreview = MarkdownBlockParser.previewText(longProse, maxChars: 80)
        #expect(prosePreview.hasSuffix("\n…"))
        #expect(prosePreview.count < longProse.count)

        let longCode = "```swift\n" + (1...15).map { "let v\($0) = \($0)" }.joined(separator: "\n") + "\n```"
        let codePreview = MarkdownBlockParser.previewText(longCode)
        #expect(codePreview.hasSuffix("\n```\n…"))

        let parsed = MarkdownBlockParser.parse(codePreview)
        #expect(parsed.count == 2)
        if case .codeBlock(_, let language, _) = parsed[0] {
            #expect(language == "swift")
        } else {
            Issue.record("Expected first block in preview to be a codeBlock, got \(parsed)")
        }
    }
}
