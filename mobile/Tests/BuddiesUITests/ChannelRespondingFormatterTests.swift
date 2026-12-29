import BuddiesUI
import BuddiesWire
import Testing

@Suite("ChannelRespondingFormatter")
struct ChannelRespondingFormatterTests {
    private static func response(
        root: String = "root_1",
        buddy: String,
        state: ResponseState,
        waiting: RunWaiting? = nil,
        reach: LiveReach? = nil,
        silence: ChannelResponse.Silence? = nil
    ) -> ChannelResponse {
        ChannelResponse(
            channelId: "ch_1",
            threadRootId: root,
            buddyId: buddy,
            startedAt: "2026-12-29T10:00:00Z",
            state: state,
            waiting: waiting,
            reach: reach,
            silence: silence
        )
    }

    private static let names: [String: String] = [
        "ui": "UI Engineer",
        "lead": "Dev Lead",
        "qa": "QA",
    ]

    // Regression: ORing `running` per Buddy turned 1 running + 1 queued into "UI Engineer ×2 is responding".
    @Test("one running plus one queued for the same Buddy never collapses into ×2")
    func runningPlusQueuedSameBuddy() {
        let rows = [
            Self.response(buddy: "ui", state: .replying),
            Self.response(buddy: "ui", state: .queued),
        ]
        let note = ChannelRespondingFormatter.note(for: rows) { Self.names[$0] ?? $0 }
        #expect(note?.text == "UI Engineer is replying… · UI Engineer is queued…")
        #expect(note?.hasRunning == true)
        #expect(note?.silence == nil)
    }

    @Test("multiple queued posts for one Buddy and multiple Buddies per verb match web wording")
    func groupingAndAgreement() {
        let rows = [
            Self.response(buddy: "ui", state: .replying),
            Self.response(buddy: "ui", state: .queued),
            Self.response(buddy: "ui", state: .queued),
            Self.response(buddy: "lead", state: .queued),
            Self.response(buddy: "qa", state: .queued),
        ]
        let note = ChannelRespondingFormatter.note(for: rows) { Self.names[$0] ?? $0 }
        #expect(note?.text == "UI Engineer is replying… · UI Engineer (2 posts), Dev Lead and QA are queued…")
    }

    @Test("waiting and reach reasons match web verbs exhaustively")
    func waitingAndReachVerbs() {
        let cases: [(RunWaiting?, LiveReach?, String)] = [
            (.conversationBusy, .buddyToolOnly(harness: "codex"), "on codex: reads new messages at its next Buddy tool call or after this turn…"),
            (.conversationBusy, .modelPick, "answering on your picked model after this turn…"),
            (.conversationBusy, .turnNotLive, "answering after its current turn ends…"),
            (.conversationBusy, nil, "answering after its current turn ends…"),
            (.conversationBusy, .unknown("future"), "answering after its current turn ends…"),
            (.poolFull(active: 5, max: 5), nil, "queued at the run limit (5/5)…"),
            (.notBefore(at: "2026-12-29T12:00:00Z"), nil, "waiting for its scheduled time…"),
            (.taskPaused, nil, "waiting for the Task to resume…"),
            (.buddyArchived, nil, "waiting while archived…"),
            (.unknown("new_reason"), nil, "queued…"),
        ]
        for (waiting, reach, expectedVerb) in cases {
            let row = Self.response(buddy: "ui", state: .queued, waiting: waiting, reach: reach)
            #expect(ChannelRespondingFormatter.verb(for: row) == expectedVerb)
        }
    }

    @Test("silence notice includes waitingOn command, prefers longest silence, and keeps conversationId")
    func silenceNotice() {
        let rows = [
            Self.response(
                buddy: "ui",
                state: .replying,
                silence: .init(minutes: 15, waitingOn: nil, conversationId: "conv_short")
            ),
            Self.response(
                buddy: "lead",
                state: .replying,
                silence: .init(minutes: 25, waitingOn: "find ~/Downloads", conversationId: "conv_long")
            ),
        ]
        let note = ChannelRespondingFormatter.note(for: rows) { Self.names[$0] ?? $0 }
        #expect(note?.silence == ChannelRespondingNote.SilenceNotice(
            text: "no output for 25 min — waiting on `find ~/Downloads`",
            conversationId: "conv_long"
        ))
    }

    @Test("groupByRoot splits responses by thread root")
    func groupByRoot() {
        let rows = [
            Self.response(root: "r1", buddy: "ui", state: .replying),
            Self.response(root: "r2", buddy: "lead", state: .queued),
            Self.response(root: "r1", buddy: "ui", state: .queued),
        ]
        let grouped = ChannelRespondingFormatter.groupByRoot(rows)
        #expect(grouped["r1"]?.count == 2)
        #expect(grouped["r2"]?.count == 1)
    }
}
