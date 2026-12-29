import BuddiesCore
import BuddiesVoice
import SwiftUI

extension View {
    /// Provides `openDestination` for every post below this view and presents what it opens.
    /// A conversation opens natively. A Buddy, a Task or a file opens on its web page until it
    /// has a native screen; change that here, in one place.
    public func presentsBuddiesDestinations(
        workspaceId: String,
        connection: AppConnectionStore,
        voice: VoiceCoordinator
    ) -> some View {
        modifier(BuddiesDestinationPresenter(workspaceId: workspaceId, connection: connection, voice: voice))
    }
}

private struct PresentedDestination: Identifiable {
    let id = UUID()
    let destination: BuddiesDestination
}

private struct BuddiesDestinationPresenter: ViewModifier {
    @Environment(\.buddiesTheme) private var theme
    let workspaceId: String
    let connection: AppConnectionStore
    let voice: VoiceCoordinator

    @State private var presented: PresentedDestination?

    func body(content: Content) -> some View {
        let presenting = $presented
        content
            .environment(\.openDestination, OpenBuddiesDestination { destination in
                presenting.wrappedValue = PresentedDestination(destination: destination)
            })
            .sheet(item: $presented) { item in
                sheet(for: item.destination)
                    .environment(\.buddiesTheme, theme)
                    .preferredColorScheme(theme.colorScheme)
                    .tint(theme.primary)
            }
    }

    @ViewBuilder
    private func sheet(for destination: BuddiesDestination) -> some View {
        switch destination {
        case .conversation(let id):
            NavigationStack {
                ConversationDetailView(conversationId: id, connection: connection, voice: voice)
            }
        case .buddy(let id):
            web(title: connection.buddy(for: id)?.name ?? "Buddy", url: connection.authenticatedWebURL(forPath: "/buddies/\(Self.segment(id))"))
        case .task(let id):
            web(
                title: "Task",
                url: connection.authenticatedWebURL(
                    forPath: "/buddies/workspaces/\(Self.segment(workspaceId))/channels?task=\(Self.segment(id))"
                )
            )
        case .file(let path):
            web(title: (path as NSString).lastPathComponent, url: connection.mediaURL(for: path))
        }
    }

    @ViewBuilder
    private func web(title: String, url: URL?) -> some View {
        if let url {
            WebFallbackSheet(
                title: title,
                url: url,
                authToken: connection.activeProfile?.token,
                sessionCookie: connection.activeProfile?.cookieHeader
            )
        } else {
            // No active server profile: say so instead of opening a blank sheet.
            InlineErrorCard(message: "Not connected to a server, so \(title) can't be opened.")
                .padding()
        }
    }

    private static func segment(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(["/", "?", "&", "="])) ?? value
    }
}
