@testable import BuddiesCore
import BuddiesWire
import Foundation
import Testing

@Suite("Wave 2 Post Widgets: MessageBody & Expedition Evidence")
struct PostWidgetsWave2Tests {
    private func makePost(
        id: String = "post_1",
        author: Actor = .buddy(id: "buddy_1"),
        body: String,
        evidence: [String] = [],
        conversationId: String? = "conv_1"
    ) -> Post {
        Post(
            id: id,
            channelId: "ch_1",
            author: author,
            body: body,
            evidence: evidence,
            conversationId: conversationId,
            createdAt: "2026-12-29T08:00:00Z",
            ord: "0001"
        )
    }

    // MARK: - Plain Text & Owner Fallback

    @Test("Plain markdown falls back to text body")
    func plainMarkdownFallback() {
        let parsed = MessageBodyParser.parse(body: "Hello **world**", isBuddyReply: true)
        #expect(parsed == .text("Hello **world**"))
    }

    @Test("Owner posts stay literal even when containing markers or JSON")
    func ownerPostsStayLiteral() {
        let jsonBody = #"{"t":"parts","parts":[{"t":"swarm_launch","command":"oompa run"}]}"#
        let post = makePost(author: .owner, body: jsonBody, conversationId: nil)
        #expect(MessageBodyParser.parse(post: post) == .text(jsonBody))
    }

    @Test("Malformed JSON falls back safely to plain text")
    func malformedJSONFallback() {
        let broken = #"{"t":"parts","parts":[broken"#
        #expect(MessageBodyParser.parse(body: broken, isBuddyReply: true) == .text(broken))
    }

    // MARK: - Typed JSON MessageBody

    @Test("Decodes typed JSON MessageBody with tool, question, buddy_builder_result, swarm_launch, unknown")
    func decodesTypedJSONParts() {
        let payload = """
        {
          "t": "parts",
          "parts": [
            { "t": "text", "text": "Checking repo…" },
            { "t": "tool", "name": "read_file", "input": { "path": "README.md" }, "status": "completed" },
            {
              "t": "question",
              "question": {
                "questions": [
                  {
                    "header": "Mode",
                    "question": "Which mode?",
                    "options": [
                      { "label": "Fast", "description": "Skip checks" },
                      { "label": "Strict" }
                    ],
                    "multiSelect": false
                  }
                ]
              }
            },
            {
              "t": "buddy_builder_result",
              "event": {
                "action": "created",
                "result": {
                  "conversationId": "conv_builder",
                  "creationKey": "default",
                  "buddy": {
                    "id": "buddy_new",
                    "project_id": "proj_1",
                    "slug": "reviewer",
                    "name": "Reviewer",
                    "role": "Code reviewer",
                    "status": "active",
                    "provider": "codex",
                    "model": "gpt-6.2-sol",
                    "reasoning_effort": "high"
                  },
                  "homeWorkspace": {
                    "id": "ws_1",
                    "slug": "buddies",
                    "name": "Buddies",
                    "root_path": "/tmp/buddies"
                  },
                  "workspaces": [],
                  "followUpQuestions": ["Focus on tests?"]
                }
              }
            },
            { "t": "swarm_launch", "command": "swarm --agents 4" },
            { "t": "future_widget_v9", "foo": "bar" }
          ]
        }
        """

        let body = MessageBodyParser.parse(body: payload, isBuddyReply: true)
        guard case let .parts(parts) = body else {
            Issue.record("Expected .parts, got \(body)")
            return
        }
        #expect(parts.count == 6)
        #expect(parts[0] == .text("Checking repo…"))
        if case let .tool(name, input, _, status) = parts[1] {
            #expect(name == "read_file")
            #expect(input?["path"]?.stringValue == "README.md")
            #expect(status == "completed")
        } else {
            Issue.record("Expected .tool at index 1")
        }
        if case let .question(question) = parts[2] {
            #expect(question.questions.first?.question == "Which mode?")
            #expect(question.questions.first?.options.count == 2)
        } else {
            Issue.record("Expected .question at index 2")
        }
        if case let .buddyBuilderResult(event) = parts[3],
           case let .created(result) = event {
            #expect(result.buddy.id == "buddy_new")
            #expect(result.buddy.name == "Reviewer")
            #expect(result.followUpQuestions == ["Focus on tests?"])
        } else {
            Issue.record("Expected .buddyBuilderResult(.created) at index 3")
        }
        #expect(parts[4] == .swarmLaunch(command: "swarm --agents 4"))
        #expect(parts[5] == .unknown(kind: "future_widget_v9"))
    }

