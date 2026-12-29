import BuddiesCore
import BuddiesVoice
import SwiftUI

extension View {
    /// Provides `openDestination` for every post below this view and presents what it opens.
    /// A conversation and a Task open natively. A Buddy or a file opens on its web page until it
    /// has a native screen; change that here, in one place.
    public func presentsBuddiesDestinations(
        connection: AppConnectionStore,
        voice: VoiceCoordinator
    ) -> some View {
        modifier(BuddiesDestinationPresenter(connection: connection, voice: voice))
    }
}

private struct PresentedDestination: Identifiable {
    let id = UUID()
    let destination: BuddiesDestination
}

private struct BuddiesDestinationPresenter: ViewModifier {
    @Environment(\.buddiesTheme) private var theme
    let connection: AppConnectionStore
    let voice: VoiceCoordinator

    @State private var presented: PresentedDestination?

    func body(content: Content) -> some View {
        let presenting = $presented
        // The environment goes outside the sheet so a link inside an open sheet (a Buddy in a
        // Task's discussion) reaches this handler too; it replaces the sheet.
        content
            .sheet(item: $presented) { item in
                sheet(for: item.destination)
                    .environment(\.buddiesTheme, theme)
                    .preferredColorScheme(theme.colorScheme)
                    .tint(theme.primary)
            }
            .environment(\.openDestination, OpenBuddiesDestination { destination in
                presenting.wrappedValue = PresentedDestination(destination: destination)
            })
    }

    @ViewBuilder
    private func sheet(for destination: BuddiesDestination) -> some View {
        switch destination {
        case .conversation(let id):
            NavigationStack {
                ConversationDetailView(conversationId: id, connection: connection, voice: voice)
                    .toolbar { SheetDoneButton() }
            }
        case .buddy(let id):
            web(title: connection.buddy(for: id)?.name ?? "Buddy", url: connection.authenticatedWebURL(forPath: "/buddies/\(Self.segment(id))"))
        case .task(let id):
            TaskDestinationSheet(taskId: id, connection: connection, voice: voice)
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

/// The close button every destination sheet carries; a swipe is not the only way out.
struct SheetDoneButton: ToolbarContent {
    @Environment(\.dismiss) private var dismiss

    var body: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button("Done") { dismiss() }
        }
    }
}
