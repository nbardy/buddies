import BuddiesWire
import SwiftUI

/// The one provider / model / reasoning picker: a conversation's Model Settings and a mention
/// chip's reply model both open it. It edits a copy of `initial` and hands the result to
/// `onApply`; a thrown error stays on the sheet.
struct ModelConfigSheet: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.dismiss) private var dismiss

    let title: String
    let initial: ConversationConfig
    let providers: [CatalogProvider]
    /// Shown above the form, e.g. a saved config the catalog can no longer resolve.
    var status: String? = nil
    /// Shown under the model picker: what applying a different model will do.
    var modelNote: String? = nil
    /// Set when there is a choice to undo: drops it and closes.
    var onReset: (() -> Void)? = nil
    let onApply: (ConversationConfig) async throws -> Void

    // Explicit: the private @State storage would make the memberwise init private.
    init(
        title: String,
        initial: ConversationConfig,
        providers: [CatalogProvider],
        status: String? = nil,
        modelNote: String? = nil,
        onReset: (() -> Void)? = nil,
        onApply: @escaping (ConversationConfig) async throws -> Void
    ) {
        self.title = title
        self.initial = initial
        self.providers = providers
        self.status = status
        self.modelNote = modelNote
        self.onReset = onReset
        self.onApply = onApply
    }

    @State private var selectedProviderId: String = ""
    @State private var selectedModelId: String = ""
    @State private var reasoningMode: ReasoningModeChoice = .default
    @State private var selectedEffort: String = ""
    @State private var isSaving: Bool = false
    @State private var errorMessage: String?

    private enum ReasoningModeChoice: String, CaseIterable, Identifiable {
        case `default` = "Default"
        case disabled = "Disabled"
        case explicit = "Custom"

        var id: String { rawValue }
    }

    // Reset dependent choices only for a user edit. Hydrating a non-Claude config used to clear
    // its saved model and effort on the first render.
    private var providerSelection: Binding<String> {
        Binding(get: { selectedProviderId }, set: { provider in
            guard provider != selectedProviderId else { return }
            selectedProviderId = provider
            selectedModelId = ""
            reasoningMode = .default
            selectedEffort = ""
        })
    }

    private var activeProvider: CatalogProvider? {
        providers.first(where: { $0.id == selectedProviderId }) ?? providers.first
    }

    private var activeModel: CatalogModel? {
        guard let provider = activeProvider else { return nil }
        let id = selectedModelId.isEmpty ? provider.defaultModelId : selectedModelId
        return provider.models.first(where: { $0.id == id })
    }

    /// Each family's newest, plus the default and the current pick (desktop `listedModels`).
    private var listedModels: [CatalogModel] {
        guard let provider = activeProvider else { return [] }
        return provider.models.filter {
            $0.supersededBy == nil || $0.id == selectedModelId || $0.id == provider.defaultModelId
        }
    }

    private var effortLevels: [String] {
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

                if let status {
                    Section {
                        InlineErrorCard(message: status)
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                    } header: {
                        Text("CURRENT STATUS")
                            .font(BuddiesTheme.sectionLabelFont)
                            .foregroundStyle(theme.danger)
                    }
                }

                Section {
                    if !providers.isEmpty {
                        Picker("Provider", selection: providerSelection) {
                            ForEach(providers) { provider in
                                Text(provider.displayName).tag(provider.id)
                            }
                        }
                        .foregroundStyle(theme.textPrimary)
                        .listRowBackground(theme.elevSurface1)
                    } else {
                        TextField("Provider ID", text: providerSelection)
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            #endif
                            .foregroundStyle(theme.textPrimary)
                            .listRowBackground(theme.elevSurface1)
                    }
                } header: {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(theme.providerColor(for: selectedProviderId))
                            .frame(width: 6, height: 6)
                        Text("PROVIDER")
                            .font(BuddiesTheme.sectionLabelFont)
                            .foregroundStyle(theme.textSecondary)
                    }
                }

                Section {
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
                        .onChange(of: selectedModelId) { _, _ in
                            if !effortLevels.contains(selectedEffort) {
                                selectedEffort = effortLevels.first ?? ""
                            }
                        }
                        .listRowBackground(theme.elevSurface1)
                    } else {
                        TextField("Model ID (blank for default)", text: $selectedModelId)
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            #endif
                            .font(BuddiesTheme.monoFont)
                            .foregroundStyle(theme.textPrimary)
                            .listRowBackground(theme.elevSurface1)
                    }
                } header: {
                    Text("MODEL")
                        .font(BuddiesTheme.sectionLabelFont)
                        .foregroundStyle(theme.textSecondary)
                } footer: {
                    if let modelNote {
                        Text(modelNote)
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

                if let onReset {
                    Section {
                        Button("Use the thread’s model") {
                            onReset()
                            dismiss()
                        }
                        .foregroundStyle(theme.primary)
                        .listRowBackground(theme.elevSurface1)
                    }
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .buddiesPane(.raised)
            .navigationTitle(title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                    .foregroundStyle(theme.textSecondary)
                    .disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        apply()
                    } label: {
                        if isSaving {
                            ProgressView()
                                .controlSize(.small)
                                .tint(theme.primary)
                        } else {
                            Text("Apply")
                                .fontWeight(.semibold)
                        }
                    }
                    .disabled(isSaving || selectedProviderId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            #if os(macOS)
            .frame(minWidth: 420, minHeight: 360)
            #endif
            .onAppear {
                load(initial)
            }
            .interactiveDismissDisabled(isSaving)
        }
        .environment(\.buddiesTheme, theme)
        .preferredColorScheme(theme.colorScheme)
        .tint(theme.primary)
        .presentationBackground(theme.paneRaised)
    }

    private func load(_ config: ConversationConfig) {
        selectedProviderId = config.provider

        switch config.model {
        case .default:
            selectedModelId = ""
        case let .explicit(modelId, _):
            selectedModelId = modelId
        }

        switch config.reasoning {
        case .default:
            reasoningMode = .default
            selectedEffort = ""
        case .disabled:
            reasoningMode = .disabled
            selectedEffort = ""
        case let .explicit(effort):
            reasoningMode = .explicit
            selectedEffort = effort
        }
    }

    private func apply() {
        isSaving = true
        errorMessage = nil

        let trimmedProvider = selectedProviderId.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedModel = selectedModelId.trimmingCharacters(in: .whitespacesAndNewlines)
        // Keep a pin (`exact`) on the model the sheet opened with; the form has no pin control.
        var keptExact: Bool?
        if initial.provider == trimmedProvider,
           case let .explicit(initialId, exact) = initial.model, initialId == trimmedModel { keptExact = exact }
        let modelSelection: ModelSelection = trimmedModel.isEmpty
            ? .default
            : .explicit(modelId: trimmedModel, exact: keptExact)

        let reasoningSelection: ReasoningSelection
        switch reasoningMode {
        case .default:
            reasoningSelection = .default
        case .disabled:
            reasoningSelection = .disabled
        case .explicit:
            let trimmedEffort = selectedEffort.trimmingCharacters(in: .whitespacesAndNewlines)
            reasoningSelection = trimmedEffort.isEmpty ? .default : .explicit(effort: trimmedEffort)
        }

        let config = ConversationConfig(
            provider: trimmedProvider,
            model: modelSelection,
            reasoning: reasoningSelection
        )

        Task {
            do {
                try await onApply(config)
                isSaving = false
                Haptics.notification(.success)
                dismiss()
            } catch {
                isSaving = false
                errorMessage = error.localizedDescription
                Haptics.notification(.error)
            }
        }
    }
}
