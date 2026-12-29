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

    @Test("Activity summary counts tools, subagent requests, and failures across interleaved segments")
    func activitySummaryCountsToolsHelpersAndFailures() {
        let messages: [ConversationMessage] = [
            ConversationMessage(role: .assistant, body: .parts([
                .tool(name: "run_command", input: nil, displayText: nil, status: "completed"),
                .tool(name: "invoke_subagent", input: nil, displayText: nil, status: "completed"),
            ]), timestamp: ts(1)),
            ConversationMessage(role: .assistant, body: .text("Checking result"), timestamp: ts(2)),
            ConversationMessage(role: .assistant, body: .parts([
                .tool(name: "unleashd_buddy__post", input: nil, displayText: nil, status: "error"),
            ]), timestamp: ts(3)),
        ]
        let groups = ConversationTranscriptPresentation.groupMessages(messages)
        #expect(groups.count == 1)
        guard case let .assistant(group) = groups[0] else {
            Issue.record("Expected assistant group")
            return
        }
        #expect(group.activitySummary == "3 tool calls · 1 subagent request · 1 failed")
        if case let .toolCalls(firstTools) = group.segments[0] {
            #expect(firstTools[0].title == "Run command")
            #expect(firstTools[1].title == "Request subagent")
        } else {
            Issue.record("Expected leading toolCalls segment")
        }
        if case let .toolCalls(lastTools) = group.segments[2] {
            #expect(lastTools[0].title == "Post")
            #expect(lastTools[0].failed)
        } else {
            Issue.record("Expected trailing toolCalls segment")
        }
    }

    @Test("Day separators and user continuation grouping match Channel feed rules")
    func daySeparatorsAndUserContinuation() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let day1 = Date(timeIntervalSince1970: 1_700_000_000)
        let day1TwoMinLater = day1.addingTimeInterval(120)
        let day1TenMinLater = day1.addingTimeInterval(600)
        let day2 = day1.addingTimeInterval(86_400)

        let m1 = ConversationTranscriptPresentation.MessageGroup.single(
            index: 0,
            message: ConversationMessage(role: .user, body: .text("first"), timestamp: FlexibleTimestamp(day1))
        )
        let m2 = ConversationTranscriptPresentation.MessageGroup.single(
            index: 1,
            message: ConversationMessage(role: .user, body: .text("second"), timestamp: FlexibleTimestamp(day1TwoMinLater))
        )
        let m3 = ConversationTranscriptPresentation.MessageGroup.single(
            index: 2,
            message: ConversationMessage(role: .user, body: .text("third"), timestamp: FlexibleTimestamp(day1TenMinLater))
        )
        let m4 = ConversationTranscriptPresentation.MessageGroup.single(
            index: 3,
            message: ConversationMessage(role: .user, body: .text("next day"), timestamp: FlexibleTimestamp(day2))
        )

        #expect(ConversationTranscriptPresentation.shouldShowDaySeparator(previous: nil, current: m1, calendar: calendar))
        #expect(!ConversationTranscriptPresentation.shouldShowDaySeparator(previous: m1, current: m2, calendar: calendar))
        #expect(ConversationTranscriptPresentation.shouldShowDaySeparator(previous: m3, current: m4, calendar: calendar))

        #expect(!ConversationTranscriptPresentation.isContinuation(previous: nil, current: m1))
        #expect(ConversationTranscriptPresentation.isContinuation(previous: m1, current: m2))
        #expect(!ConversationTranscriptPresentation.isContinuation(previous: m2, current: m3))
    }
}
