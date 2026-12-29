import BuddiesUI
import BuddiesWire
import Foundation
import Testing

@Suite("Conversation Transcript Grouping & Author Presentation (IMG_4393)")
struct ConversationTranscriptGroupingTests {
    private func ts(_ seconds: TimeInterval) -> FlexibleTimestamp {
        FlexibleTimestamp(Date(timeIntervalSince1970: seconds))
    }

    private func makeRow(
        kind: RowKind,
        provider: String = "codex",
        label: String = "New posts in threads you follow, oldest first:\n..."
    ) -> ConversationRow {
        ConversationRow(
            id: "conv_1",
            kind: kind,
            provider: provider,
            cwd: "/tmp",
            label: label,
            createdAt: 1_700_000_000_000,
            activityAt: 1_700_000_000_000,
            messageCount: 4,
            run: .running
        )
    }

    @Test("Assistant author never uses conversation label or delivery envelope")
    func assistantAuthorNeverUsesConversationLabel() {
        let buddyRow = makeRow(kind: .buddy(buddyId: "buddy_1", workspaceId: "ws_1", visibility: .background))
        let resolved = ConversationTranscriptPresentation.assistantAuthor(
            row: buddyRow,
            buddyName: "Basketball Chief Scientist",
            providerName: "Codex"
        )
        #expect(resolved.id == "buddy_1")
        #expect(resolved.name == "Basketball Chief Scientist")
        #expect(!resolved.name.contains("New posts"))

        let unnamedBuddy = ConversationTranscriptPresentation.assistantAuthor(
            row: buddyRow,
            buddyName: nil,
            providerName: "Codex"
        )
        #expect(unnamedBuddy.name == "Buddy")

        let chatRow = makeRow(kind: .chat, provider: "claude", label: "Fix my bug")
        let chatAuthor = ConversationTranscriptPresentation.assistantAuthor(
            row: chatRow,
            buddyName: nil,
            providerName: "Claude"
        )
        #expect(chatAuthor.name == "Claude")

        let builderRow = makeRow(kind: .builder, label: "New posts in threads you follow")
        let builderAuthor = ConversationTranscriptPresentation.assistantAuthor(
            row: builderRow,
            buddyName: nil,
            providerName: "Claude"
        )
        #expect(builderAuthor.name == "Buddy Builder")
    }

