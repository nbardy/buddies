import BuddiesWire
import Foundation
import Observation

/// Persisted state for a channel, thread, or edit-post composer draft.
public struct ComposerDraft: Codable, Sendable, Equatable {
    public var text: String
    public var mentionConfigs: [OwnerPostMentionConfig]

    public init(text: String = "", mentionConfigs: [OwnerPostMentionConfig] = []) {
        self.text = text
        self.mentionConfigs = mentionConfigs
    }

    /// Empty text clears the draft instead of keeping an empty payload (matches web `encodeChannelDraft`).
    public var isEmpty: Bool {
        text.isEmpty
    }
}

/// Device-local `UserDefaults` store for channel, thread, and post-edit composer drafts.
///
/// Keys match the desktop convention (`channel:<id>`, `channel:<id>:thread:<rootId>`,
/// `edit-post:<postId>`) so each composer has an independent draft that survives navigation.
@MainActor
@Observable
public final class ComposerDraftStore {
    public static let shared = ComposerDraftStore()

    private static let keyPrefix = "buddies.composer.draft."

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let encoder = JSONEncoder()
    @ObservationIgnored private let decoder = JSONDecoder()

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// Draft id for a channel or thread composer (matches web `channelDraftId`).
    public static func channelDraftId(channelId: String, rootId: String? = nil) -> String {
        if let rootId {
            return "channel:\(channelId):thread:\(rootId)"
        }
        return "channel:\(channelId)"
    }

    /// Draft id for editing an existing post (matches web `edit-post:<id>`).
    public static func editPostDraftId(postId: String) -> String {
        "edit-post:\(postId)"
    }

    public func load(for key: String) -> ComposerDraft {
        let storageKey = Self.storageKey(for: key)
        guard let data = defaults.data(forKey: storageKey) else {
            return ComposerDraft()
        }
        // Local storage is untrusted across schema changes: discard unreadable payloads whole.
        guard let draft = try? decoder.decode(ComposerDraft.self, from: data) else {
            defaults.removeObject(forKey: storageKey)
            return ComposerDraft()
        }
        return draft
    }

    public func save(_ draft: ComposerDraft, for key: String) {
        let storageKey = Self.storageKey(for: key)
        if draft.isEmpty {
            defaults.removeObject(forKey: storageKey)
            return
        }
        if let data = try? encoder.encode(draft) {
            defaults.set(data, forKey: storageKey)
        }
    }

    public func clear(for key: String) {
        defaults.removeObject(forKey: Self.storageKey(for: key))
    }

    private static func storageKey(for key: String) -> String {
        "\(keyPrefix)\(key)"
    }
}
