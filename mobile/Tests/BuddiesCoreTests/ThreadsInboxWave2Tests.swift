import BuddiesCore
import BuddiesWire
import Foundation
import Testing

@Suite("Threads Inbox Wave-2 Presentation")
struct ThreadsInboxWave2Tests {
    private static func makeChannel(id: String = "ch_1", name: String = "general") -> Channel {
        Channel(
            id: id,
            workspaceId: "ws_1",
            kind: .public(name: name, purpose: "Updates"),
            createdBy: .owner,
            createdAt: "2026-12-29T00:00:00Z"
        )
    }

    private static func makePost(
        id: String,
        channelId: String = "ch_1",
        author: Actor = .buddy(id: "lead"),
        rootId: String? = nil,
        body: String = "hello",
        ord: String
    ) -> Post {
        Post(
            id: id,
            channelId: channelId,
            author: author,
            rootId: rootId,
            body: body,
            createdAt: "2026-12-29T00:00:00Z",
            ord: ord
        )
    }

    private static func makeThread(
        id: String,
        ord: String,
        replies: Int,
        participants: [Actor] = [.buddy(id: "lead"), .owner],
        tail: ThreadTail,
        unread: Int? = nil
    ) -> FollowedThread {
        FollowedThread(
            channel: makeChannel(),
            root: makePost(id: id, author: .owner, ord: ord),
            replies: replies,
            participants: participants,
            tail: tail,
            unread: unread
        )
    }

    private static func makeResponse(
        buddyId: String = "ada",
        threadRootId: String = "t1",
        state: ResponseState = .queued,
        waiting: RunWaiting? = nil,
        reach: LiveReach? = nil,
        silence: ChannelResponse.Silence? = nil
    ) -> ChannelResponse {
        ChannelResponse(
            channelId: "ch_1",
            threadRootId: threadRootId,
            buddyId: buddyId,
            startedAt: "2026-12-29T00:00:00Z",
            state: state,
            waiting: waiting,
            reach: reach,
            silence: silence
        )
    }

    // MARK: - ThreadsSnapshotOrder

    @Test("Preserves initial order, tracks pending updates, ignores owner replies, and re-sorts on applyRefresh")
    func snapshotOrderStabilityAndRefresh() {
        var order = ThreadsSnapshotOrder()

        let r1 = Self.makePost(id: "r1", author: .buddy(id: "lead"), rootId: "t1", ord: "0010")
        let r2 = Self.makePost(id: "r2", author: .buddy(id: "lead"), rootId: "t2", ord: "0008")
        let t1 = Self.makeThread(id: "t1", ord: "0001", replies: 1, tail: .unread(hidden: 0, posts: [r1]), unread: 1)
        let t2 = Self.makeThread(id: "t2", ord: "0002", replies: 1, tail: .caughtUp(hidden: 0, posts: [r2]), unread: 0)
        let t3 = Self.makeThread(id: "t3", ord: "0003", replies: 0, tail: .caughtUp(hidden: 0, posts: []), unread: 0)

        let initial = order.update(with: [t1, t2, t3])
        #expect(initial.map(\.id) == ["t1", "t2", "t3"])
        #expect(order.pendingUpdateCount == 0)
        #expect(order.stickyUnreadThreadIDs == ["t1"])
        #expect(order.newRepliesCount == 1)
        #expect(initial[0].isStickyUnread)
        #expect(initial[0].stickyUnreadReplyIDs == ["r1"])
        #expect(!initial[1].isStickyUnread)

        // Marking t1 read keeps its sticky unread tint and doesn't count as a pending update.
        let t1Read = Self.makeThread(id: "t1", ord: "0001", replies: 1, tail: .caughtUp(hidden: 0, posts: [r1]), unread: 0)
        let afterRead = order.update(with: [t1Read, t2, t3])
        #expect(afterRead.map(\.id) == ["t1", "t2", "t3"])
        #expect(afterRead[0].isStickyUnread)
        #expect(afterRead[0].stickyUnreadReplyIDs == ["r1"])
        #expect(order.pendingUpdateCount == 0)

        // Background refresh brings a new buddy reply on t2 (server puts t2 first) and a new thread t4.
        let r5 = Self.makePost(id: "r5", author: .buddy(id: "designer"), rootId: "t2", ord: "0020")
        // The server sends only unread replies in this tail. Including the already-read r2
        // inflated the count from two to three. The held card must keep r2 visible without tinting it.
        let t2Updated = Self.makeThread(id: "t2", ord: "0002", replies: 2, tail: .unread(hidden: 1, posts: [r5]), unread: 1)
        let t4 = Self.makeThread(id: "t4", ord: "0025", replies: 0, tail: .caughtUp(hidden: 0, posts: []), unread: 0)

        let afterBg = order.update(with: [t2Updated, t4, t1Read, t3])
        #expect(afterBg.map(\.id) == ["t1", "t2", "t3", "t4"])
        #expect(order.pendingUpdateCount == 2)
        #expect(order.stickyUnreadThreadIDs == ["t1", "t2"])
        #expect(afterBg[1].posts.map(\.id) == ["r2", "r5"])
        #expect(afterBg[1].hiddenCount == 0)
        #expect(afterBg[1].stickyUnreadReplyIDs == ["r5"])
        #expect(order.newRepliesCount == 2)

        // A repeat refresh with the same data preserves pendingUpdateCount instead of resetting it.
        _ = order.update(with: [t2Updated, t4, t1Read, t3])
        #expect(order.pendingUpdateCount == 2)

        // Owner's own reply on t3 does not increment pendingUpdateCount.
        let rOwner = Self.makePost(id: "r_owner", author: .owner, rootId: "t3", ord: "0030")
        order.recordLocalOwnerReply(rOwner, rootId: "t3")
        let t3Owner = Self.makeThread(id: "t3", ord: "0003", replies: 1, tail: .caughtUp(hidden: 0, posts: [rOwner]), unread: 0)
        _ = order.update(with: [t2Updated, t4, t1Read, t3Owner])
        #expect(order.pendingUpdateCount == 2)
        #expect(order.newRepliesCount == 2)

        // Explicit applyRefresh re-sorts to server order and clears pendingUpdateCount & caught-up sticky tint.
        let refreshed = order.applyRefresh(with: [t2Updated, t4, t1Read, t3Owner])
        #expect(refreshed.map(\.id) == ["t2", "t4", "t1", "t3"])
        #expect(order.pendingUpdateCount == 0)
        #expect(order.stickyUnreadThreadIDs == ["t2"])
        #expect(!refreshed[2].isStickyUnread)
    }