    @Test("Decodes extended tool_calls JSON envelope and groups into .toolCalls")
    func decodesToolCallsEnvelope() {
        let payload = """
        {
          "t": "parts",
          "parts": [
            {
              "t": "tool_calls",
              "calls": [
                { "name": "rg", "displayText": "rg foo", "status": "done" },
                { "name": "run_command", "input": { "command": "pnpm test" }, "status": "failed" }
              ]
            },
            { "t": "text", "text": "Done." }
          ]
        }
        """

        let body = MessageBodyParser.parse(body: payload, isBuddyReply: true)
        let grouped = MessageBodyParser.groupParts(body)
        #expect(grouped.count == 2)
        if case let .toolCalls(calls, workers) = grouped[0] {
            #expect(calls.count == 2)
            #expect(workers.isEmpty)
            #expect(calls[0].formattedSummary == "rg foo")
            #expect(calls[1].isNonTerminalWarningStatus)
        } else {
            Issue.record("Expected .toolCalls at index 0, got \(grouped[0])")
        }
        #expect(grouped[1] == .text("Done."))
    }

    // MARK: - Legacy Marker & Emoji Tool Lines

    @Test("Decodes legacy HTML comment markers and ignores markers inside code fences")
    func decodesLegacyMarkersRespectingFences() {
        let markdown = """
        ```md
        <!-- ask_user_question:{"questions":[{"question":"Ignored?","options":[{"label":"No"}]}]} -->
        ```
        Before
        <!-- ask_user_question:{"questions":[{"question":"Real?","options":[{"label":"Yes"}]}]} -->
        After
        """

        let body = MessageBodyParser.parse(body: markdown, isBuddyReply: true)
        guard case let .parts(parts) = body else {
            Issue.record("Expected .parts, got \(body)")
            return
        }

        let questions = parts.compactMap { part -> AskUserQuestion? in
            if case let .question(q) = part { return q }
            return nil
        }
        #expect(questions.count == 1)
        #expect(questions[0].questions.first?.question == "Real?")
    }

    @Test("Groups consecutive legacy emoji tool lines and preserves fenced examples")
    func groupsLegacyEmojiToolLines() {
        let transcript = """
        📖 read_file src/main.rs
        🔍 rg handle_post
        ```
        📖 not_a_tool inside_fence
        ```
        All done.
        """

        let body = MessageBodyParser.parse(body: transcript, isBuddyReply: true)
        let grouped = MessageBodyParser.groupParts(body)

        guard case let .toolCalls(calls, _) = grouped.first else {
            Issue.record("Expected leading .toolCalls, got \(grouped)")
            return
        }
        #expect(calls.count == 2)
        #expect(calls[0].name == "read_file")
        #expect(calls[0].displayText == "src/main.rs")
        #expect(calls[1].name == "rg")
        #expect(calls[1].displayText == "handle_post")
        #expect(grouped.contains { part in
            if case .text(let text) = part {
                return text.contains("not_a_tool inside_fence") && text.contains("All done.")
            }
            return false
        })
    }

    @Test("Malformed legacy marker stays hidden without failing parse")
    func malformedLegacyMarkerHidden() {
        let raw = "Hello <!-- ask_user_question:{not json} --> world"
        let body = MessageBodyParser.parse(body: raw, isBuddyReply: true)
        #expect(body.plainText == "Hello  world")
    }

    // MARK: - Expedition Evidence Extraction

    @Test("Extracts deduplicated expedition:<id> references and keeps non-expedition entries")
    func extractsExpeditionEvidence() {
        let evidence = [
            "expedition:exp_123",
            "https://example.com/report",
            "expedition:exp_123",
            "  expedition:exp_456  ",
            "expedition:   ",
            "commit:abc123",
        ]

        #expect(PostEvidenceParser.firstExpeditionId(from: evidence) == "exp_123")
        #expect(PostEvidenceParser.expeditionIds(from: evidence) == ["exp_123", "exp_456"])
        #expect(PostEvidenceParser.nonExpeditionEntries(from: evidence) == [
            "https://example.com/report",
            "expedition:   ",
            "commit:abc123",
        ])
    }
}
