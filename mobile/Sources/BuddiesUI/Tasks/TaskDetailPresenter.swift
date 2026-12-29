import BuddiesCore
import BuddiesVoice
import SwiftUI

/// The sheet a `.task(id:)` destination opens (`BuddiesDestinationPresenter`): the Task, with
/// parent and subtask hops pushed onto its own stack. Any other destination tapped inside it
/// goes to the outer handler.
struct TaskDestinationSheet: View {
    @Environment(\.openDestination) private var outerOpenDestination
    let taskId: String
    let connection: AppConnectionStore
    let voice: VoiceCoordinator

    @State private var navigationPath: [String] = []

    var body: some View {
        let outer = outerOpenDestination
        let path = $navigationPath
        NavigationStack(path: $navigationPath) {
            TaskDetailView(taskId: taskId, connection: connection, voice: voice)
                .toolbar { SheetDoneButton() }
                .navigationDestination(for: String.self) { nextTaskId in
                    TaskDetailView(taskId: nextTaskId, connection: connection, voice: voice)
                }
        }
        .environment(\.openDestination, OpenBuddiesDestination { destination in
            if case .task(let id) = destination {
                path.wrappedValue.append(id)
            } else {
                outer(destination)
            }
        })
    }
}
