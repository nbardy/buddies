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
    /// Optional provider predicate (e.g. `supportsRequiredMcp` for Buddy turns).
    var providerFilter: ((CatalogProvider) -> Bool)? = nil
    /// Optional footer note explaining the scope of this change.
    var note: String? = nil
    /// Label for the reset button when `onReset` is supplied.
    var resetTitle: String = "Use the thread’s model"
    /// Set when there is a choice to undo: drops it and closes.
    var onReset: (() -> Void)? = nil
    let onApply: (ConversationConfig) async throws -> Void

    // Explicit: the private @State storage would make the memberwise init private.
    init(
        title: String,
        initial: ConversationConfig,
        providers: [CatalogProvider],
        status: String? = nil,
        providerFilter: ((CatalogProvider) -> Bool)? = nil,
        note: String? = nil,
        resetTitle: String = "Use the thread’s model",
        onReset: (() -> Void)? = nil,
        onApply: @escaping (ConversationConfig) async throws -> Void
    ) {
        self.title = title
        self.initial = initial
        self.providers = providers
        self.status = status
        self.providerFilter = providerFilter
        self.note = note
        self.resetTitle = resetTitle
        self.onReset = onReset
        self.onApply = onApply

        // Initialize @State in init (not onAppear): the onChange resets must only see user edits.
        // Hydrating on appear cleared a non-Claude config's saved model and effort.
        let modelId: String
        let exactPinned: Bool
        switch initial.model {
        case .default:
            modelId = ""
            exactPinned = false
        case let .explicit(id, exact):
            modelId = id
            exactPinned = (exact == true)
        }
        let mode: ReasoningModeChoice
        let effort: String
        switch initial.reasoning {
        case .default:
            mode = .default
            effort = ""
        case .disabled:
            mode = .disabled
            effort = ""
        case let .explicit(value):
            mode = .explicit
            effort = value
        }
        self._selectedProviderId = State(initialValue: initial.provider)
        self._selectedModelId = State(initialValue: modelId)
        self._isExactPinned = State(initialValue: exactPinned)
        self._reasoningMode = State(initialValue: mode)
        self._selectedEffort = State(initialValue: effort)
    }

    @State private var selectedProviderId: String
    @State private var selectedModelId: String
    @State private var isExactPinned: Bool
    @State private var reasoningMode: ReasoningModeChoice
    @State private var selectedEffort: String
    @State private var isSaving: Bool = false
    @State private var errorMessage: String?

    private enum ReasoningModeChoice: String, CaseIterable, Identifiable {
        case `default` = "Default"
        case disabled = "Disabled"
        case explicit = "Custom"

        var id: String { rawValue }
    }

    private var visibleProviders: [CatalogProvider] {
        providerFilter.map { providers.filter($0) } ?? providers
    }

    private var activeProvider: CatalogProvider? {
        providers.first(where: { $0.id == selectedProviderId }) ?? visibleProviders.first ?? providers.first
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

    private var modelFooterHint: String? {
        guard !selectedModelId.isEmpty else { return nil }
        let display = activeModel?.displayName ?? selectedModelId
        if isExactPinned {
            return "Pinned to \(display)."
        }
        if let supersededId = activeModel?.supersededBy,
           let latest = activeProvider?.models.first(where: { $0.id == supersededId })
        {
            let family = MentionReplyChoice.familyName(of: latest.displayName)
            return "Runs \(latest.displayName) (auto-latest\(family.isEmpty ? "" : " \(family)"))."
        }
        return "Auto-updates to newer models in this family unless pinned."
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
                    if !visibleProviders.isEmpty {
                        Picker("Provider", selection: $selectedProviderId) {
                            ForEach(visibleProviders) { provider in
                                Text(provider.displayName).tag(provider.id)
                            }
                            if let current = providers.first(where: { $0.id == selectedProviderId }),
                               !visibleProviders.contains(where: { $0.id == current.id })
                            {
                                Text("\(current.displayName) (unsupported)").tag(current.id)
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
                        .onChange(of: selectedModelId) { oldId, newId in
                            if oldId != newId {
                                isExactPinned = false
                            }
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

                    if !selectedModelId.isEmpty {
                        Toggle("Pin exact model", isOn: $isExactPinned)
                            .foregroundStyle(theme.textPrimary)
                            .listRowBackground(theme.elevSurface1)
                    }
                } header: {
                    Text("MODEL")
                        .font(BuddiesTheme.sectionLabelFont)
                        .foregroundStyle(theme.textSecondary)
                } footer: {
                    if let modelFooterHint {
                        Text(modelFooterHint)
                            .font(.caption)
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

                if let note {
                    Section {
                        Text(note)
                            .font(.caption)
                            .foregroundStyle(theme.textSecondary)
                            .listRowBackground(Color.clear)
                    }
                }

                if let onReset {
                    Section {
                        Button(resetTitle) {
                            onReset()
                            dismiss()
                        }
                        .foregroundStyle(theme.primary)
                        .accessibilityHint("Discards this unsent model change")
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
            .interactiveDismissDisabled(isSaving)
        }
        .environment(\.buddiesTheme, theme)
        .preferredColorScheme(theme.colorScheme)
        .tint(theme.primary)
        .presentationBackground(theme.paneRaised)
    }

    private func apply() {
        isSaving = true
        errorMessage = nil

        let trimmedProvider = selectedProviderId.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedModel = selectedModelId.trimmingCharacters(in: .whitespacesAndNewlines)
        var modelSelection: ModelSelection = trimmedModel.isEmpty
            ? .default
            : .explicit(modelId: trimmedModel, exact: isExactPinned ? true : nil)
        // Send an untouched model back byte for byte: `exact: false` rewritten as nil reads as a
        // model change, which starts a fresh DM.
        if initial.provider == trimmedProvider,
           case let .explicit(id, exact) = initial.model, id == trimmedModel, (exact == true) == isExactPinned {
            modelSelection = initial.model
        }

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
