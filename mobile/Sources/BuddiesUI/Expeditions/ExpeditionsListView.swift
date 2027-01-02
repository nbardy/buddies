import BuddiesCore
import BuddiesWire
import SwiftUI

/// Scope selector for the flat-density Expeditions list.
public enum ExpeditionScope: String, CaseIterable, Hashable, Sendable, Identifiable {
    case running
    case thisProject
    case all

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .running: "Running"
        case .thisProject: "This Project"
        case .all: "All"
        }
    }
}

/// Shared color, label, and rail styling helpers for flat-density Expedition rows and headers.
enum ExpeditionStyle {
    static func label(for state: ExpeditionState) -> String {
        switch state {
        case .proposed: "Needs approval"
        case .declined: "Declined"
        case .running: "Running"
        case .waiting: "Needs input"
        case .paused: "Paused"
        case .held: "Held"
        case .done: "Done"
        case .stopped: "Stopped"
        case .unknown: "Unknown"
        }
    }

    static func railColor(for state: ExpeditionState, theme: ResolvedTheme) -> Color {
        switch state {
        case .running:
            return theme.success
        case .waiting, .proposed:
            return theme.queue
        case .paused, .held, .unknown:
            return theme.warning
        case .done, .declined:
            return theme.textMuted
        case .stopped:
            return theme.danger
        }
    }

    static func textColor(for state: ExpeditionState, theme: ResolvedTheme) -> Color {
        switch state {
        case .running:
            return theme.success
        case .waiting, .proposed:
            return theme.queueBright
        case .paused, .held, .unknown:
            return theme.warningBright
        case .done, .declined:
            return theme.textMuted
        case .stopped:
            return theme.danger
        }
    }

    static func stepRailColor(for stepState: String, theme: ResolvedTheme) -> Color {
        switch stepState {
        case "running":
            return theme.success
        case "passed":
            return theme.success.opacity(0.65)
        case "failed", "errored":
            return theme.danger
        case "queued":
            return theme.borderEmphasis
        default:
            return theme.textMuted
        }
    }

    static func stepTextColor(for stepState: String, theme: ResolvedTheme) -> Color {
        switch stepState {
        case "running":
            return theme.success
        case "passed":
            return theme.textSecondary
        case "failed", "errored":
            return theme.danger
        case "queued":
            return theme.textMuted
        default:
            return theme.textSecondary
        }
    }

    /// One glyph per state: play, pause, check, stop, and a flag when the run needs the owner.
    static func glyph(for state: ExpeditionState) -> String {
        switch state {
        case .running: "play.fill"
        case .waiting, .proposed: "flag.fill"
        case .paused, .held: "pause.fill"
        case .done: "checkmark"
        case .stopped: "stop.fill"
        case .declined: "xmark"
        case .unknown: "questionmark"
        }
    }
}

/// The run's status line on every expedition card (list row, in-thread evidence card): glyph,
/// state word, a thin bar and "3 of 8" steps settled; the web's `ExpeditionProgress`. Owner,
/// 2027-01-02: cards did not say whether a run was running, waiting for approval or done.
struct ExpeditionProgressLine: View {
    @Environment(\.buddiesTheme) private var theme

    let state: ExpeditionState
    let steps: [ExpeditionStep]

    var body: some View {
        let color = ExpeditionStyle.textColor(for: state, theme: theme)
        let progress = ExpeditionsStore.stepProgress(for: steps)
        HStack(spacing: 6) {
            Image(systemName: ExpeditionStyle.glyph(for: state))
                .font(.caption2.weight(.bold))
                .foregroundStyle(color)
            Text(ExpeditionStyle.label(for: state))
                .fontWeight(.semibold)
                .foregroundStyle(color)
            if progress.total > 0 {
                ProgressView(value: Double(progress.completed), total: Double(progress.total))
                    .progressViewStyle(.linear)
                    .tint(color)
                    .frame(width: 40)
                Text("\(progress.completed) of \(progress.total)")
                    .monospacedDigit()
                    .foregroundStyle(theme.textSecondary)
                if progress.failed > 0 {
                    Text("\(progress.failed) failed")
                        .foregroundStyle(theme.danger)
                }
            }
        }
        .lineLimit(1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText(progress))
    }

