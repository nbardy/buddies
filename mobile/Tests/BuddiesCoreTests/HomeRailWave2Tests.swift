import BuddiesCore
import BuddiesWire
import Foundation
import Testing

@Suite("Wave 2 Home & Rail Preferences")
@MainActor
struct HomeRailWave2Tests {
    private static func makeDefaults() -> (UserDefaults, String) {
        let suiteName = "com.bardy.buddies.tests.homeRailWave2.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        return (defaults, suiteName)
    }

    private static func makeChannel(id: String, name: String) -> Channel {
        Channel(
            id: id,
            workspaceId: "ws-1",
            kind: .public(name: name, purpose: "\(name) channel"),
            createdBy: .owner,
            createdAt: "2026-12-29T00:00:00Z"
        )
    }

    private static func makeBuddy(id: String, name: String) -> Buddy {
        Buddy(
            id: id,
            workspaceId: "ws-1",
            slug: name.lowercased(),
            name: name,
            role: "Engineer",
            status: .active,
            maxActiveRuns: 2,
            createdAt: "2026-12-29T00:00:00Z"
        )
    }

    @Test("starred channels and buddies persist across store instances")
    func starredPersistence() {
        let (defaults, suiteName) = Self.makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = PreferencesStore(defaults: defaults)
        #expect(store.starredChannelIDs.isEmpty)
        #expect(store.starredBuddyIDs.isEmpty)

        store.toggleStarredChannel("ch-2")
        store.toggleStarredChannel("ch-1")
        store.toggleStarredBuddy("b-3")
        #expect(store.isChannelStarred("ch-2"))
        #expect(store.isBuddyStarred("b-3"))

        // Toggle off
        store.toggleStarredChannel("ch-1")
        #expect(!store.isChannelStarred("ch-1"))

        let reloaded = PreferencesStore(defaults: defaults)
        #expect(reloaded.starredChannelIDs == ["ch-2"])
        #expect(reloaded.starredBuddyIDs == ["b-3"])
    }

    @Test("sortedChannels puts starred channels first preserving relative order")
    func sortedChannelsOrdering() {
        let channels = [
            Self.makeChannel(id: "c1", name: "general"),
            Self.makeChannel(id: "c2", name: "design"),
            Self.makeChannel(id: "c3", name: "eng"),
            Self.makeChannel(id: "c4", name: "ops"),
        ]

        let sorted = PreferencesStore.sortedChannels(channels, starred: ["c4", "c2"])
        #expect(sorted.map(\.id) == ["c2", "c4", "c1", "c3"])

        let unchanged = PreferencesStore.sortedChannels(channels, starred: [])
        #expect(unchanged.map(\.id) == ["c1", "c2", "c3", "c4"])
    }

    @Test("sortedBuddies puts starred buddies first preserving relative order")
    func sortedBuddiesOrdering() {
        let buddies = [
            Self.makeBuddy(id: "b1", name: "Alice"),
            Self.makeBuddy(id: "b2", name: "Bob"),
            Self.makeBuddy(id: "b3", name: "Carol"),
            Self.makeBuddy(id: "b4", name: "Dave"),
        ]

        let sorted = PreferencesStore.sortedBuddies(buddies, starred: ["b3", "b1"])
        #expect(sorted.map(\.id) == ["b1", "b3", "b2", "b4"])
    }

    @Test("pinned tasks pin idempotently, reorder with clamping, isolate workspaces, and persist")
    func pinnedTasksOrderingAndPersistence() {
        let (defaults, suiteName) = Self.makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = PreferencesStore(defaults: defaults)
        store.pinTask("t1", in: "ws-1")
        store.pinTask("t2", in: "ws-1")
        store.pinTask("t3", in: "ws-1")
        store.pinTask("t2", in: "ws-1") // duplicate ignored
        store.pinTask("t9", in: "ws-2")

        #expect(store.pinnedTaskIDs(in: "ws-1") == ["t1", "t2", "t3"])
        #expect(store.pinnedTaskIDs(in: "ws-2") == ["t9"])
        #expect(store.isTaskPinned("t2", in: "ws-1"))
        #expect(!store.isTaskPinned("t2", in: "ws-2"))

        // Reorder earlier and clamp past start/end
        store.movePinnedTask("t3", in: "ws-1", by: -1)
        #expect(store.pinnedTaskIDs(in: "ws-1") == ["t1", "t3", "t2"])

        store.movePinnedTask("t1", in: "ws-1", by: -5)
        #expect(store.pinnedTaskIDs(in: "ws-1") == ["t1", "t3", "t2"])

        store.movePinnedTask("t1", in: "ws-1", by: 10)
        #expect(store.pinnedTaskIDs(in: "ws-1") == ["t3", "t2", "t1"])

        // Unpin cleans empty workspace entry
        store.unpinTask("t9", in: "ws-2")
        #expect(store.pinnedTaskIDsByWorkspace["ws-2"] == nil)

        let reloaded = PreferencesStore(defaults: defaults)
        #expect(reloaded.pinnedTaskIDs(in: "ws-1") == ["t3", "t2", "t1"])
        #expect(reloaded.pinnedTaskIDs(in: "ws-2").isEmpty)
    }
}
