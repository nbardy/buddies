import BuddiesCore
import BuddiesVoice
import BuddiesWire
import SwiftUI

/// Searchable directory of Buddies across all workspaces, with presence,
/// report/task counts, tap-to-open `.buddy(id:)`, and a "Create a new Buddy" action.
public struct BuddyDirectoryView: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.openDestination) private var openDestination

    private let connection: AppConnectionStore
    private let voice: VoiceCoordinator

    @State private var query: String = ""
    @State private var isCreatingBuilder = false
    @State private var builderError: String?

    public init(
        connection: AppConnectionStore,
        voice: VoiceCoordinator
    ) {
        self.connection = connection
        self.voice = voice
    }

    private struct DirectoryEntry: Identifiable {
        let id: String
        let buddy: Buddy
        let workspaceName: String
        let reportCount: Int
        let openTasks: Int
        let blockedTasks: Int
    }

    private var entries: [DirectoryEntry] {
        var reportCounts: [String: Int] = [:]
        var result: [DirectoryEntry] = []

        for ws in connection.workspaces {
            for b in ws.buddies where !b.isArchived && !connection.archivedBuddyIds.contains(b.id) {
                if let mgr = b.managerId {
                    reportCounts[mgr, default: 0] += 1
                }
            }
        }

        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        for ws in connection.workspaces {
            let taskMap = Dictionary(uniqueKeysWithValues: ws.taskCounts.map { ($0.buddyId, $0) })
            for b in ws.buddies where !b.isArchived && !connection.archivedBuddyIds.contains(b.id) {
                if !needle.isEmpty {
                    let haystack = "\(b.name) \(b.role) \(ws.name) \(b.slug)".lowercased()
                    if !haystack.contains(needle) { continue }
                }
                let counts = taskMap[b.id]
                result.append(
                    DirectoryEntry(
                        id: b.id,
                        buddy: b,
                        workspaceName: ws.name,
                        reportCount: reportCounts[b.id] ?? 0,
                        openTasks: counts?.open ?? 0,
                        blockedTasks: counts?.blocked ?? 0
                    )
                )
            }
        }
        return result.sorted { $0.buddy.name.localizedCaseInsensitiveCompare($1.buddy.name) == .orderedAscending }
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.md) {
                headerRow

                if let builderError {
                    InlineErrorCard(message: builderError)
                }

                createBuddyCard

                if entries.isEmpty {
                    EmptyStateView(
                        icon: "person.2.slash",
                        title: query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            ? "No Buddies yet"
                            : "No matches",
                        message: query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            ? "Create your first Buddy to start delegating work."
                            : "No Buddies match “\(query.trimmingCharacters(in: .whitespacesAndNewlines))”."
                    )
                } else {
                    LazyVStack(spacing: BuddiesTheme.Spacing.sm) {
                        ForEach(entries) { entry in
                            buddyCard(entry)
                        }
                    }
                }
            }
            .padding(BuddiesTheme.Spacing.md)
        }
        .background(theme.paneCenter)
        .navigationTitle("Buddies")
        .searchable(text: $query, prompt: "Search buddies…")
        .refreshable {
            await connection.refreshOverview()
        }
    }

    private var headerRow: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Workspace directory")
                    .font(BuddiesTheme.sectionLabelFont)
                    .textCase(.uppercase)
                    .foregroundStyle(theme.textMuted)
                Text("\(entries.count) \(entries.count == 1 ? "Buddy" : "Buddies")")
                    .font(.caption)
                    .foregroundStyle(theme.textSecondary)
            }
            Spacer()
        }
    }

    private var createBuddyCard: some View {
        Button {
            Task { await openBuilder() }
        } label: {
            HStack(spacing: BuddiesTheme.Spacing.md) {
                ZStack {
                    RoundedRectangle(cornerRadius: BuddiesTheme.Radius.sm, style: .continuous)
                        .fill(theme.primarySoft)
                        .frame(width: 44, height: 44)
                    if isCreatingBuilder {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "plus")
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(theme.primary)
                    }
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(isCreatingBuilder ? "Opening Builder…" : "Create a new Buddy")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(theme.textBright)
                    Text("Describe a role in chat and the Builder will shape the brief with you.")
                        .font(.caption)
                        .foregroundStyle(theme.textSecondary)
                        .lineLimit(2)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(theme.textMuted)
            }
            .padding(BuddiesTheme.Spacing.md)
            .background(theme.elevSurface1, in: RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous)
                    .strokeBorder(theme.primary.opacity(0.35), style: StrokeStyle(lineWidth: 1, dash: [5, 3]))
            }
        }
        .buttonStyle(.plain)
        .disabled(isCreatingBuilder)
    }

    private func buddyCard(_ entry: DirectoryEntry) -> some View {
        let isActive = entry.buddy.status == .active
        let statusTint = isActive ? theme.success : theme.textMuted
        let statusText = isActive ? "Active" : "Archived"

        return Button {
            openDestination(.buddy(id: entry.buddy.id))
        } label: {
            HStack(alignment: .top, spacing: BuddiesTheme.Spacing.md) {
                AvatarView(
                    id: entry.buddy.id,
                    name: entry.buddy.name,
                    size: 44,
                    shape: .squircle,
                    status: isActive ? .idle : nil,
                    useSigil: true
                )

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(entry.buddy.name)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(theme.textBright)
                        Text(statusText)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(statusTint)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(statusTint.opacity(0.14), in: Capsule())
                        Spacer(minLength: 4)
                    }

                    Text(entry.buddy.role)
                        .font(.caption)
                        .foregroundStyle(theme.textSecondary)
                        .lineLimit(2)

                    HStack(spacing: 8) {
                        Text(entry.workspaceName)
                            .lineLimit(1)
                        if entry.reportCount > 0 {
                            Text("· \(entry.reportCount) \(entry.reportCount == 1 ? "report" : "reports")")
                        }
                        Text("· \(entry.openTasks) open")
                        if entry.blockedTasks > 0 {
                            Text("· \(entry.blockedTasks) blocked")
                                .foregroundStyle(theme.warning)
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(theme.textMuted)
                }

                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(theme.textMuted)
                    .padding(.top, 4)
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

    private func openBuilder() async {
        guard let httpClient = connection.httpClient else {
            builderError = "Not connected to a server."
            return
        }
        isCreatingBuilder = true
        builderError = nil
        defer { isCreatingBuilder = false }
        do {
            let created = try await httpClient.createBuddyBuilderConversation(
                workspaceId: connection.selectedWorkspaceId
            )
            openDestination(.conversation(id: created.conversationId))
        } catch {
            builderError = error.localizedDescription
        }
    }
}
