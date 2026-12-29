import BuddiesWire
import SwiftUI

/// Visual tone for a Buddy task status, matching `TASK_STATUS` in `client/src/components/buddies/ui-contract.ts`.
public enum TaskStatusTone: Sendable, Equatable {
    case idle
    case active
    case blocked
    case done
}

/// Display metadata for a `TaskStatus` across chips, lists, and detail headers.
public struct TaskStatusDisplay: Sendable, Equatable {
    public let glyph: String
    public let label: String
    public let tone: TaskStatusTone
    public let isOpen: Bool

    public init(glyph: String, label: String, tone: TaskStatusTone, isOpen: Bool) {
        self.glyph = glyph
        self.label = label
        self.tone = tone
        self.isOpen = isOpen
    }
}

extension TaskStatus {
    /// All known server statuses in web UI order.
    public static let allKnown: [TaskStatus] = [
        .open,
        .inProgress,
        .review,
        .blocked,
        .done,
        .cancelled,
    ]

    /// Matches `isTaskOpen` in `client/src/components/buddies/ui-contract.ts`.
    public var isOpen: Bool {
        switch self {
        case .done, .cancelled:
            return false
        case .open, .inProgress, .review, .blocked, .unknown:
            return true
        }
    }

    /// Matches `TASK_STATUS` in `client/src/components/buddies/ui-contract.ts`.
    public var display: TaskStatusDisplay {
        switch self {
        case .open:
            return TaskStatusDisplay(glyph: "○", label: "Open", tone: .idle, isOpen: true)
        case .inProgress:
            return TaskStatusDisplay(glyph: "◐", label: "In progress", tone: .active, isOpen: true)
        case .review:
            return TaskStatusDisplay(glyph: "◑", label: "In review", tone: .active, isOpen: true)
        case .blocked:
            return TaskStatusDisplay(glyph: "■", label: "Blocked", tone: .blocked, isOpen: true)
        case .done:
            return TaskStatusDisplay(glyph: "✓", label: "Done", tone: .done, isOpen: false)
        case .cancelled:
            return TaskStatusDisplay(glyph: "✕", label: "Cancelled", tone: .idle, isOpen: false)
        case .unknown(let raw):
            let formatted = raw
                .replacingOccurrences(of: "_", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return TaskStatusDisplay(
                glyph: "?",
                label: formatted.isEmpty ? "Unknown" : formatted.capitalized,
                tone: .idle,
                isOpen: true
            )
        }
    }
}

extension RunStatus {
    /// Matches `RUN_STATUS_LABEL` in `client/src/components/buddies/BuddyRunList.tsx`.
    public var displayLabel: String {
        switch self {
        case .queued: return "Queued"
        case .running: return "Running"
        case .cancelRequested: return "Cancelling"
        case .complete: return "Complete"
        case .failed: return "Failed"
        case .cancelled: return "Cancelled"
        case .unknown(let raw): return raw.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    /// Matches `CANCELLABLE` in `client/src/components/buddies/BuddyRunList.tsx`.
    public var isCancellable: Bool {
        switch self {
        case .queued, .running: return true
        default: return false
        }
    }
}

extension RunInput {
    /// Matches `RUN_INPUT_LABEL` in `client/src/components/buddies/BuddyRunList.tsx`.
    public var displayLabel: String {
        switch self {
        case .chat: return "Chat turn"
        case .post: return "Answering a post"
        case .deliver: return "New posts in a thread"
        case .message: return "A message on a request"
        case .unknown(let raw): return raw.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }
}

/// Compact pill badge displaying a task's glyph, status label, and semantic tone.
public struct TaskStatusBadge: View {
    @Environment(\.buddiesTheme) private var theme
    public let status: TaskStatus

    public init(status: TaskStatus) {
        self.status = status
    }

    private var tint: Color {
        switch status.display.tone {
        case .idle: theme.textSecondary
        case .active: theme.primary
        case .blocked: theme.warning
        case .done: theme.success
        }
    }

    public var body: some View {
        let info = status.display
        HStack(spacing: 4) {
            Text(info.glyph)
                .accessibilityHidden(true)
            Text(info.label)
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(tint)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(tint.opacity(theme.isLight ? 0.14 : 0.18), in: Capsule())
        .overlay {
            Capsule()
                .strokeBorder(tint.opacity(theme.isLight ? 0.28 : 0.32), lineWidth: 1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Status: \(info.label)")
    }
}
