import SwiftUI

/// A screen a tappable thing inside a post (a Task chip, an @mention, an author name, a
/// conversation tag, a file link) asks to open. Views deep in a feed read `openDestination` from
/// the environment; the screen hosting them provides it and presents the destination, so a row
/// never needs a store or a router passed down to it.
public enum BuddiesDestination: Sendable, Hashable {
    case task(id: String)
    case buddy(id: String)
    case conversation(id: String)
    /// A server-side absolute path from a post's markdown (`/api/files?path=` serves it).
    case file(path: String)
}

public struct OpenBuddiesDestination: Sendable {
    private let handler: @MainActor @Sendable (BuddiesDestination) -> Void

    public init(_ handler: @escaping @MainActor @Sendable (BuddiesDestination) -> Void) {
        self.handler = handler
    }

    @MainActor
    public func callAsFunction(_ destination: BuddiesDestination) {
        handler(destination)
    }
}

extension EnvironmentValues {
    /// Unset, a tap does nothing; every screen that shows posts must provide it.
    @Entry public var openDestination = OpenBuddiesDestination { _ in }
}
