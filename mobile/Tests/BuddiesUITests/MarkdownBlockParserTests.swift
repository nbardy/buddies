@testable import BuddiesUI
import BuddiesWire
import Foundation
import SwiftUI
import Testing

@Suite("MarkdownBlockParser")
struct MarkdownBlockParserTests {
    @Test("Message prose and metadata use Dynamic Type even when the default sizes match fixed fonts")
    func messageTextStyles() {
        #expect(BuddiesTheme.postBodyFont == Font.subheadline)
        #expect(BuddiesTheme.captionFont == Font.caption.weight(.medium))
    }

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
        #expect(blocks[1] == .bulletList(id: 1, items: [
            MarkdownListItem(depth: 0, number: nil, text: "Alpha"),
            MarkdownListItem(depth: 0, number: nil, text: "Beta"),
            MarkdownListItem(depth: 0, number: nil, text: "Gamma"),
        ]))
        #expect(blocks[2] == .orderedList(id: 2, items: [
            MarkdownListItem(depth: 0, number: 1, text: "First"),
            MarkdownListItem(depth: 0, number: 2, text: "Second"),
        ]))
        #expect(blocks[3] == .image(id: 3, alt: "Diagram", source: "https://example.com/diagram.png"))
        #expect(blocks[4] == .divider(id: 4))
        #expect(blocks[5] == .divider(id: 5))
        #expect(blocks[6] == .divider(id: 6))
    }

    @Test("Parses GFM tables with alignments, escaped pipes, and code-span pipes")
    func gfmTables() {
        let source = #"""
        | Name | Score | Notes |
        |:-----|:-----:|------:|
        | Alpha | 10 | ok |
        | Beta | 20 | `a|b` and c\|d |
        | Gamma | 30 |

        Name | Value
        --- | ---
        x | 1

        Not | a table
        Still a paragraph
        """#
        let blocks = MarkdownBlockParser.parse(source)
        #expect(blocks.count == 3)
        #expect(blocks[0] == .table(
            id: 0,
            headers: ["Name", "Score", "Notes"],
            alignments: [.leading, .center, .trailing],
            rows: [
                ["Alpha", "10", "ok"],
                ["Beta", "20", "`a|b` and c|d"],
                ["Gamma", "30", ""],
            ]
        ))
        #expect(blocks[1] == .table(
            id: 1,
            headers: ["Name", "Value"],
            alignments: [.leading, .leading],
            rows: [["x", "1"]]
        ))
        #expect(blocks[2] == .paragraph(id: 2, text: "Not | a table\nStill a paragraph"))
    }

    @Test("Parses nested bullet, ordered, and mixed lists preserving depth")
    func nestedLists() {
        let source = """
        - Top 1
          - Child 1a
            - Grandchild 1a-i
          1. Ordered child
          2. Ordered child 2
        - Top 2
        1. New ordered root
            - Four-space bullet child
        """
        let blocks = MarkdownBlockParser.parse(source)
        #expect(blocks == [
            .bulletList(id: 0, items: [
                MarkdownListItem(depth: 0, number: nil, text: "Top 1"),
                MarkdownListItem(depth: 1, number: nil, text: "Child 1a"),
                MarkdownListItem(depth: 2, number: nil, text: "Grandchild 1a-i"),
                MarkdownListItem(depth: 1, number: 1, text: "Ordered child"),
                MarkdownListItem(depth: 1, number: 2, text: "Ordered child 2"),
                MarkdownListItem(depth: 0, number: nil, text: "Top 2"),
            ]),
            .orderedList(id: 1, items: [
                MarkdownListItem(depth: 0, number: 1, text: "New ordered root"),
                MarkdownListItem(depth: 1, number: nil, text: "Four-space bullet child"),
            ]),
        ])
    }

    @Test("Preserves soft line breaks and parses standalone task cards")
    func softBreaksAndTaskCards() {
        let source = """
        First line
        Second line

        [Ship native parity](task:task_01a2)
        """
        let blocks = MarkdownBlockParser.parse(source)
        #expect(blocks == [
            .paragraph(id: 0, text: "First line\nSecond line"),
            .taskCard(id: 1, taskId: "task_01a2", title: "Ship native parity"),
        ])

        let inline = MarkdownBlockParser.renderInline("Line one\nLine two\n**Bold\nline**")
        #expect(String(inline.characters) == "Line one\nLine two\nBold\nline")

        let strike = MarkdownBlockParser.renderInline("Keep ~~old~~ text")
        let sawStrike = strike.runs.contains { run in
            String(strike[run.range].characters) == "old"
                && run.inlinePresentationIntent?.contains(.strikethrough) == true
        }
        #expect(sawStrike)
    }

    @Test("Splits inline media while converting non-media embeds to inline file links")
    func inlineMediaSplitting() {
        let segments = MarkdownBlockParser.splitInlineMedia(
            "See ![Chart](/tmp/chart.png) and ![Clip](https://example.com/demo.mp4), plus ![Spec](/Users/me/spec.pdf) and `![Code](/tmp/a.png)`."
        )
        #expect(segments == [
            .text("See "),
            .media(alt: "Chart", source: "/tmp/chart.png"),
            .text(" and "),
            .media(alt: "Clip", source: "https://example.com/demo.mp4"),
            .text(", plus [Spec](unleashd-file://open?path=/Users/me/spec.pdf) and `![Code](/tmp/a.png)`."),
        ])
    }

    @Test("Classifies local file paths, images, videos, and external URLs")
    func mediaAndFileClassification() {
        #expect(MarkdownMediaClassifier.isLocalFilePath("/Users/me/report.pdf"))
        #expect(!MarkdownMediaClassifier.isLocalFilePath("/"))
        #expect(!MarkdownMediaClassifier.isLocalFilePath("/api/buddies"))
        #expect(!MarkdownMediaClassifier.isLocalFilePath("/buddies/123"))
        #expect(!MarkdownMediaClassifier.isLocalFilePath("/channels/general"))
        #expect(MarkdownMediaClassifier.isLocalFilePath("/channels-notes.md"))

        #expect(MarkdownMediaClassifier.isImageSource("/tmp/a.PNG?v=1"))
        #expect(MarkdownMediaClassifier.isVideoSource("https://example.com/clip.webm#t=2"))
        #expect(MarkdownMediaClassifier.isVideoSource("/tmp/demo.mov"))
        #expect(!MarkdownMediaClassifier.isImageSource("/tmp/report.pdf"))
        #expect(!MarkdownMediaClassifier.isVideoSource("/tmp/report.pdf"))

        #expect(MarkdownMediaClassifier.extractLocalFilePath(from: "/api/files?path=%2Ftmp%2Fa.md") == "/tmp/a.md")
        #expect(MarkdownMediaClassifier.extractLocalFilePath(from: "/api/serve/tmp/a%20b.png") == "/tmp/a b.png")

        let resolver: (String) -> URL? = { path in
            path.hasPrefix("/") ? URL(string: "https://host/api/serve\(path)?token=tok") : nil
        }
        #expect(
            MarkdownMediaClassifier.resolveURL(for: "/tmp/a.png", using: resolver)
                == URL(string: "https://host/api/serve/tmp/a.png?token=tok")
        )
        #expect(
            MarkdownMediaClassifier.resolveURL(for: "https://cdn.example.com/a.mp4", using: resolver)
                == URL(string: "https://cdn.example.com/a.mp4")
        )
        #expect(
            MarkdownMediaClassifier.resolveURL(for: "/api/files?path=%2Ftmp%2Fa.png", using: resolver)
                == URL(string: "https://host/api/serve/tmp/a.png?token=tok")
        )
        #expect(MarkdownMediaClassifier.resolveURL(for: "javascript:alert(1)", using: resolver) == nil)
    }

    @Test("renderInline resolves current buddy names, task chips, and local file links")
    func renderInlineExtensions() {
        let rendered = MarkdownBlockParser.renderInline(
            "Ask [@Old](buddy:b_1), check [Ship](task:t_1) and [Missing](task:t_missing), read [Notes](/Users/me/notes.md).",
            buddyNames: ["b_1": "New Name"],
            taskStatuses: ["t_1": .inProgress]
        )

        var sawRenamedMention = false
        var sawTaskChip = false
        var sawMissingTask = false
        var sawLocalFile = false

        for run in rendered.runs {
            let slice = String(rendered[run.range].characters)
            if run.link == URL(string: "buddy:b_1"), slice == "@New Name" {
                sawRenamedMention = true
            } else if run.link == URL(string: "task:t_1"), slice.contains("Ship") {
                sawTaskChip = true
            } else if run.link == URL(string: "task:t_missing"), slice.contains("Missing") {
                sawMissingTask = true
            } else if let link = run.link,
                      MarkdownMediaClassifier.extractLocalFilePath(from: link) == "/Users/me/notes.md",
                      slice == "Notes" {
                sawLocalFile = true
            }
        }

        let full = String(rendered.characters)
        #expect(full.contains("◐ Ship"))
        // A Task with no loaded status is neutral, not "missing": the app reads no Task list yet.
        #expect(full.contains("◇ Missing"))
        #expect(sawRenamedMention)
        #expect(sawTaskChip)
        #expect(sawMissingTask)
        #expect(sawLocalFile)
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
