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
        case .directMessages(let buddyId):
            NavigationStack {
                DirectMessageChainView(buddyId: buddyId, connection: connection, voice: voice)
                    .toolbar { SheetDoneButton() }
            }
        case .buddy(let id):
            NavigationStack {
                BuddyDetailView(buddyId: id, initialTab: nil, connection: connection, voice: voice)
                    .toolbar { SheetDoneButton() }
            }
        case .buddyTab(let id, let tab):
            NavigationStack {
                BuddyDetailView(buddyId: id, initialTab: tab, connection: connection, voice: voice)
                    .toolbar { SheetDoneButton() }
            }
        case .buddyWorkers(let id):
            NavigationStack {
                BuddyWorkersView(buddyId: id, connection: connection, voice: voice)
                    .toolbar { SheetDoneButton() }
            }
        case .buddyDirectory:
            NavigationStack {
                BuddyDirectoryView(connection: connection, voice: voice)
                    .toolbar { SheetDoneButton() }
            }
        case .workspaceActivity(let workspaceId):
            NavigationStack {
                WorkspaceActivityView(workspaceId: workspaceId, connection: connection, voice: voice)
                    .toolbar { SheetDoneButton() }
            }
        case .chats(let done):
            NavigationStack {
                ConversationsListView(showDone: done, connection: connection, voice: voice)
                    .toolbar { SheetDoneButton() }
            }
        case .expeditions:
            NavigationStack {
                ExpeditionsListView(connection: connection, initialScope: .running)
                    .toolbar { SheetDoneButton() }
            }
        case .expedition(let id):
            NavigationStack {
                ExpeditionDetailView(expeditionId: id, connection: connection)
                    .toolbar { SheetDoneButton() }
            }
        case .thread(let channelId, let rootId, let linkedPostId):
            NavigationStack {
                ThreadView(
                    channelId: channelId,
                    rootPostId: rootId,
                    workspaceId: resolvedWorkspaceId(forChannelId: channelId),
                    connection: connection,
                    voice: voice,
                    linkedPostId: linkedPostId
                )
                .toolbar { SheetDoneButton() }
            }
        case .task(let id):
            TaskDestinationSheet(taskId: id, connection: connection, voice: voice)
        case .file(let path):
            InAppFileViewerSheet(
                path: path,
                url: connection.mediaURL(for: path),
                authToken: connection.activeProfile?.token,
                sessionCookie: connection.activeProfile?.cookieHeader,
                connection: connection
            )
        }
    }

    private func resolvedWorkspaceId(forChannelId channelId: String) -> String {
        for ws in connection.workspaces {
            if connection.channelsStore.channels(for: ws.id).contains(where: { $0.id == channelId }) {
                return ws.id
            }
            if let thread = connection.channelsStore.followedThreads(for: ws.id).first(where: { $0.channel.id == channelId }),
               !thread.channel.workspaceId.isEmpty {
                return thread.channel.workspaceId
            }
        }
        return connection.selectedWorkspaceId ?? connection.workspaces.first?.id ?? ""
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
