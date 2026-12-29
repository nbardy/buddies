import BuddiesCore
import BuddiesVoice
import SwiftUI

private struct PresentedTaskSheet: Identifiable, Hashable {
    let id: String
}

private struct TaskDetailPresenterModifier: ViewModifier {
    @Environment(\.openDestination) private var outerOpenDestination
    let connection: AppConnectionStore
    let voice: VoiceCoordinator?
    let tasksStore: TasksStore?

    @State private var presentedTask: PresentedTaskSheet?
    @State private var navigationPath: [String] = []

    func body(content: Content) -> some View {
        content
            .environment(
                \.openDestination,
                OpenBuddiesDestination { destination in
                    if case .task(let id) = destination {
                        navigationPath = []
                        presentedTask = PresentedTaskSheet(id: id)
                    } else {
                        outerOpenDestination(destination)
                    }
                }
            )
            .sheet(item: $presentedTask) { root in
                NavigationStack(path: $navigationPath) {
                    TaskDetailView(
                        taskId: root.id,
                        connection: connection,
                        voice: voice,
                        tasksStore: tasksStore
                    )
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") {
                                presentedTask = nil
                            }
                        }
                    }
                    .navigationDestination(for: String.self) { nextTaskId in
                        TaskDetailView(
                            taskId: nextTaskId,
                            connection: connection,
                            voice: voice,
                            tasksStore: tasksStore
                        )
                    }
                }
                .environment(
                    \.openDestination,
                    OpenBuddiesDestination { destination in
                        if case .task(let id) = destination {
                            navigationPath.append(id)
                        } else {
                            outerOpenDestination(destination)
                        }
                    }
                )
            }
    }
}

extension View {
    /// Intercepts `\.openDestination` calls for `.task(id:)` and presents `TaskDetailView`
    /// in a sheet with push navigation for parent/subtask hops. All other destinations pass
    /// through unchanged to the outer `\.openDestination` handler.
    public func taskDetailPresenter(
        connection: AppConnectionStore,
        voice: VoiceCoordinator? = nil,
        tasksStore: TasksStore? = nil
    ) -> some View {
        modifier(
            TaskDetailPresenterModifier(
                connection: connection,
                voice: voice,
                tasksStore: tasksStore
            )
        )
    }
}
