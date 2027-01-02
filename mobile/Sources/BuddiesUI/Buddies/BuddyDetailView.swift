import BuddiesCore
import BuddiesVoice
import BuddiesWire
import SwiftUI

/// Native Buddy Detail screen with profile hero, About `(i)` popover, reporting line links,
/// Wake / Start conversation actions, and scrollable tab strip across all web tabs.
public struct BuddyDetailView: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.openDestination) private var openDestination
    @Environment(\.dismiss) private var dismiss

    public let buddyId: String
    private let initialTab: String?
    private let connection: AppConnectionStore
    private let voice: VoiceCoordinator

    @State private var store: BuddyDetailStore
    @State private var selectedTab: BuddyDetailTab
    @State private var showAboutPopover = false

    public init(
        buddyId: String,
        initialTab: String? = nil,
        connection: AppConnectionStore,
        voice: VoiceCoordinator
    ) {
        self.buddyId = buddyId
        self.initialTab = initialTab
        self.connection = connection
        self.voice = voice
        _store = State(initialValue: BuddyDetailStore(buddyId: buddyId))
        _selectedTab = State(initialValue: BuddyDetailTab.parse(initialTab))
    }

    private var buddy: Buddy? {
        store.buddy ?? connection.buddy(for: buddyId)
    }

    private var manager: Buddy? {
        guard let managerId = buddy?.managerId else { return nil }
        return connection.buddy(for: managerId)
    }

    private var directReports: [Buddy] {
        var result: [Buddy] = []
        for ws in connection.workspaces {
            for candidate in ws.buddies where candidate.managerId == buddyId && !candidate.isArchived {
                result.append(candidate)
            }
        }
        return result.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private var resolvedModelLabel: String {
        guard let buddy else { return "Default model" }
        guard let rawModel = buddy.model, !rawModel.isEmpty else {
            return "Default model"
        }
        let provider = connection.providerCatalog?.providers.first { $0.id == buddy.provider }
        if buddy.modelExact == true {
            let name = provider?.models.first(where: { $0.id == rawModel })?.displayName ?? rawModel
            return "\(name) (pinned)"
        }
        if let superseded = provider?.models.first(where: { $0.id == rawModel })?.supersededBy {
            let latestName = provider?.models.first(where: { $0.id == superseded })?.displayName ?? superseded
            return latestName
        }
        return provider?.models.first(where: { $0.id == rawModel })?.displayName ?? rawModel
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.md) {
                if let buddy {
                    heroCard(buddy)
                }

                if let statusMessage = store.statusMessage {
                    statusBanner(statusMessage)
                }

                if let errorMessage = store.errorMessage {
                    InlineErrorCard(message: errorMessage) {
                        Task { await store.loadAll(force: true) }
                    }
                }

                if store.isLoading && store.buddy == nil {
                    ProgressView("Loading Buddy…")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, BuddiesTheme.Spacing.xl)
                } else if store.buddy != nil || buddy != nil {
                    tabStrip
                    tabContent
                }
            }
            .padding(BuddiesTheme.Spacing.md)
        }
        .background(theme.paneCenter)
        .navigationTitle(buddy?.name ?? "Buddy")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .refreshable {
            store.attach(httpClient: connection.httpClient)
            await store.loadAll(force: true)
        }
        .task(id: buddyId) {
            store.attach(httpClient: connection.httpClient)
            await store.loadAll()
        }
        .sheet(isPresented: $showAboutPopover) {
            if let buddy {
                NavigationStack {
                    BuddyAboutSheetView(
                        buddy: buddy,
                        modelLabel: resolvedModelLabel,
                        manager: manager,
                        directReports: directReports,
                        store: store
                    )
                    .environment(\.buddiesTheme, theme)
                    .environment(\.openDestination, openDestination)
                    .preferredColorScheme(theme.colorScheme)
                    .tint(theme.primary)
                }
            }
        }
    }

    // MARK: - Hero Card

    private func heroCard(_ buddy: Buddy) -> some View {
        let isActive = buddy.status == .active
        let statusTint = isActive ? theme.success : theme.textMuted
        let statusText = isActive ? "Active" : "Archived"

        return VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.md) {
            HStack(alignment: .top, spacing: BuddiesTheme.Spacing.md) {
                AvatarView(
                    id: buddy.id,
                    name: buddy.name,
                    size: 56,
                    shape: .squircle,
                    status: isActive ? .idle : nil,
                    useSigil: true
                )

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(buddy.name)
                            .font(BuddiesTheme.titleFont)
                            .foregroundStyle(theme.textBright)
                            .lineLimit(1)

                        Button {
                            showAboutPopover = true
                            Task { await store.loadMemory() }
                        } label: {
                            Image(systemName: "info.circle")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(theme.primary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("About \(buddy.name)")

                        Spacer(minLength: 4)
                    }

                    HStack(spacing: 6) {
                        Text(statusText)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(statusTint)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(statusTint.opacity(0.15), in: Capsule())

                        Text(resolvedModelLabel)
                            .font(.caption)
                            .foregroundStyle(theme.textSecondary)
                            .lineLimit(1)
                    }

                    Text(buddy.role)
                        .font(.subheadline)
                        .foregroundStyle(theme.textSecondary)
                        .lineLimit(3)
                }
            }

            // Reporting line links
            reportingLine

            // Action buttons
            HStack(spacing: BuddiesTheme.Spacing.sm) {
                Button {
                    Task {
                        if let convId = await store.startDirectConversation() {
                            openDestination(.conversation(id: convId))
                        }
                    }
                } label: {
                    Label("Start conversation", systemImage: "bubble.left.and.text.bubble.right")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .disabled(store.isPerformingAction || store.isWaking)

                Button {
                    Task { _ = await store.wake() }
                } label: {
                    if store.isWaking {
                        ProgressView()
                            .controlSize(.small)
                            .frame(minWidth: 56)
                    } else {
                        Label("Wake", systemImage: "bolt.fill")
                            .font(.caption.weight(.semibold))
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .disabled(store.isWaking || store.isPerformingAction)
            }
        }
        .padding(BuddiesTheme.Spacing.md)
        .background(theme.elevSurface1, in: RoundedRectangle(cornerRadius: BuddiesTheme.Radius.lg, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: BuddiesTheme.Radius.lg, style: .continuous)
                .strokeBorder(theme.borderSubtle, lineWidth: 1)
        }
    }

    private var reportingLine: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text("Reports to")
                    .font(.caption)
                    .foregroundStyle(theme.textMuted)
                if let manager {
                    Button(manager.name) {
                        openDestination(.buddy(id: manager.id))
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(theme.primary)
                    .buttonStyle(.plain)
                } else {
                    Text("you")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(theme.textPrimary)
                }
            }

            if !directReports.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        Text("\(directReports.count) \(directReports.count == 1 ? "report" : "reports"):")
                            .font(.caption)
                            .foregroundStyle(theme.textMuted)
                        ForEach(directReports) { report in
                            Button(report.name) {
                                openDestination(.buddy(id: report.id))
                            }
                            .font(.caption.weight(.medium))
                            .foregroundStyle(theme.primary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(theme.primarySoft, in: Capsule())
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
    }

    private func statusBanner(_ text: String) -> some View {
        HStack {
            Text(text)
                .font(.caption.weight(.medium))
                .foregroundStyle(theme.primary)
            Spacer()
            Button {
                store.statusMessage = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(theme.textMuted)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, BuddiesTheme.Spacing.md)
        .padding(.vertical, BuddiesTheme.Spacing.sm)
        .background(theme.primarySoft, in: RoundedRectangle(cornerRadius: BuddiesTheme.Radius.sm, style: .continuous))
    }

    // MARK: - Scrollable Tab Strip

    private var tabStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: BuddiesTheme.Spacing.xs) {
                ForEach(BuddyDetailTab.allCases) { tab in
                    let isSelected = selectedTab == tab
                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            selectedTab = tab
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: tab.systemImage)
                                .font(.caption2.weight(.semibold))
                            Text(tab.title)
                                .font(.caption.weight(.semibold))
                        }
                        .foregroundStyle(isSelected ? theme.textOnAccent : theme.textSecondary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(
                            isSelected ? theme.primary : theme.elevSurface1,
                            in: Capsule()
                        )
                        .overlay {
                            if !isSelected {
                                Capsule().strokeBorder(theme.borderSubtle, lineWidth: 1)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 2)
        }
    }

    // MARK: - Tab Body Dispatcher

    @ViewBuilder
    private var tabContent: some View {
        switch selectedTab {
        case .overview:
            BuddyOverviewTabView(store: store, connection: connection) {
                Task {
                    if let convId = await store.startDirectConversation() {
                        openDestination(.conversation(id: convId))
                    }
                }
            }
        case .work:
            BuddyWorkTabView(store: store)
        case .messages:
            BuddyMessagesTabView(store: store, connection: connection, voice: voice)
        case .workers:
            BuddyWorkersView(buddyId: buddyId, connection: connection, voice: voice)
        case .runs:
            BuddyRunsTabView(store: store)
        case .schedules:
            BuddySchedulesTabView(store: store)
        case .memory:
            BuddyMemoryView(store: store, focusedKind: nil)
        case .workingMemory:
            BuddyMemoryView(store: store, focusedKind: .working)
        case .longTermMemory:
            BuddyMemoryView(store: store, focusedKind: .longTerm)
        case .recentTasks:
            BuddyRecentTasksTabView(store: store)
        case .settings:
            BuddySettingsTabView(store: store, connection: connection) {
                dismiss()
            }
        }
    }
}

// MARK: - About (i) Sheet / Popover

private struct BuddyAboutSheetView: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.openDestination) private var openDestination
    @Environment(\.dismiss) private var dismiss

    let buddy: Buddy
    let modelLabel: String
    let manager: Buddy?
    let directReports: [Buddy]
    let store: BuddyDetailStore

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.md) {
                HStack(spacing: BuddiesTheme.Spacing.md) {
                    AvatarView(
                        id: buddy.id,
                        name: buddy.name,
                        size: 52,
                        shape: .squircle,
                        status: buddy.status == .active ? .idle : nil,
                        useSigil: true
                    )
                    VStack(alignment: .leading, spacing: 3) {
                        Text(buddy.name)
                            .font(BuddiesTheme.headlineFont)
                            .foregroundStyle(theme.textBright)
                        Text("\(modelLabel) · \(buddy.status == .active ? "Active" : "Archived")")
                            .font(.caption)
                            .foregroundStyle(theme.textSecondary)
                        Text("Max concurrent runs: \(buddy.maxActiveRuns)")
                            .font(.caption2)
                            .foregroundStyle(theme.textMuted)
                    }
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("Role")
                        .font(BuddiesTheme.sectionLabelFont)
                        .textCase(.uppercase)
                        .foregroundStyle(theme.textMuted)
                    Text(buddy.role)
                        .font(.subheadline)
                        .foregroundStyle(theme.textPrimary)
                }

                Divider().overlay(theme.borderSubtle)

                // Memory previews
                VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.sm) {
                    Text("Memory previews")
                        .font(BuddiesTheme.sectionLabelFont)
                        .textCase(.uppercase)
                        .foregroundStyle(theme.textMuted)

                    memoryPreviewRow(.soul, label: "Soul")
                    memoryPreviewRow(.working, label: "Working memory")
                    memoryPreviewRow(.longTerm, label: "Long-term memory")
                }

                if let manager {
                    Divider().overlay(theme.borderSubtle)
                    HStack {
                        Text("Reports to")
                            .font(.caption)
                            .foregroundStyle(theme.textMuted)
                        Button(manager.name) {
                            dismiss()
                            openDestination(.buddy(id: manager.id))
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(theme.primary)
                        .buttonStyle(.plain)
                    }
                }

                if !directReports.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Direct reports (\(directReports.count))")
                            .font(.caption)
                            .foregroundStyle(theme.textMuted)
                        ForEach(directReports) { report in
                            Button(report.name) {
                                dismiss()
                                openDestination(.buddy(id: report.id))
                            }
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(theme.primary)
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .padding(BuddiesTheme.Spacing.md)
        }
        .background(theme.paneCenter)
        .navigationTitle("About \(buddy.name)")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { dismiss() }
            }
        }
    }

    private func memoryPreviewRow(_ kind: DocKind, label: String) -> some View {
        let doc = store.docsByKind[kind]
        let preview = doc?.content
            .replacingOccurrences(of: #"<!--[\s\S]*?(-->|$)"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(label)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(theme.textBright)
                Spacer()
                if let rev = doc?.revision, rev > 0 {
                    Text("Rev \(rev)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(theme.textMuted)
                }
            }
            Text((preview?.isEmpty == false) ? preview! : "Not written yet.")
                .font(.caption)
                .foregroundStyle((preview?.isEmpty == false) ? theme.textSecondary : theme.textMuted)
                .lineLimit(3)
        }
        .padding(BuddiesTheme.Spacing.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.elevSurface1, in: RoundedRectangle(cornerRadius: BuddiesTheme.Radius.sm, style: .continuous))
    }
}
