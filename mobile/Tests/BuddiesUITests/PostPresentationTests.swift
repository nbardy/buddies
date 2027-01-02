import BuddiesCore
@testable import BuddiesUI
import BuddiesWire
import Foundation
import Testing

@Suite("PostPresentation")
struct PostPresentationTests {
    private static func makePost(
        id: String,
        author: Actor = .buddy(id: "b1"),
        replyToId: String? = "root",
        purpose: String? = nil,
        body: String = "hello",
        conversationId: String? = nil,
        createdAt: String = "2026-12-29T10:00:00Z",
        ord: String = "0001",
        request: RequestState = .none,
        rootId: String? = nil
    ) -> Post {
        Post(
            id: id,
            channelId: "ch_1",
            author: author,
            rootId: rootId,
            replyToId: replyToId,
            purpose: purpose,
            body: body,
            request: request,
            conversationId: conversationId,
            createdAt: createdAt,
            ord: ord
        )
    }

    @Test("purpose labels hide reply, expedition*, and host_command and humanize underscores")
    func purposeLabels() {
        #expect(PostPurposeLabel.classify(nil) == .none)
        #expect(PostPurposeLabel.classify("") == .none)
        #expect(PostPurposeLabel.classify("reply") == .hidden("reply"))
        #expect(PostPurposeLabel.classify("host_command") == .hidden("host_command"))
        #expect(PostPurposeLabel.classify("expedition") == .hidden("expedition"))
        #expect(PostPurposeLabel.classify("expedition_status") == .hidden("expedition_status"))
        #expect(PostPurposeLabel.classify("expedition_custom") == .hidden("expedition_custom"))
        #expect(PostPurposeLabel.classify("status_update") == .labelled("status update"))
        #expect(PostPurposeLabel.classify("status_update").text == "status update")
        #expect(PostPurposeLabel.classify("reply_failed").text == nil)
        #expect(PostPurposeLabel.classify("reply").text == nil)
    }

    @MainActor
    @Test("superseded reply_failed posts are hidden only for the same Buddy and replyToId")
    func supersededReplyFailures() {
        let posts = [
            Self.makePost(id: "f1", author: .buddy(id: "b1"), replyToId: "t1", purpose: "reply_failed", ord: "0001"),
            Self.makePost(id: "f2", author: .buddy(id: "b1"), replyToId: "t1", purpose: "reply_failed", ord: "0002"),
            Self.makePost(id: "ok", author: .buddy(id: "b1"), replyToId: "t1", purpose: "reply", ord: "0003"),
            Self.makePost(id: "other_buddy", author: .buddy(id: "b2"), replyToId: "t1", purpose: "reply_failed", ord: "0004"),
            Self.makePost(id: "other_target", author: .buddy(id: "b1"), replyToId: "t2", purpose: "reply_failed", ord: "0005"),
            Self.makePost(id: "owner_post", author: .owner, replyToId: "t2", purpose: "reply", ord: "0006"),
            Self.makePost(id: "f3", author: .buddy(id: "b2"), replyToId: "t1", purpose: "reply_failed", ord: "0007"),
        ]
        let visible = ChannelsStore.withoutSupersededFailures(posts).map(\.id)
        #expect(visible == ["ok", "other_target", "owner_post", "f3"])
    }

    @Test("continuation grouping breaks when conversationId changes")
    func continuationBreaksOnConversationChange() {
        let p1 = Self.makePost(id: "p1", conversationId: "conv_1", createdAt: "2026-12-29T10:00:00Z")
        let p2Same = Self.makePost(id: "p2", conversationId: "conv_1", createdAt: "2026-12-29T10:01:00Z")
        let p3Different = Self.makePost(id: "p3", conversationId: "conv_2", createdAt: "2026-12-29T10:01:00Z")
        let p4Nil = Self.makePost(id: "p4", conversationId: nil, createdAt: "2026-12-29T10:01:00Z")

        #expect(PostGrouping.isContinuation(previous: p1, current: p2Same))
        #expect(!PostGrouping.isContinuation(previous: p1, current: p3Different))
        #expect(!PostGrouping.isContinuation(previous: p1, current: p4Nil))
    }

    @Test("failed reply detection matches both purpose reply_failed and request failed")
    func failedReplyDetection() {
        let retryable = Self.makePost(id: "1", purpose: "reply_failed", body: "Couldn’t reply: out_of_tokens")
        #expect(PostFailure.kind(for: retryable) == .replyFailed(retryable: true))
        #expect(PostFailure.detailMessage(from: retryable.body) == "out_of_tokens")

        let nonRetryable = Self.makePost(id: "2", purpose: "reply_failed", body: "Buddy is archived")
        #expect(PostFailure.kind(for: nonRetryable) == .replyFailed(retryable: false))

        let reqFailed = Self.makePost(id: "3", request: .failed)
        #expect(PostFailure.kind(for: reqFailed) == .requestFailed)
    }

