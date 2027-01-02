import BuddiesWire
import Foundation
import Observation

/// User preference for light/dark appearance (used when overriding or complementing palette polarity).
public enum AppColorSchemePreference: String, CaseIterable, Sendable, Codable, Identifiable {
    case system
    case light
    case dark

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .system: "Auto"
        case .light: "Light"
        case .dark: "Dark"
        }
    }
}

/// `UserDefaults`-backed voice, palette, and UI preferences.
@MainActor
@Observable
public final class PreferencesStore {
    public static let shared = PreferencesStore()

    public static let defaultKokoroVoiceId = "af_heart"
    public static let defaultKokoroSpeed: Float = 1.0
    public static let defaultAutoReadReplies = false
    public static let defaultParakeetModelVersion = "fluid-speech-pro"
    public static let defaultVoiceWaveformStyle = "oceanic-caustics"
    public static let defaultUseOnDeviceSTT = true
    public static let defaultColorScheme: AppColorSchemePreference = .system
    public static let defaultHapticsEnabled = true
    public static let defaultPaletteKey = Palette16.defaultKey

    /// One-time migration version for upgrading Build 3 saved STT selections to Fluid Speech Pro.
    public static let sttMigrationVersionKey = "buddies.voice.sttMigrationVersion"
    public static let currentSTTMigrationVersion = 1
    public static let legacyParakeetModelVersions: Set<String> = ["parakeet-ultra", "ultra", "v3"]

    private enum Keys {
        static let kokoroVoiceId = "buddies.preferences.kokoroVoiceId"
        static let kokoroSpeed = "buddies.preferences.kokoroSpeed"
        static let autoReadReplies = "buddies.preferences.autoReadReplies"
        static let parakeetModelVersion = "buddies.preferences.parakeetModelVersion"
        static let voiceWaveformStyle = "buddies.preferences.voiceWaveformStyle"
        static let useOnDeviceSTT = "buddies.preferences.useOnDeviceSTT"
        static let colorScheme = "buddies.preferences.colorScheme"
        static let hapticsEnabled = "buddies.preferences.hapticsEnabled"
        static let paletteKey = "buddies.preferences.paletteKey"
        static let cachedCustomPalettes = "buddies.preferences.cachedCustomPalettes"
        static let starredChannelIDs = "buddies.preferences.starredChannelIDs"
        static let starredBuddyIDs = "buddies.preferences.starredBuddyIDs"
        static let pinnedTaskIDsByWorkspace = "buddies.preferences.pinnedTaskIDsByWorkspace"
    }

    /// Runs the one-time idempotent migration from legacy Build 3 Parakeet defaults
    /// (`parakeet-ultra`, `ultra`, `v3`) to `fluid-speech-pro`. Returns `true` if a
    /// stored value was migrated. Subsequent intentional switches are preserved.
    @discardableResult
    public static func migrateLegacySTTSelectionIfNeeded(defaults: UserDefaults) -> Bool {
        let appliedVersion = defaults.integer(forKey: sttMigrationVersionKey)
        guard appliedVersion < currentSTTMigrationVersion else {
            return false
        }

        var migrated = false
        if let saved = defaults.string(forKey: Keys.parakeetModelVersion),
           legacyParakeetModelVersions.contains(saved)
        {
            defaults.set(defaultParakeetModelVersion, forKey: Keys.parakeetModelVersion)
            migrated = true
        }
        defaults.set(currentSTTMigrationVersion, forKey: sttMigrationVersionKey)
        return migrated
    }

    @ObservationIgnored private let defaults: UserDefaults

    public var kokoroVoiceId: String {
        didSet {
            defaults.set(kokoroVoiceId, forKey: Keys.kokoroVoiceId)
        }
    }

    public var kokoroSpeed: Float {
        didSet {
            defaults.set(kokoroSpeed, forKey: Keys.kokoroSpeed)
        }
    }

    public var autoReadReplies: Bool {
        didSet {
            defaults.set(autoReadReplies, forKey: Keys.autoReadReplies)
        }
    }

    public var parakeetModelVersion: String {
        didSet {
            defaults.set(parakeetModelVersion, forKey: Keys.parakeetModelVersion)
        }
    }

    public var voiceWaveformStyle: String {
        didSet {
            defaults.set(voiceWaveformStyle, forKey: Keys.voiceWaveformStyle)
        }
    }

    public var useOnDeviceSTT: Bool {
        didSet {
            defaults.set(useOnDeviceSTT, forKey: Keys.useOnDeviceSTT)
        }
    }

