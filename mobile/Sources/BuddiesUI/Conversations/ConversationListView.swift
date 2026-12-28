import BuddiesCore
import BuddiesVoice
import BuddiesWire
import SwiftUI

/// Filterable list of conversations (Active chats, Buddy threads, and Done archive)
/// with live status badges, pagination, swipe actions, and new conversation creation.
public struct ConversationListView: View {
    @Environment(\.buddiesTheme) private var theme

    public enum Filter: String, CaseIterable, Identifiable, Sendable {
        case active = "Active"
        case buddies = "Buddies"
        case done = "Done"

        public var id: String { rawValue }
    }

    private let connection: AppConnectionStore
    private let voice: VoiceCoordinator
    private let onSelectConversation: (String) -> Void

    @State private var selectedFilter: Filter = .active
    @State private var isPresentingNewChat = false
    @State private var pendingDeleteRow: ConversationRow?
    @State private var actionError: String?

    public init(
        connection: AppConnectionStore,
        voice: VoiceCoordinator,
        onSelectConversation: @escaping (String) -> Void
    ) {
        self.connection = connection
        self.voice = voice
        self.onSelectConversation = onSelectConversation
    }

    private var store: ConversationsStore {
        connection.conversationsStore
    }

    private var filteredRows: [ConversationRow] {
        store.rows.filter { row in
            switch selectedFilter {
            case .active:
                return !row.done && !Self.isBuddyRow(row)
            case .buddies:
                return !row.done && Self.isBuddyRow(row)
            case .done:
                return row.done
            }
        }
    }