    private func accessibilityText(_ progress: (completed: Int, running: Int, failed: Int, total: Int)) -> String {
        let label = ExpeditionStyle.label(for: state)
        guard progress.total > 0 else { return label }
        return "\(label), \(progress.completed) of \(progress.total) steps done, \(progress.total - progress.completed) remaining"
    }
}

/// Flat-density Expeditions list matching the Threads inbox aesthetic:
/// full-bleed rows, `0.5pt` hairline dividers, and a `3pt` flush-left status rail.
public struct ExpeditionsListView: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.scenePhase) private var scenePhase

    private let connection: AppConnectionStore
    @State private var scope: ExpeditionScope

    public init(connection: AppConnectionStore, initialScope: ExpeditionScope = .running) {
        self.connection = connection
        _scope = State(initialValue: initialScope)
    }

    private var store: ExpeditionsStore {
        connection.expeditionsStore
    }

    private var activeWorkspaceId: String {
        connection.selectedWorkspace?.id ?? ""
    }

    private var visibleRows: [ExpeditionRow] {
        switch scope {
        case .running:
            return store.runningExpeditions
        case .thisProject:
            guard !activeWorkspaceId.isEmpty else { return [] }
            return store.expeditions(for: activeWorkspaceId, workspaces: connection.workspaces)
        case .all:
            return store.allExpeditions
        }
    }

    private var showProjectBadge: Bool {
        scope != .thisProject
    }

    public var body: some View {
        let rows = visibleRows

        VStack(spacing: 0) {
            scopeBar
            hairlineDivider

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if let error = store.lastError {
                        Button {
                            Task { await refresh() }
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "exclamationmark.triangle")
                                    .foregroundStyle(theme.warning)
                                Text("Couldn't refresh expeditions: \(error). Tap to retry.")
                                    .font(.footnote)
                                    .foregroundStyle(theme.warning)
                                    .multilineTextAlignment(.leading)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .frame(minHeight: 44)
                        }
                        .buttonStyle(.plain)
                        .overlay(alignment: .bottom) { hairlineDivider }
                    }

                    if rows.isEmpty && (store.isLoading || connection.isConnecting) {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 40)
                    } else if rows.isEmpty && store.lastError == nil {
                        emptyState
                            .padding(.vertical, 36)
                    } else {
                        ForEach(rows) { row in
                            ExpeditionListRow(
                                row: row,
                                projectLabel: showProjectBadge
                                    ? ExpeditionsStore.projectLabel(for: row, workspaces: connection.workspaces)
                                    : nil
                            )
                        }
                    }
                }
            }
            .refreshable {
                await refresh()
            }
        }
        .frame(maxWidth: 760)
        .frame(maxWidth: .infinity)
        .buddiesPane(.center)
        .navigationTitle("Expeditions")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task {
            await refresh()
        }
        .onChange(of: connection.connectionState) { _, state in
            if state == .connected && scenePhase == .active {
                Task { await refresh() }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                Task { await refresh() }
            }
        }
    }

    private var scopeBar: some View {
        HStack(spacing: 0) {
            ForEach(ExpeditionScope.allCases) { item in
                let isSelected = scope == item
                let count = countForScope(item)
                Button {
                    scope = item
                } label: {
                    VStack(spacing: 0) {
                        HStack(spacing: 5) {
                            Text(item.title)
                                .font(.subheadline.weight(isSelected ? .semibold : .regular))
                                .foregroundStyle(isSelected ? theme.textBright : theme.textSecondary)
                                .lineLimit(1)
                            if count > 0 {
                                Text("\(count)")
                                    .font(.caption2.weight(.semibold))
                                    .monospacedDigit()
                                    .foregroundStyle(isSelected ? theme.primaryBright : theme.textMuted)
                            }
                        }
                        .padding(.horizontal, 8)
                        .frame(maxWidth: .infinity, minHeight: 42)

                        Rectangle()
                            .fill(isSelected ? theme.primary : Color.clear)
                            .frame(height: 2)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(.horizontal, 4)
    }

    private var emptyState: some View {
        let (title, message): (String, String) = switch scope {
        case .running:
            ("No running expeditions", "Active runs and runs waiting on your input will appear here.")
        case .thisProject:
            ("No expeditions in this project", "Proposed or completed expeditions for this workspace will appear here.")
        case .all:
            ("No expeditions yet", "When a Buddy proposes a plan or you start one, it will appear here.")
        }
        return EmptyStateView(
            icon: "flag.2.crossed",
            title: title,
            message: message
        )
    }

    private var hairlineDivider: some View {
        Rectangle()
            .fill(theme.borderSubtle)
            .frame(height: 0.5)
    }

    private func countForScope(_ item: ExpeditionScope) -> Int {
        switch item {
        case .running:
            return store.runningExpeditions.count
        case .thisProject:
            guard !activeWorkspaceId.isEmpty else { return 0 }
            return store.expeditions(for: activeWorkspaceId, workspaces: connection.workspaces).count
        case .all:
            return store.allExpeditions.count
        }
    }

    private func refresh() async {
        await store.refreshAll(workspaces: connection.workspaces)
    }
}

private struct ExpeditionListRow: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.dynamicTypeSize) private var typeSize

    let row: ExpeditionRow
    let projectLabel: String?

    private var largeText: Bool {
        typeSize.isAccessibilitySize
    }

    var body: some View {
        let state = row.displayState
        let needsAttention = ExpeditionsStore.needsAttention(row)
        let isSettled = ExpeditionsStore.isSettled(row)
        let railColor = ExpeditionStyle.railColor(for: state, theme: theme)
        let activityDate = row.updatedDate ?? (row.at > 0 ? row.atDate : nil)

        NavigationLink(value: AppRoute.expedition(id: row.id)) {
            VStack(alignment: .leading, spacing: 4) {
                Text(row.goal)
                    .font(.callout.weight(needsAttention ? .bold : (isSettled ? .regular : .semibold)))
                    .foregroundStyle(isSettled ? theme.textSecondary : theme.textBright)
                    .lineLimit(largeText ? nil : 2)
                    .fixedSize(horizontal: false, vertical: true)

                let metaLayout = largeText
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
                    : AnyLayout(HStackLayout(spacing: 8))

                metaLayout {
                    HStack(spacing: 5) {
                        // The status line keeps its width; the project label truncates first.
                        ExpeditionProgressLine(state: state, steps: row.steps)
                            .layoutPriority(1)

                        if let projectLabel {
                            Text("·")
                                .foregroundStyle(theme.textMuted)
                            Text(projectLabel)
                                .foregroundStyle(theme.primaryBright)
                                .lineLimit(largeText ? nil : 1)
                        }
                    }

                    if !largeText {
                        Spacer(minLength: 0)
                    }

                    HStack(spacing: 8) {
                        if row.chat != nil {
                            Image(systemName: "bubble.left")
                                .font(.caption2)
                                .foregroundStyle(theme.primaryBright)
                                .accessibilityLabel("Has chat thread")
                        }
                        if let budgetUsd = row.budget.usd, budgetUsd > 0 {
                            Text("\(ExpeditionsStore.formatUSD(row.spend))/\(ExpeditionsStore.formatUSD(budgetUsd))")
                        } else if row.spend > 0 {
                            Text(ExpeditionsStore.formatUSD(row.spend))
                        }
                        if let activityDate {
                            RelativeTimestampText(date: activityDate, style: .compact)
                        }
                    }
                    .monospacedDigit()
                    .foregroundStyle(theme.textSecondary)
                }
                .font(.footnote)

                if let question = row.questions.first, state == .waiting {
                    Text(question.question)
                        .font(.footnote)
                        .foregroundStyle(theme.textSecondary)
                        .lineLimit(largeText ? nil : 1)
                } else if let reason = row.reason, !reason.isEmpty {
                    Text(reason)
                        .font(.footnote)
                        .foregroundStyle(theme.textMuted)
                        .lineLimit(largeText ? nil : 1)
                }
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .padding(.leading, 14)
            .padding(.trailing, 12)
            .padding(.vertical, 10)
            .background(needsAttention ? theme.queue.opacity(0.045) : Color.clear)
            .overlay(alignment: .leading) {
                Rectangle()
                    .fill(railColor)
                    .frame(width: 3)
            }
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(theme.borderSubtle)
                    .frame(height: 0.5)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens expedition details")
    }
}