    public var colorScheme: AppColorSchemePreference {
        didSet {
            defaults.set(colorScheme.rawValue, forKey: Keys.colorScheme)
        }
    }

    public var hapticsEnabled: Bool {
        didSet {
            defaults.set(hapticsEnabled, forKey: Keys.hapticsEnabled)
        }
    }

    /// Active desktop-unified `Palette16` key (built-in key or `custom_N`), synced with `/api/settings`.
    public var paletteKey: String {
        didSet {
            defaults.set(paletteKey, forKey: Keys.paletteKey)
        }
    }

    /// Cached custom palettes from `/api/custom-palettes` so cold launches preserve custom themes.
    public var cachedCustomPalettes: [String: Palette16] {
        didSet {
            if let data = try? JSONEncoder().encode(cachedCustomPalettes) {
                defaults.set(data, forKey: Keys.cachedCustomPalettes)
            }
        }
    }

    /// Starred public channel IDs (sorted to the top of workspace rails).
    public var starredChannelIDs: Set<String> {
        didSet {
            defaults.set(starredChannelIDs.sorted(), forKey: Keys.starredChannelIDs)
        }
    }

    /// Starred Buddy IDs (sorted to the top of workspace rails and Home team carousel).
    public var starredBuddyIDs: Set<String> {
        didSet {
            defaults.set(starredBuddyIDs.sorted(), forKey: Keys.starredBuddyIDs)
        }
    }

    /// Ordered pinned task IDs per workspace for Workspace Home.
    public var pinnedTaskIDsByWorkspace: [String: [String]] {
        didSet {
            if let data = try? JSONEncoder().encode(pinnedTaskIDsByWorkspace) {
                defaults.set(data, forKey: Keys.pinnedTaskIDsByWorkspace)
            }
        }
    }

    /// Active resolved `Palette16` (checks custom palettes first, then built-ins, then Dracula).
    public var resolvedPalette: Palette16 {
        cachedCustomPalettes[paletteKey]
            ?? Palette16.builtIn[paletteKey]
            ?? Palette16.dracula
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        Self.migrateLegacySTTSelectionIfNeeded(defaults: defaults)
        self.kokoroVoiceId = defaults.string(forKey: Keys.kokoroVoiceId) ?? Self.defaultKokoroVoiceId
        self.kokoroSpeed = defaults.object(forKey: Keys.kokoroSpeed) != nil
            ? defaults.float(forKey: Keys.kokoroSpeed)
            : Self.defaultKokoroSpeed
        self.autoReadReplies = defaults.object(forKey: Keys.autoReadReplies) != nil
            ? defaults.bool(forKey: Keys.autoReadReplies)
            : Self.defaultAutoReadReplies
        self.parakeetModelVersion = defaults.string(forKey: Keys.parakeetModelVersion) ?? Self.defaultParakeetModelVersion
        self.voiceWaveformStyle = defaults.string(forKey: Keys.voiceWaveformStyle) ?? Self.defaultVoiceWaveformStyle
        self.useOnDeviceSTT = defaults.object(forKey: Keys.useOnDeviceSTT) != nil
            ? defaults.bool(forKey: Keys.useOnDeviceSTT)
            : Self.defaultUseOnDeviceSTT
        self.colorScheme = defaults.string(forKey: Keys.colorScheme)
            .flatMap(AppColorSchemePreference.init(rawValue:)) ?? Self.defaultColorScheme
        self.hapticsEnabled = defaults.object(forKey: Keys.hapticsEnabled) != nil
            ? defaults.bool(forKey: Keys.hapticsEnabled)
            : Self.defaultHapticsEnabled
        self.paletteKey = defaults.string(forKey: Keys.paletteKey) ?? Self.defaultPaletteKey
        if let data = defaults.data(forKey: Keys.cachedCustomPalettes),
           let decoded = try? JSONDecoder().decode([String: Palette16].self, from: data) {
            self.cachedCustomPalettes = decoded
        } else {
            self.cachedCustomPalettes = [:]
        }
        self.starredChannelIDs = Set(defaults.stringArray(forKey: Keys.starredChannelIDs) ?? [])
        self.starredBuddyIDs = Set(defaults.stringArray(forKey: Keys.starredBuddyIDs) ?? [])
        if let data = defaults.data(forKey: Keys.pinnedTaskIDsByWorkspace),
           let decoded = try? JSONDecoder().decode([String: [String]].self, from: data) {
            self.pinnedTaskIDsByWorkspace = decoded
        } else {
            self.pinnedTaskIDsByWorkspace = [:]
        }
    }