    public var body: some View {
        VStack(spacing: 0) {
            filterHeader
            contentArea
        }
        .buddiesPane(.base)
        .navigationTitle("Chats")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.large)
        #endif
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    Haptics.impact(.light)
                    isPresentingNewChat = true
                } label: {
                    Image(systemName: "plus")
                        .font(.body.weight(.semibold))
                }
                .accessibilityLabel("New conversation")
            }
        }
        .sheet(isPresented: $isPresentingNewChat) {
            NewConversationSheet(
                connection: connection,
                onCreated: { row in
                    isPresentingNewChat = false
                    if let row {
                        onSelectConversation(row.id)
                    }
                }
            )
        }
        .confirmationDialog(
            "Delete Conversation?",
            isPresented: Binding(
                get: { pendingDeleteRow != nil },
                set: { if !$0 { pendingDeleteRow = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingDeleteRow
        ) { row in
            Button("Delete \"\(Self.displayTitle(for: row, connection: connection))\"", role: .destructive) {
                deleteConversation(row)
            }
            Button("Cancel", role: .cancel) {
                pendingDeleteRow = nil
            }
        } message: { _ in
            Text("This removes the conversation and its transcript from the server.")
        }
    }

    // MARK: - Filter Header

    private var filterHeader: some View {
        VStack(spacing: BuddiesTheme.Spacing.sm) {
            Picker("Conversation filter", selection: $selectedFilter) {
                ForEach(Filter.allCases) { filter in
                    Text(filter.rawValue).tag(filter)
                }
            }
            .pickerStyle(.segmented)
            .onChange(of: selectedFilter) { _, _ in
                Haptics.selection()
            }

            if let errorMessage = actionError ?? store.lastError {
                InlineErrorCard(
                    message: errorMessage,
                    retryTitle: "Dismiss",
                    onRetry: {
                        actionError = nil
                        store.lastError = nil
                    }
                )
            }
        }
        .padding(.horizontal, BuddiesTheme.Spacing.lg)
        .padding(.top, BuddiesTheme.Spacing.sm)
        .padding(.bottom, BuddiesTheme.Spacing.md)
        .background(theme.paneBase)
    }

    // MARK: - List & Empty States

    @ViewBuilder
    private var contentArea: some View {
        let rows = filteredRows

        if store.isHydratingServer && store.rows.isEmpty {
            ScrollView {
                LazyVStack(spacing: BuddiesTheme.Spacing.sm) {
                    ForEach(0..<6, id: \.self) { _ in
                        SkeletonRowView(showsAvatar: true, lineCount: 2)
                            .padding(.horizontal, BuddiesTheme.Spacing.md)
                            .buddiesSurface(cornerRadius: BuddiesTheme.Radius.md)
                    }
                }
                .padding(.horizontal, BuddiesTheme.Spacing.lg)
                .padding(.bottom, BuddiesTheme.Spacing.xl)
            }
        } else if rows.isEmpty {
            ScrollView {
                VStack(spacing: BuddiesTheme.Spacing.md) {
                    emptyStateForFilter
                    if store.hasMore {
                        loadMoreFooter
                    }
                }
                .padding(.top, BuddiesTheme.Spacing.xl)
            }
        } else {
            List {
                ForEach(rows) { row in
                    Button {
                        Haptics.impact(.light)
                        onSelectConversation(row.id)
                    } label: {
                        ConversationRowCard(
                            row: row,
                            title: Self.displayTitle(for: row, connection: connection),
                            avatarName: Self.avatarName(for: row, connection: connection),
                            providerLabel: Self.providerLabel(for: row, catalog: connection.providerCatalog),
                            modelLabel: Self.loadedModelLabel(for: row, store: store),
                            cwdLabel: Self.compactPath(row.cwd),
                            isBuddy: Self.isBuddyRow(row)
                        )
                    }
                    .buttonStyle(.plain)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(
                        EdgeInsets(
                            top: 4,
                            leading: BuddiesTheme.Spacing.lg,
                            bottom: 4,
                            trailing: BuddiesTheme.Spacing.lg
                        )
                    )
                    .swipeActions(edge: .leading, allowsFullSwipe: true) {
                        Button {
                            toggleDone(row)
                        } label: {
                            Label(
                                row.done ? "Reopen" : "Done",
                                systemImage: row.done ? "arrow.uturn.backward" : "checkmark.circle"
                            )
                        }
                        .tint(row.done ? BuddiesTheme.accent : BuddiesTheme.success)
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            pendingDeleteRow = row
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                        .tint(BuddiesTheme.danger)
                    }
                    .contextMenu {
                        Button {
                            toggleDone(row)
                        } label: {
                            Label(
                                row.done ? "Reopen" : "Mark Done",
                                systemImage: row.done ? "arrow.uturn.backward" : "checkmark.circle"
                            )
                        }

                        Button {
                            ClipboardHelper.copy(row.id)
                            Haptics.notification(.success)
                        } label: {
                            Label("Copy ID", systemImage: "doc.on.doc")
                        }

                        Divider()

                        Button(role: .destructive) {
                            pendingDeleteRow = row
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                }

                if store.hasMore {
                    loadMoreFooter
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                        .listRowInsets(
                            EdgeInsets(
                                top: BuddiesTheme.Spacing.sm,
                                leading: BuddiesTheme.Spacing.lg,
                                bottom: BuddiesTheme.Spacing.xl,
                                trailing: BuddiesTheme.Spacing.lg
                            )
                        )
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(theme.paneBase)
        }
    }

    @ViewBuilder
    private var emptyStateForFilter: some View {
        switch selectedFilter {
        case .active:
            EmptyStateView(
                icon: "bubble.left.and.text.bubble.right",
                title: "No Active Chats",
                message: "Start a new conversation with any configured provider and model.",
                actionTitle: "New Chat",
                action: { isPresentingNewChat = true }
            )
        case .buddies:
            EmptyStateView(
                icon: "person.2.wave.2",
                title: "No Buddy Conversations",
                message: "Direct and background Buddy runs will appear here when active."
            )
        case .done:
            EmptyStateView(
                icon: "checkmark.circle",
                title: "Nothing Archived",
                message: "Swipe a conversation right to mark it done and keep your list tidy."
            )
        }
    }

    private var loadMoreFooter: some View {
        HStack {
            Spacer()
            Button {
                Haptics.impact(.light)
                Task { await store.loadMoreRows() }
            } label: {
                HStack(spacing: BuddiesTheme.Spacing.sm) {
                    if store.isLoadingMore {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "arrow.down.circle")
                            .font(.subheadline.weight(.medium))
                    }
                    Text(store.isLoadingMore ? "Loading…" : "Load more")
                        .font(.subheadline.weight(.semibold))
                }
                .foregroundStyle(BuddiesTheme.accent)
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .background(BuddiesTheme.accentSoft, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(store.isLoadingMore)
            Spacer()
        }
        .padding(.vertical, BuddiesTheme.Spacing.sm)
    }

    // MARK: - Actions

    private func toggleDone(_ row: ConversationRow) {
        Haptics.impact(.medium)
        let targetDone = !row.done
        Task {
            do {
                try await store.setDone(conversationId: row.id, done: targetDone)
                Haptics.notification(.success)
            } catch {
                actionError = error.localizedDescription
                Haptics.notification(.error)
            }
        }
    }

    private func deleteConversation(_ row: ConversationRow) {
        pendingDeleteRow = nil
        Haptics.impact(.medium)
        Task {
            do {
                try await store.deleteConversation(id: row.id)
                Haptics.notification(.success)
            } catch {
                actionError = error.localizedDescription
                Haptics.notification(.error)
            }
        }
    }

    // MARK: - Presentation Helpers

    private static func isBuddyRow(_ row: ConversationRow) -> Bool {
        if case .buddy = row.kind { return true }
        return false
    }

    private static func displayTitle(for row: ConversationRow, connection: AppConnectionStore) -> String {
        let trimmed = row.label.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
        }
        if case let .buddy(buddyId, _, _) = row.kind, let buddy = connection.buddy(for: buddyId) {
            return buddy.name
        }
        let pathName = compactPath(row.cwd)
        return pathName.isEmpty ? "Untitled chat" : pathName
    }

    private static func avatarName(for row: ConversationRow, connection: AppConnectionStore) -> String {
        if case let .buddy(buddyId, _, _) = row.kind, let buddy = connection.buddy(for: buddyId) {
            return buddy.name
        }
        return displayTitle(for: row, connection: connection)
    }

    private static func providerLabel(for row: ConversationRow, catalog: ProviderCatalog?) -> String {
        if let provider = catalog?.providers.first(where: { $0.id == row.provider }) {
            return provider.shortName.isEmpty ? provider.displayName : provider.shortName
        }
        return row.provider
    }

    private static func loadedModelLabel(for row: ConversationRow, store: ConversationsStore) -> String? {
        guard let detail = store.details[row.id] else { return nil }
        if let observed = detail.latestTurn.observedModel, !observed.isEmpty {
            return observed
        }
        if let resolved = detail.config.resolution.resolvedValue?.modelId, !resolved.isEmpty {
            return resolved
        }
        return nil
    }

    private static func compactPath(_ cwd: String) -> String {
        let trimmed = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let normalized = trimmed.hasSuffix("/") && trimmed.count > 1
            ? String(trimmed.dropLast())
            : trimmed
        let last = URL(fileURLWithPath: normalized).lastPathComponent
        return last.isEmpty ? normalized : last
    }
}

// MARK: - Row Card

private struct ConversationRowCard: View {
    @Environment(\.buddiesTheme) private var theme

    let row: ConversationRow
    let title: String
    let avatarName: String
    let providerLabel: String
    let modelLabel: String?
    let cwdLabel: String
    let isBuddy: Bool

    private var avatarStatus: AvatarStatus {
        AvatarStatus.from(row.run)
    }

    private var isLive: Bool {
        row.run == .running || row.run == .streaming
    }

    var body: some View {
        HStack(alignment: .top, spacing: BuddiesTheme.Spacing.md) {
            AvatarView(
                id: avatarIdentity,
                name: avatarName,
                size: 38,
                shape: .squircle,
                status: isLive || row.run == .queued ? avatarStatus : nil,
                isActive: isLive
            )

            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: BuddiesTheme.Spacing.sm) {
                    Text(title)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(row.done ? theme.textSecondary : theme.textBright)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    RelativeTimestampText(epochMillis: row.activityAt, style: .compact)
                }

                HStack(spacing: 6) {
                    providerPill

                    if !cwdLabel.isEmpty {
                        HStack(spacing: 3) {
                            Image(systemName: "folder")
                                .font(.system(size: 10, weight: .medium))
                            Text(cwdLabel)
                                .lineLimit(1)
                        }
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(theme.textMuted)
                    }

                    Spacer(minLength: 4)

                    if isLive {
                        Text(row.run == .streaming ? "Streaming" : "Running")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(row.run == .streaming ? theme.success : theme.primary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                (row.run == .streaming ? theme.success : theme.primary)
                                    .opacity(0.16),
                                in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                            )
                    } else if row.run == .queued {
                        Text("Queued")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(theme.queue)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(theme.queueSoft, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    }

                    HStack(spacing: 2) {
                        Image(systemName: "bubble.left")
                            .font(.system(size: 10))
                        Text("\(row.messageCount)")
                            .monospacedDigit()
                    }
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(theme.textMuted)
                }
            }
        }
        .padding(.horizontal, BuddiesTheme.Spacing.md)
        .padding(.vertical, 12)
        .buddiesElevation(.level1, cornerRadius: BuddiesTheme.Radius.md)
        .contentShape(RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous))
    }

    private var avatarIdentity: String {
        if case let .buddy(buddyId, _, _) = row.kind {
            return buddyId
        }
        return row.id
    }

    private var providerPill: some View {
        let tint = theme.providerColor(for: row.provider)
        return HStack(spacing: 4) {
            Text(providerLabel.uppercased())
                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
            if let modelLabel, !modelLabel.isEmpty {
                Text("·")
                    .opacity(0.6)
                Text(modelLabel)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .lineLimit(1)
            }
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(tint.opacity(0.18), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        .lineLimit(1)
    }
}

// MARK: - New Conversation Sheet

private struct NewConversationSheet: View {
    let connection: AppConnectionStore
    let onCreated: (ConversationRow?) -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var workingDirectory: String = ""
    @State private var selectedProviderId: String = "claude"
    @State private var selectedModelId: String = ""
    @State private var selectedEffort: String = ""
    @State private var initialMessage: String = ""
    @State private var isCreating: Bool = false
    @State private var errorMessage: String?

    private var providers: [CatalogProvider] {
        connection.providerCatalog?.providers ?? []
    }

    private var activeProvider: CatalogProvider? {
        providers.first(where: { $0.id == selectedProviderId }) ?? providers.first
    }

    private var activeModel: CatalogModel? {
        guard let provider = activeProvider else { return nil }
        if !selectedModelId.isEmpty {
            return provider.models.first(where: { $0.id == selectedModelId })
        }
        return provider.models.first(where: { $0.id == provider.defaultModelId })
    }

    private var availableEfforts: [String] {
        activeModel?.reasoning?.levels ?? []
    }

    var body: some View {
        NavigationStack {
            Form {
                if let errorMessage {
                    Section {
                        InlineErrorCard(message: errorMessage)
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                    }
                }

                Section("Working Directory") {
                    TextField("/path/to/repo", text: $workingDirectory)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        #endif
                        .font(BuddiesTheme.monoFont)
                }

                Section("Provider & Model") {
                    if !providers.isEmpty {
                        Picker("Provider", selection: $selectedProviderId) {
                            ForEach(providers) { provider in
                                Text(provider.displayName).tag(provider.id)
                            }
                        }
                        .onChange(of: selectedProviderId) { _, _ in
                            selectedModelId = ""
                            selectedEffort = ""
                        }

                        if let provider = activeProvider {
                            Picker("Model", selection: $selectedModelId) {
                                Text("Default (\(provider.defaultModelId))").tag("")
                                ForEach(provider.models) { model in
                                    Text(
                                        model.supersededBy == nil
                                            ? model.displayName
                                            : "\(model.displayName) (older)"
                                    )
                                    .tag(model.id)
                                }
                            }
                            .onChange(of: selectedModelId) { _, _ in
                                selectedEffort = ""
                            }
                        }

                        if !availableEfforts.isEmpty {
                            Picker("Reasoning", selection: $selectedEffort) {
                                Text("Default").tag("")
                                ForEach(availableEfforts, id: \.self) { level in
                                    Text(level).tag(level)
                                }
                            }
                        }
                    } else {
                        TextField("Provider ID (e.g. claude)", text: $selectedProviderId)
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            #endif
                        Text("Model catalog not loaded yet; using provider default.")
                            .font(.caption)
                            .foregroundStyle(BuddiesTheme.textSecondary)
                    }
                }

                Section("Initial Message (Optional)") {
                    TextEditor(text: $initialMessage)
                        .frame(minHeight: 96)
                }
            }
            .navigationTitle("New Chat")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                    .disabled(isCreating)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        create()
                    } label: {
                        if isCreating {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Text("Create")
                                .fontWeight(.semibold)
                        }
                    }
                    .disabled(isCreating || trimmedCwd.isEmpty || trimmedProvider.isEmpty)
                }
            }
            .onAppear {
                if workingDirectory.isEmpty {
                    workingDirectory = connection.defaultCwd
                }
                if let first = providers.first, !providers.contains(where: { $0.id == selectedProviderId }) {
                    selectedProviderId = first.id
                }
            }
        }
    }

    private var trimmedCwd: String {
        workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var trimmedProvider: String {
        selectedProviderId.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func create() {
        isCreating = true
        errorMessage = nil

        let modelSelection: ModelSelection = selectedModelId.isEmpty
            ? .default
            : .explicit(modelId: selectedModelId)

        let reasoningSelection: ReasoningSelection = selectedEffort.isEmpty
            ? .default
            : .explicit(effort: selectedEffort)

        let config = ConversationConfig(
            provider: trimmedProvider,
            model: modelSelection,
            reasoning: reasoningSelection
        )

        let trimmedMessage = initialMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        let messagePayload = trimmedMessage.isEmpty ? nil : trimmedMessage

        Task {
            do {
                let row = try await connection.conversationsStore.createConversation(
                    workingDirectory: trimmedCwd,
                    config: config,
                    initialMessage: messagePayload,
                    kind: .chat
                )
                isCreating = false
                Haptics.notification(.success)
                onCreated(row)
            } catch {
                isCreating = false
                errorMessage = error.localizedDescription
                Haptics.notification(.error)
            }
        }
    }
}
