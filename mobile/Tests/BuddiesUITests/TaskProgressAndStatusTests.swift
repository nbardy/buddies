import BuddiesUI
import BuddiesWire
import Testing

@Suite("TaskProgress & TaskStatus Display")
struct TaskProgressAndStatusTests {
    @Test("TaskProgress matches web projectProgress rules and accessibility text")
    func progressCalculationAndAccessibility() {
        let none = TaskProgress.compute(statuses: [])
        #expect(none == .none)
        #expect(none.accessibilityText == "No todos yet")

        let noActive = TaskProgress.compute(statuses: [.cancelled, .cancelled])
        #expect(noActive == .noActive)
        #expect(noActive.accessibilityText == "No active todos")

        // Cancelled is excluded; only done counts toward %; review/open/unknown remain unfinished.
        let counted = TaskProgress.compute(
            statuses: [.done, .done, .inProgress, .blocked, .review, .open, .cancelled, .unknown("triaging")]
        )
        #expect(counted == .counted(done: 2, total: 7, percent: 29, inProgress: 1, blocked: 1))
        #expect(counted.accessibilityText == "2 of 7 todos done, 1 in progress, 1 blocked")

        let doneOnly = TaskProgress.compute(statuses: [.done, .open])
        #expect(doneOnly == .counted(done: 1, total: 2, percent: 50, inProgress: 0, blocked: 0))
        #expect(doneOnly.accessibilityText == "1 of 2 todos done")
    }

    @Test("TaskStatus display metadata and isOpen match web ui-contract")
    func statusDisplayMetadata() {
        #expect(TaskStatus.open.display == TaskStatusDisplay(glyph: "○", label: "Open", tone: .idle, isOpen: true))
        #expect(TaskStatus.inProgress.display == TaskStatusDisplay(glyph: "◐", label: "In progress", tone: .active, isOpen: true))
        #expect(TaskStatus.review.display == TaskStatusDisplay(glyph: "◑", label: "In review", tone: .active, isOpen: true))
        #expect(TaskStatus.blocked.display == TaskStatusDisplay(glyph: "■", label: "Blocked", tone: .blocked, isOpen: true))
        #expect(TaskStatus.done.display == TaskStatusDisplay(glyph: "✓", label: "Done", tone: .done, isOpen: false))
        #expect(TaskStatus.cancelled.display == TaskStatusDisplay(glyph: "✕", label: "Cancelled", tone: .idle, isOpen: false))

        let unknown = TaskStatus.unknown("waiting_owner")
        #expect(unknown.isOpen == true)
        #expect(unknown.display.label == "Waiting Owner")
        #expect(unknown.display.glyph == "?")
    }
}
