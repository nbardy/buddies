import BuddiesCore
import BuddiesWire
import SwiftUI

/// Native form for starting a new conversation, mirroring desktop `NewConversationForm`
/// (`client/src/views/new-conversation/NewConversationForm.tsx`) and sharing the visual
/// `ConversationConfigPickerView` with `ModelConfigSheet`.
public struct NewConversationSheet: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.dismiss) private var dismiss

    private let connection: AppConnectionStore
    private let onCreated: @MainActor (String) -> Void

    @State private var workingDirectory: String
    @State private var selectedProviderId: String
    @State private var selectedModelId: String = ""
    @State private var isExactPinned: Bool = false
    @State private var selectedReasoning: ReasoningSelection = .default
    @State private var isCreating: Bool = false
    @State private var errorMessage: String?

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
        let defaultProvider = connection.providerCatalog?.providers.first?.id ?? ModelConfigOptions.defaultProviderId
        self._workingDirectory = State(initialValue: initialDirectory)
        self._selectedProviderId = State(initialValue: defaultProvider)
    }

    private var providers: [CatalogProvider] {
        connection.providerCatalog?.providers ?? []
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
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        if let errorMessage {
                            InlineErrorCard(message: errorMessage)
                        }

                        if !isConnected {
                            HStack(spacing: 8) {
                                Image(systemName: "wifi.slash")
                                    .font(.caption)
                                    .foregroundStyle(theme.warning)
                                Text("Disconnected from the server — reconnecting.")
                                    .font(.caption)
                                    .foregroundStyle(theme.textSecondary)
                            }
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                theme.warningSoft.opacity(theme.isLight ? 0.55 : 0.35),
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                            )
                        }

                        workingDirectorySection

                        ConversationConfigPickerView(
                            providerId: $selectedProviderId,
                            modelId: $selectedModelId,
                            isExactPinned: $isExactPinned,
                            reasoning: $selectedReasoning,
                            providers: providers
                        )
                    }
                    .padding(16)
                }
                .scrollDismissesKeyboard(.interactively)

                actionBar
            }
            .buddiesPane(.raised)
            .navigationTitle("New Conversation")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            #if os(macOS)
            .frame(minWidth: 440, minHeight: 480)
            #endif
            .interactiveDismissDisabled(isCreating)
            .task {
                if connection.providerCatalog == nil {
                    await connection.refreshCatalog()
                    if let first = connection.providerCatalog?.providers.first?.id,
                       selectedProviderId == ModelConfigOptions.defaultProviderId {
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

    private var workingDirectorySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("WORKING DIRECTORY")
                .font(BuddiesTheme.sectionLabelFont)
                .foregroundStyle(theme.textSecondary)

            TextField("Working directory path", text: $workingDirectory)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                #endif
                .font(BuddiesTheme.monoFont)
                .foregroundStyle(theme.textPrimary)
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
                .background(theme.bgDarkest.opacity(theme.isLight ? 0.55 : 0.65), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(theme.borderSubtle, lineWidth: 1)
                )

            if !suggestedDirectories.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array(suggestedDirectories.enumerated()), id: \.element) { index, dir in
                        let isSelected = workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines) == dir
                        Button {
                            Haptics.selection()
                            workingDirectory = dir
                        } label: {
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(Self.folderTitle(dir))
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(isSelected ? theme.primaryBright : theme.textEmphasis)
                                        .lineLimit(1)
                                    Text(ConversationsStore.shortenHomePath(dir))
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(theme.textMuted)
                                        .lineLimit(1)
                                }
                                Spacer()
                                if isSelected {
                                    Image(systemName: "checkmark")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(theme.primaryBright)
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .frame(minHeight: 44)
                            .background(isSelected ? theme.primarySoft : Color.clear)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .overlay(alignment: .bottom) {
                            if index < suggestedDirectories.count - 1 {
                                HairlineDivider()
                            }
                        }
                    }
                }
                .background(theme.elevSurface1, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
    }

    private var actionBar: some View {
        HStack(spacing: 10) {
            Button {
                dismiss()
            } label: {
                Text("Cancel")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(theme.textBright)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(theme.elevSurface1, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(isCreating)

            Button {
                create()
            } label: {
                Group {
                    if isCreating {
                        ProgressView()
                            .controlSize(.small)
                            .tint(theme.textOnAccent)
                    } else {
                        Text("Create")
                            .font(.subheadline.weight(.semibold))
                    }
                }
                .foregroundStyle(canCreate ? theme.textOnAccent : theme.textMuted)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(
                    canCreate ? theme.primaryBright : theme.elevSurface1,
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                )
            }
            .buttonStyle(.plain)
            .disabled(!canCreate)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .overlay(alignment: .top) {
            HairlineDivider()
        }
        .background(theme.paneRaised)
    }

    private func create() {
        let trimmedDir = workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedDir.isEmpty else { return }

        isCreating = true
        errorMessage = nil

        let trimmedProvider = selectedProviderId.trimmingCharacters(in: .whitespacesAndNewlines)
        let providerId = trimmedProvider.isEmpty ? (providers.first?.id ?? ModelConfigOptions.defaultProviderId) : trimmedProvider
        let config = ModelConfigOptions.resolvedConfig(
            initial: ConversationConfig(provider: providerId),
            providerId: providerId,
            modelId: selectedModelId,
            isExactPinned: isExactPinned,
            reasoning: ModelConfigOptions.normalizedReasoning(from: selectedReasoning)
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
