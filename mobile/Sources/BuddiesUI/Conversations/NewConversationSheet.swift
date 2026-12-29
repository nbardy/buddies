import BuddiesCore
import BuddiesWire
import SwiftUI

/// Native form for starting a new conversation, mirroring desktop `NewConversationForm`
/// (`client/src/views/new-conversation/NewConversationForm.tsx`).
public struct NewConversationSheet: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.dismiss) private var dismiss

    private let connection: AppConnectionStore
    private let onCreated: @MainActor (String) -> Void

    @State private var workingDirectory: String
    @State private var selectedProviderId: String
    @State private var selectedModelId: String = ""
    @State private var isExactPinned: Bool = false
    @State private var reasoningMode: ReasoningModeChoice = .default
    @State private var selectedEffort: String = ""
    @State private var isCreating: Bool = false
    @State private var errorMessage: String?

    private enum ReasoningModeChoice: String, CaseIterable, Identifiable {
        case `default` = "Default"
        case disabled = "Disabled"
        case explicit = "Custom"

        var id: String { rawValue }
    }

    public init(
        connection: AppConnectionStore,
        defaultWorkingDirectory: String? = nil,
        onCreated: @escaping @MainActor (String) -> Void
    ) {
        self.connection = connection
        self.onCreated = onCreated

        let initialDirectory = Self.resolveInitialDirectory(
            explicit: defaultWorkingDirectory,
            connection: connection
        )
        let defaultProvider = connection.providerCatalog?.providers.first?.id ?? "claude"
        self._workingDirectory = State(initialValue: initialDirectory)
        self._selectedProviderId = State(initialValue: defaultProvider)
    }

    private var providers: [CatalogProvider] {
        connection.providerCatalog?.providers ?? []
    }

    private var activeProvider: CatalogProvider? {
        providers.first(where: { $0.id == selectedProviderId }) ?? providers.first
    }

    private var listedModels: [CatalogModel] {
        guard let provider = activeProvider else { return [] }
        return provider.models.filter {
            $0.supersededBy == nil || $0.id == selectedModelId || $0.id == provider.defaultModelId
        }
    }

    private var activeModel: CatalogModel? {
        guard let provider = activeProvider else { return nil }
        let id = selectedModelId.isEmpty ? provider.defaultModelId : selectedModelId
        return provider.models.first(where: { $0.id == id })
    }

    private var effortLevels: [String] {
        activeModel?.reasoning?.levels ?? []
    }

    private var suggestedDirectories: [String] {
        var seen = Set<String>()
        var result: [String] = []
        func add(_ raw: String) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { return }
            result.append(trimmed)
        }
        for workspace in connection.workspaces {
            add(workspace.rootPath)
            for folder in workspace.folders ?? [] {
                add(folder)
            }
        }
        for row in connection.conversationsStore.rows {
            add(row.cwd)
        }
        if !connection.defaultCwd.isEmpty {
            add(connection.defaultCwd)
        }
        return Array(result.prefix(12))
    }

    private var isConnected: Bool {
        connection.connectionState == .connected
    }

    private var canCreate: Bool {
        !isCreating && !workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var body: some View {
        NavigationStack {
            Form {
                if let errorMessage {
                    Section {
                        InlineErrorCard(message: errorMessage)
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                    }
                }

                if !isConnected {
                    Section {
                        HStack(spacing: 8) {
                            Image(systemName: "wifi.slash")
                                .font(.caption)
                                .foregroundStyle(theme.warning)
                            Text("Disconnected from the server — reconnecting.")
                                .font(.caption)
                                .foregroundStyle(theme.textSecondary)
                        }
                        .listRowBackground(theme.warningSoft.opacity(theme.isLight ? 0.55 : 0.35))
                    }
                }

                Section {
                    TextField("Working directory path", text: $workingDirectory)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        #endif
                        .font(BuddiesTheme.monoFont)
                        .foregroundStyle(theme.textPrimary)
                        .listRowBackground(theme.elevSurface1)

                    if !suggestedDirectories.isEmpty {
                        ForEach(suggestedDirectories, id: \.self) { dir in
                            Button {
                                workingDirectory = dir
                            } label: {
                                HStack(spacing: 8) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(Self.folderTitle(dir))
                                            .font(.subheadline.weight(.medium))
                                            .foregroundStyle(theme.textEmphasis)
                                            .lineLimit(1)
                                        Text(ConversationsStore.shortenHomePath(dir))
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(theme.textMuted)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    if workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines) == dir {
                                        Image(systemName: "checkmark")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(theme.primary)
                                    }
                                }
                            }
                            .listRowBackground(theme.elevSurface1)
                        }
                    }
                } header: {
                    Text("WORKING DIRECTORY")
                        .font(BuddiesTheme.sectionLabelFont)
                        .foregroundStyle(theme.textSecondary)
                }

                Section {
                    if !providers.isEmpty {
                        Picker("Provider", selection: $selectedProviderId) {
                            ForEach(providers) { provider in
                                Text(provider.displayName).tag(provider.id)
                            }
                        }
                        .foregroundStyle(theme.textPrimary)
                        .onChange(of: selectedProviderId) { _, _ in
                            selectedModelId = ""
                            isExactPinned = false
                            reasoningMode = .default
                            selectedEffort = ""
                        }
                        .listRowBackground(theme.elevSurface1)
                    } else {
                        TextField("Provider ID", text: $selectedProviderId)
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            #endif
                            .foregroundStyle(theme.textPrimary)
                            .listRowBackground(theme.elevSurface1)
                    }

                    if let provider = activeProvider {
                        Picker("Model", selection: $selectedModelId) {
                            Text("Default (\(provider.defaultModelId))").tag("")
                            ForEach(listedModels) { model in
                                Text(
                                    model.supersededBy == nil
                                        ? model.displayName
                                        : "\(model.displayName) (older)"
                                )
                                .tag(model.id)
                            }
                        }
                        .foregroundStyle(theme.textPrimary)
                        .onChange(of: selectedModelId) { oldId, newId in
                            if oldId != newId { isExactPinned = false }
                            if !effortLevels.contains(selectedEffort) {
                                selectedEffort = effortLevels.first ?? ""
                            }
                        }
                        .listRowBackground(theme.elevSurface1)
                    }

                    if !selectedModelId.isEmpty {
                        Toggle("Pin exact model", isOn: $isExactPinned)
                            .foregroundStyle(theme.textPrimary)
                            .listRowBackground(theme.elevSurface1)
                    }
                } header: {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(theme.providerColor(for: selectedProviderId))
                            .frame(width: 6, height: 6)
                        Text("PROVIDER & MODEL")
                            .font(BuddiesTheme.sectionLabelFont)
                            .foregroundStyle(theme.textSecondary)
                    }
                }

                Section {
                    Picker("Mode", selection: $reasoningMode) {
                        ForEach(ReasoningModeChoice.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .tint(theme.primary)
                    .onChange(of: reasoningMode) { _, newValue in
                        if newValue == .explicit && selectedEffort.isEmpty {
                            selectedEffort = effortLevels.first ?? ""
                        }
                    }
                    .listRowBackground(theme.elevSurface1)

                    if reasoningMode == .explicit {
                        if !effortLevels.isEmpty {
                            Picker("Level", selection: $selectedEffort) {
                                ForEach(effortLevels, id: \.self) { level in
                                    Text(level).tag(level)
                                }
                            }
                            .foregroundStyle(theme.textPrimary)
                            .listRowBackground(theme.elevSurface1)
                        } else {
                            TextField("Effort value", text: $selectedEffort)
                                #if os(iOS)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                #endif
                                .font(BuddiesTheme.monoFont)
                                .foregroundStyle(theme.textPrimary)
                                .listRowBackground(theme.elevSurface1)
                        }
                    }
                } header: {
                    Text("REASONING EFFORT")
                        .font(BuddiesTheme.sectionLabelFont)
                        .foregroundStyle(theme.textSecondary)
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .buddiesPane(.raised)
            .navigationTitle("New Conversation")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .foregroundStyle(theme.textSecondary)
                        .disabled(isCreating)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        create()
                    } label: {
                        if isCreating {
                            ProgressView()
                                .controlSize(.small)
                                .tint(theme.primary)
                        } else {
                            Text("Create")
                                .fontWeight(.semibold)
                        }
                    }
                    .disabled(!canCreate)
                }
            }
            #if os(macOS)
            .frame(minWidth: 440, minHeight: 420)
            #endif
            .interactiveDismissDisabled(isCreating)
            .task {
                if connection.providerCatalog == nil {
                    await connection.refreshCatalog()
                    if let first = connection.providerCatalog?.providers.first?.id,
                       selectedProviderId == "claude" {
                        selectedProviderId = first
                    }
                }
            }
        }
        .environment(\.buddiesTheme, theme)
        .preferredColorScheme(theme.colorScheme)
        .tint(theme.primary)
        .presentationBackground(theme.paneRaised)
    }

    private func create() {
        let trimmedDir = workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedDir.isEmpty else { return }

        isCreating = true
        errorMessage = nil

        let trimmedProvider = selectedProviderId.trimmingCharacters(in: .whitespacesAndNewlines)
        let providerId = trimmedProvider.isEmpty ? (providers.first?.id ?? "claude") : trimmedProvider
        let trimmedModel = selectedModelId.trimmingCharacters(in: .whitespacesAndNewlines)
        let modelSelection: ModelSelection = trimmedModel.isEmpty
            ? .default
            : .explicit(modelId: trimmedModel, exact: isExactPinned ? true : nil)

        let reasoningSelection: ReasoningSelection
        switch reasoningMode {
        case .default:
            reasoningSelection = .default
        case .disabled:
            reasoningSelection = .disabled
        case .explicit:
            let effort = selectedEffort.trimmingCharacters(in: .whitespacesAndNewlines)
            reasoningSelection = effort.isEmpty ? .default : .explicit(effort: effort)
        }

        let config = ConversationConfig(
            provider: providerId,
            model: modelSelection,
            reasoning: reasoningSelection
        )

        Task {
            do {
                let row = try await connection.conversationsStore.createConversation(
                    workingDirectory: trimmedDir,
                    config: config,
                    initialMessage: nil,
                    kind: .chat
                )
                isCreating = false
                if let id = row?.id {
                    Haptics.notification(.success)
                    dismiss()
                    onCreated(id)
                } else {
                    errorMessage = "Server did not return a conversation ID."
                    Haptics.notification(.error)
                }
            } catch {
                isCreating = false
                errorMessage = error.localizedDescription
                Haptics.notification(.error)
            }
        }
    }

    private static func folderTitle(_ path: String) -> String {
        let components = path.split(separator: "/").map(String.init)
        return components.last ?? path
    }

    private static func resolveInitialDirectory(
        explicit: String?,
        connection: AppConnectionStore
    ) -> String {
        if let explicit = explicit?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
            return explicit
        }
        if let selected = connection.selectedWorkspace?.rootPath, !selected.isEmpty {
            return selected
        }
        if let latest = connection.conversationsStore.rows.first?.cwd, !latest.isEmpty {
            return latest
        }
        if !connection.defaultCwd.isEmpty {
            return connection.defaultCwd
        }
        return "/"
    }
}
