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

    @Test("A tool disclosure cannot move to the same row in a different conversation or history page")
    func distinctReplyKeys() throws {
        let reply = ConversationMessage(role: .assistant, body: .text("Hello"), timestamp: ts(100))
        let group = try #require(ConversationTranscriptPresentation.groupMessages([reply]).first)
        let key = group.key(conversationId: "A", firstTimestamp: ts(100))
        #expect(key != group.key(conversationId: "B", firstTimestamp: ts(100)))
        #expect(key != group.key(conversationId: "A", firstTimestamp: ts(80)))
    }

    @Test("Only a structured workspace runs query gets a workspace label")
    func toolScope() {
        let name = "mcp__unleashd_buddy__runs"
        let workspace = ConversationTranscriptPresentation.ToolCallItem(
            name: name, input: .object(["action": .object([
                "kind": .string("list"), "scope": .object(["workspace": .string("w")])
            ])]), displayText: nil, status: nil
        )
        #expect(workspace.title == "List workspace runs")
        let other = ConversationTranscriptPresentation.ToolCallItem(
            name: name, input: nil, displayText: "workspace", status: nil
        )
        #expect(other.title == "Runs")
    }

    @Test("Retry the last owner DM only for an idle failed attempt or an unanswered legacy Gemini turn")
    func unansweredDirectMessage() {
        var row = makeRow(kind: .buddy(buddyId: "b", workspaceId: "w", visibility: .foreground), provider: "gemini")
        row.run = .idle
        var attempt = TurnAttemptSnapshot(
            attemptId: "a", conversationId: row.id, queueMessageId: "q", originServerBootId: "boot",
            state: .succeeded, terminalCause: .providerComplete, createdAt: "1970-01-01T00:01:40Z",
            updatedAt: "1970-01-01T00:01:45Z", terminalAt: "1970-01-01T00:01:45Z"
        )
        let text = "Fix this ![screenshot](/uploads/image.png)"
        var messages = [
            ConversationMessage(role: .user, body: .text("Earlier message"), timestamp: ts(80)),
            ConversationMessage(role: .user, body: .text(text), timestamp: ts(102)),
        ]
        func retry() -> String? {
            ConversationTranscriptPresentation.retryMessage(row: row, attempt: attempt, messages: messages)
        }
        #expect(retry() == text)
        messages.append(ConversationMessage(role: .assistant, body: .text("Done"), timestamp: ts(104)))
        #expect(retry() == nil)
        messages[2] = ConversationMessage(role: .system, body: .text("Gemini individual quota reached."), timestamp: ts(105))
        #expect(retry() == text)
        messages[2].body = .text("A system message unrelated to a failure")
        #expect(retry() == nil)
        messages[2].body = .text("Gemini individual quota reached. Reset time: 2026-12-29 10:39:09 UTC.")
        #expect(retry() == text)
        attempt.state = .failed
        attempt.terminalCause = .providerError
        #expect(retry() == text)
        let owner = messages[1]
        for generated in ["Wake-up check: catch up", "[Buddy context recovery failed; hidden briefing removed]"] {
            messages[1].body = .text(generated)
            #expect(retry() == nil)
        }
        messages[1] = owner
        let tool = ContentPart.tool(name: "post", input: nil, displayText: nil, status: nil)
        messages.insert(ConversationMessage(role: .assistant, body: .parts([tool]), timestamp: ts(103)), at: 2)
        #expect(retry() == nil)
        messages[2].body = .text("Already published.")
        #expect(retry() == nil)
        messages.remove(at: 2)
        for run in [RunState.queued, .running, .streaming] {
            row.run = run
            #expect(retry() == nil)
        }
        row.run = .idle
        attempt.terminalCause = .userStop
        #expect(retry() == nil)
        attempt.terminalCause = .providerError
        messages.remove(at: 1)
        #expect(retry() == nil)
        row.kind = .buddy(buddyId: "b", workspaceId: "w", visibility: .background)
        messages.append(ConversationMessage(role: .user, body: .text("Thread prompt"), timestamp: ts(102)))
        #expect(retry() == nil)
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

    @Test("One receipt per worker parent or expedition in each reply, without losing intervening calls")
    func receiptsOncePerReply() throws {
        let first = ContentPart.buddyWorkerThread(.init(parentRunId: "r", requestId: "one", label: "Engineering"))
        let second = ContentPart.buddyWorkerThread(.init(parentRunId: "r", requestId: "two", label: "Design"))
        let other = ContentPart.buddyWorkerThread(.init(parentRunId: "other", requestId: "three", label: "Design"))
        let expedition = ContentPart.expedition(id: "e")
        let tool = ContentPart.tool(name: "mcp__unleashd_buddy__post", input: nil, displayText: nil, status: nil)
        let groups = ConversationTranscriptPresentation.groupMessages([
            ConversationMessage(role: .assistant, body: .parts([first, expedition, .text("Started")]), timestamp: ts(1)),
            ConversationMessage(role: .assistant, body: .parts([tool, second, expedition, tool, other]), timestamp: ts(2)),
            ConversationMessage(role: .user, body: .text("Update?"), timestamp: ts(3)),
            ConversationMessage(role: .assistant, body: .parts([second, expedition]), timestamp: ts(4)),
        ])
        try #require(groups.count == 3)
        guard case let .assistant(start) = groups[0], case let .assistant(update) = groups[2] else {
            Issue.record("Expected two separate assistant replies")
            return
        }
        let call = ConversationTranscriptPresentation.ToolCallItem(
            name: "mcp__unleashd_buddy__post", input: nil, displayText: nil, status: nil
        )
        #expect(start.segments == [
            .content(first), .content(expedition), .content(.text("Started")), .toolCalls([call, call]), .content(other)
        ])
        #expect(update.segments == [.content(second), .content(expedition)])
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
