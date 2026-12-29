import BuddiesCore
import BuddiesVoice
import BuddiesWire
import SwiftUI

/// Background workers screen showing session workers, active/queued counts,
/// diagnostics, and direct links to worker conversations via `openDestination`.
public struct BuddyWorkersView: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.openDestination) private var openDestination

    public let buddyId: String
    private let connection: AppConnectionStore
    private let voice: VoiceCoordinator

    @State private var store: BuddyDetailStore

    public init(
        buddyId: String,
        connection: AppConnectionStore,
        voice: VoiceCoordinator
    ) {
        self.buddyId = buddyId
        self.connection = connection
        self.voice = voice
        _store = State(initialValue: BuddyDetailStore(buddyId: buddyId))
    }

    private var buddyConversations: [ConversationRow] {
        connection.conversationsStore.rows
            .filter { row in
                guard case .buddy(let id, _, _) = row.kind else { return false }
                return id == buddyId
            }
            .sorted { $0.activityAt > $1.activityAt }
    }

    private var runningCount: Int {
        let convRunning = buddyConversations.filter { $0.run == .running || $0.run == .streaming }.count
        let workerRunning = store.workers.filter { $0.status == .running }.count
        return convRunning + workerRunning
    }

    private var queuedCount: Int {
        let convQueued = buddyConversations.filter { $0.run == .queued }.count
        let workerQueued = store.workers.filter { $0.status == .queued }.count
        return convQueued + workerQueued
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.md) {
                summaryHeader

                if let error = store.errorMessage {
                    InlineErrorCard(message: error) {
                        Task { await refresh() }
                    }
                }

                if store.isLoadingWorkers && store.workers.isEmpty && buddyConversations.isEmpty {
                    ProgressView("Loading background workers…")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, BuddiesTheme.Spacing.xl)
                } else {
                    sessionWorkersSection
                    backgroundConversationsSection
                }
            }
            .padding(BuddiesTheme.Spacing.md)
        }
        .background(theme.paneCenter)
        .navigationTitle("Workers")
        .refreshable { await refresh() }
        .task(id: buddyId) {
            store.attach(httpClient: connection.httpClient)
            await refresh()
        }
    }

    private func refresh() async {
        store.attach(httpClient: connection.httpClient)
        async let detailLoad: Void = store.loadAll(force: true)
        async let workerLoad: Void = store.loadWorkers()
        _ = await (detailLoad, workerLoad)
    }

    private var summaryHeader: some View {
        VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.xs) {
            Text("Background workers")
                .font(BuddiesTheme.headlineFont)
                .foregroundStyle(theme.textBright)
            Text("Background conversations and spawned session workers. No recent output alone does not mean a worker has stalled.")
                .font(.caption)
                .foregroundStyle(theme.textSecondary)

            HStack(spacing: BuddiesTheme.Spacing.sm) {
                statPill(label: "Running", count: runningCount, tint: theme.success)
                statPill(label: "Queued", count: queuedCount, tint: theme.warning)
                statPill(label: "Workers", count: store.workers.count, tint: theme.primary)
                statPill(label: "Chats", count: buddyConversations.count, tint: theme.textSecondary)
            }
            .padding(.top, 4)
        }
        .padding(BuddiesTheme.Spacing.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.elevSurface1, in: RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous)
                .strokeBorder(theme.borderSubtle, lineWidth: 1)
        }
    }

    private func statPill(label: String, count: Int, tint: Color) -> some View {
        HStack(spacing: 4) {
            Text("\(count)")
                .font(.caption.monospacedDigit().weight(.bold))
            Text(label)
                .font(.caption2)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(tint.opacity(theme.isLight ? 0.12 : 0.18), in: Capsule())
    }

    private var sessionWorkersSection: some View {
        VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.sm) {
            Text("Session workers")
                .font(BuddiesTheme.sectionLabelFont)
                .textCase(.uppercase)
                .foregroundStyle(theme.textMuted)

            if store.workers.isEmpty {
                EmptyStateView(
                    icon: "cpu",
                    title: "No session workers",
                    message: "Spawned child workers from recent runs will appear here."
                )
            } else {
                ForEach(store.workers) { worker in
                    workerCard(worker)
                }
            }
        }
    }

    private func workerCard(_ worker: BuddyWorkerSummary) -> some View {
        VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.xs) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(worker.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(theme.textBright)
                    if let purpose = worker.purpose, !purpose.isEmpty {
                        Text(purpose)
                            .font(.caption)
                            .foregroundStyle(theme.textSecondary)
                            .lineLimit(3)
                    }
                }
                Spacer(minLength: BuddiesTheme.Spacing.sm)
                Text(worker.status.displayLabel)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(statusColor(worker.status))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(statusColor(worker.status).opacity(0.16), in: Capsule())
            }

            if let error = worker.error, !error.isEmpty {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(theme.danger)
            }

            HStack {
                if let provider = worker.provider, !provider.isEmpty {
                    Text(provider)
                        .font(.caption2)
                        .foregroundStyle(theme.textMuted)
                }
                if let parent = worker.parentRunId {
                    Text("Parent \(parent.prefix(8))")
                        .font(.caption2.monospaced())
                        .foregroundStyle(theme.textMuted)
                }
                Spacer()
                if let conversationId = worker.conversationId, !conversationId.isEmpty {
                    Button {
                        openDestination(.conversation(id: conversationId))
                    } label: {
                        Label("Open conversation", systemImage: "arrow.up.right.square")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }
        }
        .padding(BuddiesTheme.Spacing.md)
        .background(theme.elevSurface1, in: RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous)
                .strokeBorder(theme.borderSubtle, lineWidth: 1)
        }
    }

    private var backgroundConversationsSection: some View {
        VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.sm) {
            Text("Background conversations")
                .font(BuddiesTheme.sectionLabelFont)
                .textCase(.uppercase)
                .foregroundStyle(theme.textMuted)

            if buddyConversations.isEmpty {
                Text("No conversations loaded for this Buddy.")
                    .font(.caption)
                    .foregroundStyle(theme.textMuted)
            } else {
                ForEach(buddyConversations) { row in
                    Button {
                        openDestination(.conversation(id: row.id))
                    } label: {
                        HStack(alignment: .center, spacing: BuddiesTheme.Spacing.sm) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(row.label.isEmpty ? "Conversation" : row.label)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(theme.textBright)
                                    .lineLimit(1)
                                HStack(spacing: 6) {
                                    Text(row.provider)
                                    Text("·")
                                    Text("\(row.messageCount) msgs")
                                    Text("·")
                                    RelativeTimestampText(epochMillis: row.activityAt, style: .compact)
                                }
                                .font(.caption2)
                                .foregroundStyle(theme.textMuted)
                            }
                            Spacer()
                            runStateBadge(row.run)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(theme.textMuted)
                        }
                        .padding(BuddiesTheme.Spacing.md)
                        .background(theme.elevSurface1, in: RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous)
                                .strokeBorder(theme.borderSubtle, lineWidth: 1)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func runStateBadge(_ state: RunState) -> some View {
        let color: Color = switch state {
        case .running, .streaming: theme.success
        case .queued: theme.warning
        case .idle: theme.textMuted
        }
        return Text(state.rawValue.capitalized)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(color.opacity(0.16), in: Capsule())
    }

    private func statusColor(_ status: RunStatus) -> Color {
        switch status {
        case .running: theme.success
        case .queued, .cancelRequested: theme.warning
        case .failed: theme.danger
        case .complete: theme.primary
        case .cancelled, .unknown: theme.textMuted
        }
    }
}
