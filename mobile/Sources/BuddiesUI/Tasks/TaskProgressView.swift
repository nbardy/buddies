import BuddiesWire
import SwiftUI

/// Subtask checklist progress matching `projectProgress` in `client/src/components/buddies/home-view.ts`.
///
/// Rules:
/// - Only `done` counts toward percentage.
/// - `cancelled` is excluded from the denominator.
/// - `review`, `blocked`, `in_progress`, `open`, and unknown statuses are unfinished.
/// - No children → `.none`; all cancelled → `.noActive` (never a made-up 0%).
public enum TaskProgress: Sendable, Equatable {
    case none
    case noActive
    case counted(done: Int, total: Int, percent: Int, inProgress: Int, blocked: Int)

    public static func compute(from children: [BuddyTask]) -> TaskProgress {
        compute(statuses: children.map(\.status))
    }

    public static func compute(from children: [TaskSummary]) -> TaskProgress {
        compute(statuses: children.map(\.status))
    }

    public static func compute(statuses: [TaskStatus]) -> TaskProgress {
        guard !statuses.isEmpty else { return .none }
        let active = statuses.filter { $0 != .cancelled }
        guard !active.isEmpty else { return .noActive }

        let done = active.count { $0 == .done }
        let inProgress = active.count { $0 == .inProgress }
        let blocked = active.count { $0 == .blocked }
        let percent = Int((Double(done) / Double(active.count) * 100.0).rounded())
        return .counted(
            done: done,
            total: active.count,
            percent: percent,
            inProgress: inProgress,
            blocked: blocked
        )
    }

    /// Spoken summary matching `aria-valuetext` in `client/src/components/buddies/TaskProgress.tsx`.
    public var accessibilityText: String {
        switch self {
        case .none:
            return "No todos yet"
        case .noActive:
            return "No active todos"
        case let .counted(done, total, _, inProgress, blocked):
            var parts = ["\(done) of \(total) todos done"]
            if inProgress > 0 {
                parts.append("\(inProgress) in progress")
            }
            if blocked > 0 {
                parts.append("\(blocked) blocked")
            }
            return parts.joined(separator: ", ")
        }
    }
}

/// Segmented horizontal progress bar for task subtasks matching `client/src/components/buddies/TaskProgress.tsx`.
public struct TaskProgressView: View {
    @Environment(\.buddiesTheme) private var theme
    public let progress: TaskProgress

    public init(progress: TaskProgress) {
        self.progress = progress
    }

    public var body: some View {
        switch progress {
        case .none:
            emptyBar(label: "No todos yet")
        case .noActive:
            emptyBar(label: "No active todos")
        case let .counted(done, total, percent, inProgress, blocked):
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 4) {
                    Text("\(done) of \(total)")
                        .fontWeight(.semibold)
                        .foregroundStyle(theme.textEmphasis)
                    Text("· \(percent)%")
                        .foregroundStyle(theme.textSecondary)
                }
                .font(BuddiesTheme.captionFont)
                .monospacedDigit()

                GeometryReader { proxy in
                    let width = max(0, proxy.size.width)
                    let denominator = max(1, total)
                    let doneWidth = width * CGFloat(done) / CGFloat(denominator)
                    let activeWidth = width * CGFloat(inProgress) / CGFloat(denominator)
                    let blockedWidth = width * CGFloat(blocked) / CGFloat(denominator)

                    HStack(spacing: 0) {
                        if done > 0 {
                            Rectangle()
                                .fill(theme.success)
                                .frame(width: doneWidth)
                        }
                        if inProgress > 0 {
                            Rectangle()
                                .fill(theme.primary.opacity(0.55))
                                .frame(width: activeWidth)
                        }
                        if blocked > 0 {
                            Rectangle()
                                .fill(theme.warning)
                                .frame(width: blockedWidth)
                        }
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(theme.textBright.opacity(0.10))
                    .clipShape(Capsule())
                }
                .frame(height: 6)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Todos done")
            .accessibilityValue(progress.accessibilityText)
        }
    }

    private func emptyBar(label: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(BuddiesTheme.captionFont)
                .foregroundStyle(theme.textMuted)

            DashedProgressLine(color: theme.borderEmphasis)
                .frame(height: 1)
                .accessibilityHidden(true)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct DashedProgressLine: View {
    let color: Color

    var body: some View {
        Canvas { context, size in
            var path = Path()
            path.move(to: CGPoint(x: 0, y: size.height / 2))
            path.addLine(to: CGPoint(x: size.width, y: size.height / 2))
            context.stroke(
                path,
                with: .color(color),
                style: StrokeStyle(lineWidth: 1, dash: [4, 4])
            )
        }
    }
}
