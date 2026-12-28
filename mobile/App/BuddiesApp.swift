import BuddiesCore
import BuddiesUI
import BuddiesVoice
import SwiftUI

@main
public struct BuddiesApp: App {
    @State private var connection = AppConnectionStore()
    @State private var preferences = PreferencesStore()
    @State private var voice = VoiceCoordinator()

    public init() {}

    public var body: some Scene {
        WindowGroup {
            RootTabView(
                connection: connection,
                preferences: preferences,
                voice: voice
            )
            .task {
                await connection.bootstrap()
            }
        }
    }
}