    @Test("Navigation title falls back cleanly when label is a delivery envelope")
    func navigationTitleStripsDeliveryEnvelope() {
        #expect(
            ConversationTranscriptPresentation.cleanNavigationTitle(
                "New posts in threads you follow, oldest first:",
                fallback: "Basketball Chief Scientist"
            ) == "Basketball Chief Scientist"
        )
        #expect(
            ConversationTranscriptPresentation.cleanNavigationTitle(
                "New posts in this thread (post_1, channel ch_1), oldest first:",
                fallback: "Product Development Lead"
            ) == "Product Development Lead"
        )
        #expect(
            ConversationTranscriptPresentation.cleanNavigationTitle(
                "Fix interruptions",
                fallback: "Product Development Lead"
            ) == "Fix interruptions"
        )
    }

    @Test("Four consecutive tool-call assistant rows collapse into one reply with one tool group")
    func consecutiveToolCallAssistantMessagesGroupIntoSingleCard() {
        let messages = (1...4).map { i in
            ConversationMessage(
                role: .assistant,
                body: .parts([.tool(name: "exec", input: nil, displayText: "cmd \(i)", status: "completed")]),
                timestamp: ts(Double(100 + i))
            )
        }
        let groups = ConversationTranscriptPresentation.groupMessages(messages)
        #expect(groups.count == 1)
        guard case let .assistant(group) = groups[0] else {
            Issue.record("Expected single assistant group")
            return
        }
        #expect(group.firstIndex == 0)
        #expect(group.segments.count == 1)
        guard case let .toolCalls(tools) = group.segments[0] else {
            Issue.record("Expected grouped toolCalls segment")
            return
        }
        #expect(tools.count == 4)
        #expect(tools.map(\.displayText) == ["cmd 1", "cmd 2", "cmd 3", "cmd 4"])
    }

    @Test("Interleaved prose and tool calls remain in one assistant reply in order")
    func interleavedProseAndToolCallsStayInOneAssistantCard() {
        let messages: [ConversationMessage] = [
            ConversationMessage(role: .assistant, body: .parts([.tool(name: "exec", input: nil, displayText: "t1", status: nil)]), timestamp: ts(1)),
            ConversationMessage(role: .assistant, body: .parts([.tool(name: "exec", input: nil, displayText: "t2", status: nil)]), timestamp: ts(2)),
            ConversationMessage(role: .assistant, body: .text("Found it"), timestamp: ts(3)),
            ConversationMessage(role: .assistant, body: .parts([.tool(name: "read", input: nil, displayText: "t3", status: nil)]), timestamp: ts(4)),
            ConversationMessage(role: .assistant, body: .text("Done"), timestamp: ts(5)),
        ]
        let groups = ConversationTranscriptPresentation.groupMessages(messages)
        #expect(groups.count == 1)
        guard case let .assistant(group) = groups[0] else {
            Issue.record("Expected one assistant group")
            return
        }
        #expect(group.segments.count == 4)
        #expect(group.proseForSpeech == "Found it\n\nDone")
        #expect(group.timestamp == ts(5))
    }

    @Test("A busy DM shows one activity summary and preserves the order of calls, prose and receipts")
    func busyDMActivity() throws {
        let runs = ContentPart.tool(name: "mcp__unleashd_buddy__runs", input: .object(["scope": .string("workspace")]), displayText: "raw", status: "completed")
        let helper = ContentPart.tool(name: "invoke_subagent", input: nil, displayText: nil, status: nil)
        let failed = ContentPart.tool(name: "run_command", input: nil, displayText: nil, status: "failed")
        let messages = [
            ConversationMessage(role: .assistant, body: .parts(Array(repeating: runs, count: 21) + [failed]), timestamp: ts(1)),
            ConversationMessage(role: .assistant, body: .text("Checking"), timestamp: ts(2)),
            ConversationMessage(role: .assistant, body: .parts(Array(repeating: helper, count: 10) + [.expedition(id: "e1")]), timestamp: ts(3)),
            ConversationMessage(role: .user, body: .text("Continue"), timestamp: ts(4)),
            ConversationMessage(role: .assistant, body: .text("Done"), timestamp: ts(5)),
        ]
        let groups = ConversationTranscriptPresentation.groupMessages(messages)
        try #require(groups.count == 3)
        guard case let .assistant(first) = groups[0], case let .assistant(last) = groups[2] else {
            Issue.record("Expected a separate reply on either side of the owner message")
            return
        }
        #expect(first.activitySummary == "32 tool calls · 10 subagent requests · 1 failed")
        #expect(last.activitySummary == nil)
        try #require(first.segments.count == 4)
        #expect(first.segments[1] == .content(.text("Checking")))
        #expect(first.segments[3] == .content(.expedition(id: "e1")))
        #expect(first.proseForSpeech == "Checking")
    }

    @Test("User and system rows split assistant groups and whitespace-only assistant text is omitted")
    func userAndSystemSplitGroupsAndEmptyTextOmitted() {
        let messages: [ConversationMessage] = [
            ConversationMessage(role: .user, body: .text("go"), timestamp: ts(1)),
            ConversationMessage(role: .assistant, body: .text("   \n  "), timestamp: ts(2)),
            ConversationMessage(role: .assistant, body: .parts([.tool(name: "exec", input: nil, displayText: nil, status: nil)]), timestamp: ts(3)),
            ConversationMessage(role: .assistant, body: .parts([.tool(name: "exec", input: nil, displayText: nil, status: nil)]), timestamp: ts(4), completionReason: .error),
            ConversationMessage(role: .system, body: .text("restarted"), timestamp: ts(5)),
            ConversationMessage(role: .assistant, body: .text("resumed"), timestamp: ts(6)),
        ]
        let groups = ConversationTranscriptPresentation.groupMessages(messages)
        #expect(groups.count == 4)
        guard case let .assistant(firstAssistant) = groups[1] else {
            Issue.record("Expected grouped assistant at index 1")
            return
        }
        #expect(firstAssistant.segments.count == 1)
        #expect(firstAssistant.completionReason == .error)
    }
}
