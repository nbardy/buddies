import BuddiesCore
import BuddiesWire
import Foundation
import Testing

@Suite("ComposerDraftStore")
@MainActor
struct ComposerDraftStoreTests {
    private static func makeDefaults() -> (UserDefaults, String) {
        let suiteName = "com.bardy.buddies.tests.drafts.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        return (defaults, suiteName)
    }

    @Test("round-trips text and mentionConfigs, clears on empty text, and discards corrupt data")
    func draftRoundTripAndCleanup() {
        let (defaults, suiteName) = Self.makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = ComposerDraftStore(defaults: defaults)
        let channelKey = ComposerDraftStore.channelDraftId(channelId: "ch-1")
        let threadKey = ComposerDraftStore.channelDraftId(channelId: "ch-1", rootId: "post-9")
        let editKey = ComposerDraftStore.editPostDraftId(postId: "post-4")

        #expect(channelKey == "channel:ch-1")
        #expect(threadKey == "channel:ch-1:thread:post-9")
        #expect(editKey == "edit-post:post-4")

        let config = ConversationConfig(provider: "codex", model: .explicit(modelId: "gpt-6.3-astra", exact: true))
        let draft = ComposerDraft(
            text: "Hello [@Alice](buddy:b1)",
            mentionConfigs: [OwnerPostMentionConfig(buddyId: "b1", config: config)]
        )
        store.save(draft, for: threadKey)
        #expect(store.load(for: threadKey) == draft)
        #expect(store.load(for: channelKey).isEmpty)

        // Empty text deletes the stored key instead of leaving an empty object.
        store.save(ComposerDraft(text: "", mentionConfigs: draft.mentionConfigs), for: threadKey)
        #expect(store.load(for: threadKey) == ComposerDraft())
        #expect(defaults.object(forKey: "buddies.composer.draft.\(threadKey)") == nil)

        // Corrupt storage is discarded cleanly.
        defaults.set(Data("not json".utf8), forKey: "buddies.composer.draft.\(editKey)")
        #expect(store.load(for: editKey) == ComposerDraft())
        #expect(defaults.object(forKey: "buddies.composer.draft.\(editKey)") == nil)
    }

    @Test("mediaMarkdown frames images/videos as previews, strips brackets, and wraps tricky paths")
    func mediaMarkdownFraming() {
        #expect(
            ChannelsStore.mediaMarkdown(
                originalName: "shot [1].png",
                absolutePath: "/tmp/my shot (1).png",
                mimeType: "image/png"
            ) == "![shot 1](</tmp/my shot (1).png>)"
        )
        #expect(
            ChannelsStore.mediaMarkdown(
                originalName: "demo.mp4",
                absolutePath: "/tmp/demo.mp4",
                mimeType: "video/mp4"
            ) == "![demo](/tmp/demo.mp4)"
        )
        #expect(
            ChannelsStore.mediaMarkdown(
                originalName: "report [final].pdf",
                absolutePath: "/tmp/a<b>c.pdf",
                mimeType: "application/pdf"
            ) == "[report final.pdf](</tmp/a%3Cb%3Ec.pdf>)"
        )
    }
}