    @Test("Does not treat the first loaded batch after an empty pre-load refresh as pending updates")
    func emptyPreLoadDoesNotTriggerUpdatePill() {
        var order = ThreadsSnapshotOrder()
        let empty = order.update(with: [])
        #expect(empty.isEmpty)
        #expect(!order.hasInitialSnapshot)
        #expect(order.pendingUpdateCount == 0)

        let r1 = Self.makePost(id: "r1", author: .buddy(id: "lead"), rootId: "t1", ord: "0010")
        let t1 = Self.makeThread(id: "t1", ord: "0001", replies: 1, tail: .unread(hidden: 0, posts: [r1]), unread: 1)
        let first = order.update(with: [t1])
        #expect(first.map(\.id) == ["t1"])
        #expect(order.hasInitialSnapshot)
        #expect(order.pendingUpdateCount == 0)
    }

    @Test("Never shrinks shown replies mid-visit when server tail drops after mark-read")
    func heldRepliesNeverShrink() {
        var order = ThreadsSnapshotOrder()
        let replies = (1...4).map { idx in
            Self.makePost(id: "r\(idx)", author: .buddy(id: "lead"), rootId: "t1", ord: "000\(idx)")
        }
        let unreadThread = Self.makeThread(
            id: "t1",
            ord: "0000",
            replies: 6,
            tail: .unread(hidden: 2, posts: replies),
            unread: 4
        )
        let first = order.update(with: [unreadThread])
        #expect(first[0].posts.map(\.id) == ["r1", "r2", "r3", "r4"])
        #expect(first[0].hiddenCount == 2)

        let caughtUpThread = Self.makeThread(
            id: "t1",
            ord: "0000",
            replies: 6,
            tail: .caughtUp(hidden: 4, posts: Array(replies.suffix(2))),
            unread: 0
        )
        let second = order.update(with: [caughtUpThread])
        #expect(second[0].posts.map(\.id) == ["r1", "r2", "r3", "r4"])
        #expect(second[0].hiddenCount == 2)
        #expect(second[0].isStickyUnread)
    }

    // MARK: - formatParticipantsList