    // MARK: - Stars & Pinned Tasks

    public func isChannelStarred(_ channelId: String) -> Bool {
        starredChannelIDs.contains(channelId)
    }

    public func toggleStarredChannel(_ channelId: String) {
        if starredChannelIDs.contains(channelId) {
            starredChannelIDs.remove(channelId)
        } else {
            starredChannelIDs.insert(channelId)
        }
    }

    public func isBuddyStarred(_ buddyId: String) -> Bool {
        starredBuddyIDs.contains(buddyId)
    }

    public func toggleStarredBuddy(_ buddyId: String) {
        if starredBuddyIDs.contains(buddyId) {
            starredBuddyIDs.remove(buddyId)
        } else {
            starredBuddyIDs.insert(buddyId)
        }
    }

    public func pinnedTaskIDs(in workspaceId: String) -> [String] {
        pinnedTaskIDsByWorkspace[workspaceId] ?? []
    }

    public func isTaskPinned(_ taskId: String, in workspaceId: String) -> Bool {
        pinnedTaskIDsByWorkspace[workspaceId]?.contains(taskId) == true
    }

    public func pinTask(_ taskId: String, in workspaceId: String) {
        var ids = pinnedTaskIDsByWorkspace[workspaceId] ?? []
        guard !ids.contains(taskId) else { return }
        ids.append(taskId)
        pinnedTaskIDsByWorkspace[workspaceId] = ids
    }

    public func unpinTask(_ taskId: String, in workspaceId: String) {
        guard var ids = pinnedTaskIDsByWorkspace[workspaceId] else { return }
        ids.removeAll { $0 == taskId }
        if ids.isEmpty {
            pinnedTaskIDsByWorkspace.removeValue(forKey: workspaceId)
        } else {
            pinnedTaskIDsByWorkspace[workspaceId] = ids
        }
    }

    /// Moves a pinned task within its workspace's pin order by `offset` (negative moves earlier,
    /// positive moves later), clamped to valid bounds.
    public func movePinnedTask(_ taskId: String, in workspaceId: String, by offset: Int) {
        guard offset != 0,
              var ids = pinnedTaskIDsByWorkspace[workspaceId],
              let fromIndex = ids.firstIndex(of: taskId) else {
            return
        }
        let targetIndex = min(max(fromIndex + offset, 0), ids.count - 1)
        guard targetIndex != fromIndex else { return }
        let moved = ids.remove(at: fromIndex)
        ids.insert(moved, at: targetIndex)
        pinnedTaskIDsByWorkspace[workspaceId] = ids
    }

    // MARK: - Pure Sorting Helpers

    /// Returns channels with starred items first, preserving relative order within each group.
    public static func sortedChannels(_ channels: [Channel], starred: Set<String>) -> [Channel] {
        guard !starred.isEmpty else { return channels }
        var first: [Channel] = []
        var rest: [Channel] = []
        first.reserveCapacity(channels.count)
        rest.reserveCapacity(channels.count)
        for channel in channels {
            if starred.contains(channel.id) {
                first.append(channel)
            } else {
                rest.append(channel)
            }
        }
        return first + rest
    }

    /// Returns Buddies with starred items first, preserving relative order within each group.
    public static func sortedBuddies(_ buddies: [Buddy], starred: Set<String>) -> [Buddy] {
        guard !starred.isEmpty else { return buddies }
        var first: [Buddy] = []
        var rest: [Buddy] = []
        first.reserveCapacity(buddies.count)
        rest.reserveCapacity(buddies.count)
        for buddy in buddies {
            if starred.contains(buddy.id) {
                first.append(buddy)
            } else {
                rest.append(buddy)
            }
        }
        return first + rest
    }

    public func resetToDefaults() {
        kokoroVoiceId = Self.defaultKokoroVoiceId
        kokoroSpeed = Self.defaultKokoroSpeed
        autoReadReplies = Self.defaultAutoReadReplies
        parakeetModelVersion = Self.defaultParakeetModelVersion
        voiceWaveformStyle = Self.defaultVoiceWaveformStyle
        useOnDeviceSTT = Self.defaultUseOnDeviceSTT
        colorScheme = Self.defaultColorScheme
        hapticsEnabled = Self.defaultHapticsEnabled
        paletteKey = Self.defaultPaletteKey
    }
}