    @Test("retry covers Gemini quota and the exact legacy missing-post notice only on failed replies")
    func quotaRetry() {
        let quota = "Gemini individual quota reached. Resets in 19m12s."
        #expect(PostFailure.detailMessage(from: "Couldn't reply: error: " + quota) == quota)
        let legacy = PostFailure.detailMessage(from: "Couldn’t reply: the turn ended without a channel post")
        #expect(legacy == "The turn ended without a post. No reason was recorded.")
        for body in [
            "Couldn’t reply: the turn ended without a channel post",
            "Couldn’t reply: the turn ended without a channel post — last output: Waiting on the shared mobile build queue.",
            "Couldn't reply: error: Gemini individual quota reached. Resets in 19m12s.",
        ] {
            let failure = Self.makePost(id: "failed", purpose: "reply_failed", body: body)
            #expect(PostFailure.kind(for: failure) == .replyFailed(retryable: true))
            #expect(PostFailure.kind(for: Self.makePost(id: "ordinary", body: body)) == .none)
        }
        for body in [
            "Couldn’t reply: the turn ended without a channel post because the Buddy was archived",
            "Couldn’t reply: workspace quota reached",
        ] {
            let failure = Self.makePost(id: "failed", purpose: "reply_failed", body: body)
            #expect(PostFailure.kind(for: failure) == .replyFailed(retryable: false))
        }
    }

    @Test("request badge wording matches web REQUEST_LABEL")
    func requestBadgeWording() {
        #expect(PostRequestBadge.from(.none) == nil)
        #expect(PostRequestBadge.from(.awaiting)?.label == "Awaiting an answer")
        #expect(PostRequestBadge.from(.answered(answerId: "a"))?.label == "Answered")
        #expect(PostRequestBadge.from(.cancelled)?.label == "Cancelled")
        #expect(PostRequestBadge.from(.failed)?.label == "Failed")
    }

    @Test("permalinks match channel-link.ts for roots and replies")
    func permalinks() {
        let root = Self.makePost(id: "p_root", rootId: nil)
        #expect(
            PostPermalink.path(workspaceId: "ws_1", post: root)
                == "/buddies/workspaces/ws_1/channels?channel=ch_1&thread=p_root"
        )
        let reply = Self.makePost(id: "p_reply", rootId: "p_root")
        #expect(
            PostPermalink.path(workspaceId: "ws_1", post: reply)
                == "/buddies/workspaces/ws_1/channels?channel=ch_1&thread=p_root&post=p_reply"
        )
    }

    @Test("emoji catalog loads and ranks recently used emoji first")
    func emojiCatalogRanking() {
        #expect(!EmojiCatalog.all.isEmpty)
        let ranked = EmojiCatalog.rank(query: "", usage: ["🚀": 5, "🔥": 2], limit: 3)
        #expect(ranked.first?.emoji == "🚀")
        #expect(ranked.dropFirst().first?.emoji == "🔥")
    }

    @MainActor
    @Test("A completed post clears only submitted attachments and the matching text and model choices")
    func draftEditedDuringUpload() {
        let image = MediaAttachmentUpload(filename: "photo.png", mimeType: "image/png", data: Data([1]))
        let pasted = MediaAttachmentUpload(filename: "photo.png", mimeType: "image/png", data: Data([1]))
        let submitted = PostSubmission(text: "Hi @Iris", attachments: [image], mentionPicks: [
            "iris": ConversationConfig(provider: "gemini")
        ])
        var edited = submitted
        edited.text += " please call"
        edited.attachments.append(pasted)
        edited.acknowledge(submitted)
        #expect(edited.text == "Hi @Iris please call")
        #expect(edited.mentionPicks == submitted.mentionPicks)
        #expect(edited.attachments.map(\.id) == [pasted.id])

        var switched = submitted
        switched.mentionPicks["iris"] = ConversationConfig(provider: "codex")
        switched.acknowledge(submitted)
        #expect(switched.text == submitted.text)
        #expect(switched.mentionPicks["iris"]?.provider == "codex")

        var sent = submitted
        sent.acknowledge(submitted)
        #expect(sent.text.isEmpty && sent.mentionPicks.isEmpty && sent.attachments.isEmpty)
    }

    @Test("PostSubmission resolves typed mentions, preserves mentionConfigs, and rejects foreign mentions")
    func postSubmissionPreparation() {
        let buddy = Buddy(
            id: "buddy_1",
            workspaceId: "ws_1",
            slug: "ui-engineer",
            name: "UI Engineer",
            role: "UI",
            status: .active,
            maxActiveRuns: 2,
            createdAt: "2026-12-29T00:00:00Z"
        )
        let pickedConfig = ConversationConfig(provider: "codex", model: .explicit(modelId: "gpt-6.3-astra"))

        #expect(
            PostSubmission.prepare(rawText: "   ", hasAttachments: false, buddies: [buddy], mentionPicks: [:])
                == .empty
        )

        if case let .ready(attOnly) = PostSubmission.prepare(
            rawText: "  ",
            hasAttachments: true,
            buddies: [buddy],
            mentionPicks: [:]
        ) {
            #expect(attOnly.body.isEmpty)
            #expect(attOnly.mentionConfigs.isEmpty)
        } else {
            Issue.record("Expected attachment-only submission to be ready")
        }

        if case let .ready(resolved) = PostSubmission.prepare(
            rawText: "Hey @UI Engineer please check this",
            hasAttachments: false,
            buddies: [buddy],
            mentionPicks: [buddy.id: pickedConfig]
        ) {
            #expect(resolved.body == "Hey [@UI Engineer](buddy:buddy_1) please check this")
            #expect(resolved.mentionConfigs == [OwnerPostMentionConfig(buddyId: buddy.id, config: pickedConfig)])
        } else {
            Issue.record("Expected typed mention to resolve with mentionConfigs")
        }

        if case let .foreignMention(message) = PostSubmission.prepare(
            rawText: "Ping [@Other](buddy:buddy_other)",
            hasAttachments: false,
            buddies: [buddy],
            mentionPicks: [:]
        ) {
            #expect(message.contains("not a Buddy in this workspace"))
        } else {
            Issue.record("Expected foreign mention rejection")
        }
    }
}