    @Test("Formats 1, 2, and 3+ participants with owner as 'you'")
    func participantsFormatting() {
        let names = ["lead": "Lead", "designer": "Designer", "qa": "QA"]

        #expect(formatParticipantsList(participants: [], buddyNames: names) == "")
        #expect(formatParticipantsList(participants: [.buddy(id: "lead")], buddyNames: names) == "Lead")
        #expect(formatParticipantsList(participants: [.owner], buddyNames: names) == "you")
        #expect(
            formatParticipantsList(participants: [.buddy(id: "lead"), .owner], buddyNames: names)
                == "Lead and you"
        )
        #expect(
            formatParticipantsList(
                participants: [.buddy(id: "lead"), .buddy(id: "designer"), .owner],
                buddyNames: names
            ) == "Lead, Designer and you"
        )
        #expect(
            formatParticipantsList(
                participants: [.owner, .buddy(id: "lead"), .buddy(id: "lead"), .buddy(id: "unknown_id")],
                buddyNames: names
            ) == "Lead, unknown_id and you"
        )
        #expect(
            formatParticipantsList(
                participants: [.buddy(id: "lead"), .buddy(id: "qa")],
                buddyNames: names,
                ownerLabel: "me"
            ) == "Lead and QA"
        )
    }

    // MARK: - formatThreadLiveStatus

    @Test("Formats silence notices and exact waiting/reach verbs")
    func liveStatusSilenceAndWaitingVerbs() {
        let names = ["ada": "Ada", "bob": "Bob"]

        #expect(formatThreadLiveStatus(responses: [], buddyNames: names) == nil)

        let silent = formatThreadLiveStatus(
            responses: [
                Self.makeResponse(
                    buddyId: "ada",
                    state: .replying,
                    silence: ChannelResponse.Silence(
                        minutes: 20,
                        waitingOn: "find ~/Downloads",
                        conversationId: "conv_123"
                    )
                )
            ],
            buddyNames: names
        )
        #expect(silent?.text == "Ada is replying…")
        #expect(silent?.hasRunning == true)
        #expect(silent?.silence?.text == "no output for 20 min — waiting on `find ~/Downloads`")
        #expect(silent?.silence?.conversationId == "conv_123")

        let silentWithoutCmd = formatThreadLiveStatus(
            responses: [
                Self.makeResponse(
                    buddyId: "ada",
                    state: .replying,
                    silence: ChannelResponse.Silence(minutes: 15, waitingOn: "   ", conversationId: "")
                )
            ],
            buddyNames: names
        )
        #expect(silentWithoutCmd?.silence?.text == "no output for 15 min")
        #expect(silentWithoutCmd?.silence?.conversationId == nil)

        let cases: [(RunWaiting, LiveReach?, String)] = [
            (
                .conversationBusy,
                .buddyToolOnly(harness: "codex"),
                "Ada is on codex: reads new messages at its next Buddy tool call or after this turn…"
            ),
            (
                .conversationBusy,
                .modelPick,
                "Ada is answering on your picked model after this turn…"
            ),
            (
                .conversationBusy,
                .turnNotLive,
                "Ada is answering after its current turn ends…"
            ),
            (
                .conversationBusy,
                nil,
                "Ada is answering after its current turn ends…"
            ),
            (
                .poolFull(active: 5, max: 5),
                nil,
                "Ada is queued at the run limit (5/5)…"
            ),
            (
                .notBefore(at: "2026-12-29T12:00:00Z"),
                nil,
                "Ada is waiting for its scheduled time…"
            ),
            (
                .taskPaused,
                nil,
                "Ada is waiting for the Task to resume…"
            ),
            (
                .buddyArchived,
                nil,
                "Ada is waiting while archived…"
            ),
        ]

        for (waiting, reach, expected) in cases {
            let status = formatThreadLiveStatus(
                responses: [Self.makeResponse(buddyId: "ada", state: .queued, waiting: waiting, reach: reach)],
                buddyNames: names
            )
            #expect(status?.text == expected)
            #expect(status?.hasRunning == false)
        }

        let grouped = formatThreadLiveStatus(
            responses: [
                Self.makeResponse(buddyId: "ada", state: .queued, waiting: .poolFull(active: 5, max: 5)),
                Self.makeResponse(buddyId: "ada", state: .queued, waiting: .poolFull(active: 5, max: 5)),
                Self.makeResponse(buddyId: "bob", state: .queued, waiting: .poolFull(active: 5, max: 5)),
            ],
            buddyNames: names
        )
        #expect(grouped?.text == "Ada (2 posts) and Bob are queued at the run limit (5/5)…")
    }
}
