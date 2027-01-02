import BuddiesWire
import SwiftUI

// Pattern: one-type-source (docs/patterns.md#one-type-source)
// Pure picker options and state transitions mirroring `client/src/views/config/config-options.ts`,
// shared by `ModelConfigSheet` and `NewConversationSheet` so every native surface stays aligned
// with web and mobile-web `ConversationConfigPicker` / `ChannelModelPicker`.
public enum ModelConfigOptions {
    public struct Choice: Equatable, Identifiable, Sendable {
        public enum Availability: Equatable, Sendable {
            case available
            case unavailable
        }

        public let id: String
        public let label: String
        public let meta: String?
        public let selected: Bool
        public let availability: Availability
        public let next: ConversationConfig

        public init(
            id: String,
            label: String,
            meta: String? = nil,
            selected: Bool,
            availability: Availability = .available,
            next: ConversationConfig
        ) {
            self.id = id
            self.label = label
            self.meta = meta
            self.selected = selected
            self.availability = availability
            self.next = next
        }
    }

    public static let defaultProviderId = "claude"

    /// Each family's newest model, plus any explicitly kept ids (provider default, saved pick).
    public static func listedModels(
        for provider: CatalogProvider?,
        keep: [String?]
    ) -> [CatalogModel] {
        guard let provider else { return [] }
        let kept = Set(keep.compactMap { $0 }.filter { !$0.isEmpty })
        return provider.models.filter { $0.supersededBy == nil || kept.contains($0.id) }
    }

    /// True when the thinking slider should hide interior labels so stops never overlap on phones
    /// (matches web `ConversationConfigPicker.css`: `.config-picker__slider-stops:has(:nth-child(6))`).
    public static func usesCompactStopLabels(choiceCount: Int) -> Bool {
        choiceCount >= 6
    }

    /// Providers allowed by MCP and caller-supplied filters.
    public static func visibleProviders(
        from providers: [CatalogProvider],
        requiresMcpSupport: Bool = false,
        providerFilter: ((CatalogProvider) -> Bool)? = nil
    ) -> [CatalogProvider] {
        providers.filter { provider in
            if requiresMcpSupport && !provider.supportsRequiredMcp { return false }
            if let providerFilter, !providerFilter(provider) { return false }
            return true
        }
    }

    /// True when Apply should be enabled: offline catalogs allow custom ids; loaded catalogs
    /// require a visible/supported provider unless the harness is locked.
    public static func canApply(
        providerId: String,
        providers: [CatalogProvider],
        visibleProviders: [CatalogProvider],
        lockedProviderId: String?
    ) -> Bool {
        let trimmed = (lockedProviderId ?? providerId).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if providers.isEmpty || lockedProviderId != nil { return true }
        return visibleProviders.contains(where: { $0.id == trimmed })
    }

    /// Visible harness choices. Switching harnesses resets model and reasoning to `.default`.
    /// A saved provider missing from `visibleProviders` (whether unsupported or uninstalled)
    /// stays visible as an `.unavailable` tile so Apply never submits a cross-provider mismatch.
    public static func providerChoices(
        current: ConversationConfig,
        providers: [CatalogProvider],
        visibleProviders: [CatalogProvider]
    ) -> [Choice] {
        let defaultId = providers.contains(where: { $0.id == defaultProviderId })
            ? defaultProviderId
            : providers.first?.id
        var choices = visibleProviders.map { provider in
            let isSelected = provider.id == current.provider
            let next = isSelected
                ? current
                : ConversationConfig(provider: provider.id, model: .default, reasoning: .default)
            return Choice(
                id: provider.id,
                label: provider.displayName,
                meta: provider.id == defaultId ? "default" : nil,
                selected: isSelected,
                availability: .available,
                next: next
            )
        }
        let trimmedCurrent = current.provider.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedCurrent.isEmpty, !visibleProviders.contains(where: { $0.id == trimmedCurrent }) {
            let saved = providers.first(where: { $0.id == trimmedCurrent })
            let label = saved.map { "\($0.displayName) (unsupported)" } ?? "\(trimmedCurrent) (unavailable)"
            choices.append(
                Choice(
                    id: trimmedCurrent,
                    label: label,
                    meta: nil,
                    selected: true,
                    availability: .unavailable,
                    next: current
                )
            )
        }
        return choices
    }

    /// Model choices for `provider` with the provider's default folded inline (`meta: "default"`).
    public static func modelChoices(
        current: ConversationConfig,
        provider: CatalogProvider?
    ) -> [Choice] {
        guard let provider else { return [] }
        let savedId: String? = switch current.model {
        case .default: nil
        case let .explicit(modelId, _): modelId
        }
        var choices: [Choice] = []

        if let savedId, !provider.supportsDynamicModels, !provider.models.contains(where: { $0.id == savedId }) {
            choices.append(
                Choice(
                    id: "explicit:\(savedId)",
                    label: "\(savedId) (unavailable)",
                    meta: nil,
                    selected: true,
                    availability: .unavailable,
                    next: current
                )
            )
        }

        for model in listedModels(for: provider, keep: [provider.defaultModelId, savedId]) {
            let isDefault = (model.id == provider.defaultModelId)
            let isSelected = (savedId == model.id) || (isDefault && savedId == nil)
            let meta: String?
            if isDefault {
                meta = "default"
            } else if model.supersededBy != nil {
                meta = "older"
            } else {
                meta = nil
            }
            let nextModel: ModelSelection
            if isSelected, savedId == model.id {
                // Re-tapping the already saved model keeps its exact pin flag untouched.
                nextModel = current.model
            } else if isDefault {
                nextModel = .default
            } else {
                nextModel = .explicit(modelId: model.id, exact: nil)
            }
            choices.append(
                Choice(
                    id: "explicit:\(model.id)",
                    label: model.displayName,
                    meta: meta,
                    selected: isSelected,
                    availability: .available,
                    next: ConversationConfig(
                        provider: provider.id,
                        model: nextModel,
                        reasoning: isSelected ? current.reasoning : .default
                    )
                )
            )
        }
        return choices
    }

    /// Thinking-effort choices for the active model (`Auto` + every catalog effort verbatim).
    /// Returns an empty array when the model has no reasoning options and no explicit effort is set.
    public static func thinkingChoices(
        current: ConversationConfig,
        provider: CatalogProvider?
    ) -> [Choice] {
        let modelId: String? = switch current.model {
        case .default: provider?.defaultModelId
        case let .explicit(id, _): id
        }
        let reasoning = provider?.models.first(where: { $0.id == modelId })?.reasoning
        if reasoning == nil {
            if case .explicit = current.reasoning {
                // Keep going so the unavailable saved value stays visible and resettable.
            } else {
                return []
            }
        }
        let levels = reasoning?.levels ?? []
        let defaultEffort = reasoning?.defaultEffort
        let defaultKey = defaultEffort.map { "explicit:\($0)" } ?? "disabled"

        func makeChoice(
            id: String,
            label: String,
            selection: ReasoningSelection,
            availability: Choice.Availability = .available
        ) -> Choice {
            let folded = (id == defaultKey)
            let isSelected: Bool = switch current.reasoning {
            case .default: folded
            case .disabled: id == "disabled"
            case let .explicit(effort): id == "explicit:\(effort)"
            }
            return Choice(
                id: id,
                label: label,
                meta: folded ? "default" : nil,
                selected: isSelected,
                availability: availability,
                next: ConversationConfig(
                    provider: current.provider,
                    model: current.model,
                    reasoning: folded ? .default : selection
                )
            )
        }

        var choices: [Choice] = [makeChoice(id: "disabled", label: "Auto", selection: .disabled)]
        for effort in levels {
            choices.append(
                makeChoice(id: "explicit:\(effort)", label: effort, selection: .explicit(effort: effort))
            )
        }
        if case let .explicit(effort) = current.reasoning, !levels.contains(effort) {
            choices.append(
                makeChoice(
                    id: "explicit:\(effort)",
                    label: "\(effort) (unavailable)",
                    selection: .explicit(effort: effort),
                    availability: .unavailable
                )
            )
        }
        return choices
    }

    /// Returns the explicit reasoning effort when the active model no longer offers it.
    public static func unavailableEffort(
        current: ConversationConfig,
        provider: CatalogProvider?
    ) -> String? {
        guard case let .explicit(effort) = current.reasoning else { return nil }
        let modelId: String? = switch current.model {
        case .default: provider?.defaultModelId
        case let .explicit(id, _): id
        }
        let levels = provider?.models.first(where: { $0.id == modelId })?.reasoning?.levels ?? []
        return levels.contains(effort) ? nil : effort
    }

    /// Builds the outgoing config while preserving an untouched `initial.model` byte for byte
    /// (`exact: false` rewritten as `nil` otherwise reads as a model change and starts a new DM).
    public static func resolvedConfig(
        initial: ConversationConfig,
        providerId: String,
        modelId: String,
        isExactPinned: Bool,
        reasoning: ReasoningSelection
    ) -> ConversationConfig {
        let trimmedProvider = providerId.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedModel = modelId.trimmingCharacters(in: .whitespacesAndNewlines)
        var modelSelection: ModelSelection = trimmedModel.isEmpty
            ? .default
            : .explicit(modelId: trimmedModel, exact: isExactPinned ? true : nil)
        if initial.provider == trimmedProvider,
           case let .explicit(id, exact) = initial.model,
           id == trimmedModel,
           (exact == true) == isExactPinned
        {
            modelSelection = initial.model
        }
        return ConversationConfig(
            provider: trimmedProvider,
            model: modelSelection,
            reasoning: reasoning
        )
    }

    /// Builds a `ReasoningSelection` from the thinking slider choice list, falling back cleanly
    /// when a custom text value is entered for an offline/unknown provider.
    public static func normalizedReasoning(from selection: ReasoningSelection) -> ReasoningSelection {
        if case let .explicit(effort) = selection {
            let trimmed = effort.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? .default : .explicit(effort: trimmed)
        }
        return selection
    }

    /// Builds the initial picker state from a saved config.
    public static func initialFields(
        from config: ConversationConfig,
        lockedProviderId: String?
    ) -> (providerId: String, modelId: String, isExactPinned: Bool, reasoning: ReasoningSelection) {
        let trimmedLock = lockedProviderId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let providerId = (trimmedLock?.isEmpty == false) ? trimmedLock! : config.provider
        let modelId: String
        let isExactPinned: Bool
        switch config.model {
        case .default:
            modelId = ""
            isExactPinned = false
        case let .explicit(id, exact):
            modelId = id
            isExactPinned = (exact == true)
        }
        return (providerId, modelId, isExactPinned, config.reasoning)
    }
}

/// Shared visual Harness / Model / Thinking picker matching desktop and mobile-web
/// `ConversationConfigPicker` / `ChannelModelPicker` (`f0b2100`):
/// - 3-column wrapping Harness tile grid with `default` hints inside each tile
/// - Full-width tappable Model rows with trailing checkmarks + custom model ID when supported
/// - Stepped Thinking slider with live active label, phone-safe stop labels, and read-only
///   unavailable-effort banner so slider bounds never shrink mid-drag
public struct ConversationConfigPickerView: View {
    @Environment(\.buddiesTheme) private var theme

    @Binding public var providerId: String
    @Binding public var modelId: String
    @Binding public var isExactPinned: Bool
    @Binding public var reasoning: ReasoningSelection

    public let providers: [CatalogProvider]
    public var providerFilter: ((CatalogProvider) -> Bool)?
    public var requiresMcpSupport: Bool
    public var lockedProviderId: String?

    @State private var customEffortText: String = ""

    public init(
        providerId: Binding<String>,
        modelId: Binding<String>,
        isExactPinned: Binding<Bool>,
        reasoning: Binding<ReasoningSelection>,
        providers: [CatalogProvider],
        providerFilter: ((CatalogProvider) -> Bool)? = nil,
        requiresMcpSupport: Bool = false,
        lockedProviderId: String? = nil
    ) {
        self._providerId = providerId
        self._modelId = modelId
        self._isExactPinned = isExactPinned
        self._reasoning = reasoning
        self.providers = providers
        self.providerFilter = providerFilter
        self.requiresMcpSupport = requiresMcpSupport
        self.lockedProviderId = lockedProviderId
        if case let .explicit(effort) = reasoning.wrappedValue {
            self._customEffortText = State(initialValue: effort)
        }
    }

    private var currentConfig: ConversationConfig {
        ConversationConfig(
            provider: lockedProviderId ?? providerId,
            model: modelId.isEmpty ? .default : .explicit(modelId: modelId, exact: isExactPinned ? true : nil),
            reasoning: reasoning
        )
    }

    private var visibleProviders: [CatalogProvider] {
        ModelConfigOptions.visibleProviders(
            from: providers,
            requiresMcpSupport: requiresMcpSupport,
            providerFilter: providerFilter
        )
    }

    private var activeProvider: CatalogProvider? {
        let id = lockedProviderId ?? providerId
        return providers.first(where: { $0.id == id })
    }

    private var activeModel: CatalogModel? {
        guard let provider = activeProvider else { return nil }
        let id = modelId.isEmpty ? provider.defaultModelId : modelId
        return provider.models.first(where: { $0.id == id })
    }

    private var wellBackground: Color {
        theme.bgDarkest.opacity(theme.isLight ? 0.55 : 0.65)
    }

    private var activeAutoLatestLabel: String {
        guard let provider = activeProvider else { return "auto-latest" }
        let target: CatalogModel?
        if let supersededId = activeModel?.supersededBy {
            target = provider.models.first(where: { $0.id == supersededId })
        } else {
            target = activeModel
        }
        let family = target.map { MentionReplyChoice.familyName(of: $0.displayName) } ?? ""
        return family.isEmpty ? "auto-latest" : "auto-latest \(family)"
    }

    private var modelFooterHint: String? {
        guard activeProvider != nil else { return nil }
        guard !modelId.isEmpty else {
            guard let provider = activeProvider else { return nil }
            let defaultName = activeModel?.displayName ?? provider.defaultModelId
            return "Runs \(defaultName) (\(activeAutoLatestLabel))."
        }
        let display = activeModel?.displayName ?? modelId
        if isExactPinned {
            return "Pinned to exact model \(display)."
        }
        if let supersededId = activeModel?.supersededBy,
           let latest = activeProvider?.models.first(where: { $0.id == supersededId })
        {
            return "Runs \(latest.displayName) (\(activeAutoLatestLabel))."
        }
        return "Follows \(activeAutoLatestLabel) unless pinned."
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            harnessSection
            modelSection
            thinkingSection
        }
    }

    // MARK: - Harness

    private var harnessSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Circle()
                    .fill(theme.providerColor(for: lockedProviderId ?? providerId))
                    .frame(width: 6, height: 6)
                sectionHeader("HARNESS")
            }

            if let lockedProviderId {
                let lockedName = providers.first(where: { $0.id == lockedProviderId })?.displayName ?? lockedProviderId
                HStack(spacing: 8) {
                    Text(lockedName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(theme.textPrimary)
                    Spacer()
                    Image(systemName: "lock.fill")
                        .font(.caption)
                        .foregroundStyle(theme.textSecondary)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 14)
                .frame(minHeight: 44)
                .background(wellBackground, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .accessibilityLabel("\(lockedName), harness locked")

                Text("Harness cannot be switched after a conversation turn has started.")
                    .font(.caption)
                    .foregroundStyle(theme.textSecondary)
            } else if !providers.isEmpty {
                let choices = ModelConfigOptions.providerChoices(
                    current: currentConfig,
                    providers: providers,
                    visibleProviders: visibleProviders
                )
                let columnCount = max(1, min(3, choices.count))
                let columns = Array(repeating: GridItem(.flexible(), spacing: 4), count: columnCount)
                LazyVGrid(columns: columns, spacing: 4) {
                    ForEach(choices) { choice in
                        harnessTile(choice)
                    }
                }
                .padding(4)
                .background(wellBackground, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                if requiresMcpSupport && visibleProviders.isEmpty {
                    Text("No installed harness supports required MCP tools.")
                        .font(.caption)
                        .foregroundStyle(theme.warning)
                }
            } else {
                TextField("Provider ID", text: $providerId)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    #endif
                    .font(BuddiesTheme.monoFont)
                    .foregroundStyle(theme.textPrimary)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 44)
                    .background(wellBackground, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(theme.borderSubtle, lineWidth: 1)
                    )
            }
        }
    }

    private func harnessTile(_ choice: ModelConfigOptions.Choice) -> some View {
        let isDisabled = choice.availability == .unavailable
        return Button {
            guard !isDisabled else { return }
            Haptics.selection()
            applyChoice(choice.next)
        } label: {
            VStack(spacing: 2) {
                Text(choice.label)
                    .font(.footnote.weight(choice.selected ? .semibold : .medium))
                    .foregroundStyle(
                        choice.selected ? theme.primaryBright : (isDisabled ? theme.textMuted : theme.textPrimary)
                    )
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .minimumScaleFactor(0.82)
                if let meta = choice.meta {
                    Text(meta)
                        .font(.caption2)
                        .foregroundStyle(theme.textSecondary)
                        .textCase(.lowercase)
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(
                choice.selected ? theme.primarySoft : Color.clear,
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .accessibilityAddTraits(choice.selected ? [.isSelected] : [])
        .accessibilityLabel(choice.meta.map { "\(choice.label), \($0)" } ?? choice.label)
    }

    // MARK: - Model

    private var modelSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeader("MODEL")

            if let provider = activeProvider {
                let choices = ModelConfigOptions.modelChoices(current: currentConfig, provider: provider)
                VStack(spacing: 2) {
                    ForEach(choices) { choice in
                        modelRow(choice)
                    }

                    if provider.supportsDynamicModels {
                        let customModelBinding = Binding<String>(
                            get: { modelId },
                            set: { newValue in
                                guard newValue != modelId else { return }
                                modelId = newValue
                                isExactPinned = false
                                reasoning = .default
                            }
                        )
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Custom model ID")
                                .font(.caption)
                                .foregroundStyle(theme.textSecondary)
                            TextField("provider/model", text: customModelBinding)
                                #if os(iOS)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                #endif
                                .font(BuddiesTheme.monoFont)
                                .foregroundStyle(theme.textPrimary)
                                .padding(.horizontal, 12)
                                .frame(minHeight: 40)
                                .background(theme.elevSurface1, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .strokeBorder(theme.borderSubtle, lineWidth: 1)
                                )
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                    }
                }
                .padding(4)
                .background(wellBackground, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else if !providers.isEmpty {
                Text("Harness “\(lockedProviderId ?? providerId)” is unavailable. Choose another harness above.")
                    .font(.caption)
                    .foregroundStyle(theme.warning)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(wellBackground, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            } else {
                TextField("Model ID (blank for default)", text: $modelId)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    #endif
                    .font(BuddiesTheme.monoFont)
                    .foregroundStyle(theme.textPrimary)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 44)
                    .background(wellBackground, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(theme.borderSubtle, lineWidth: 1)
                    )
            }

            if activeProvider != nil && !modelId.isEmpty {
                Toggle(isOn: $isExactPinned) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Pin exact model")
                            .font(.subheadline)
                            .foregroundStyle(theme.textPrimary)
                        Text(isExactPinned ? "Exact version pinned" : activeAutoLatestLabel)
                            .font(.caption2)
                            .foregroundStyle(isExactPinned ? theme.textSecondary : theme.primaryBright)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(theme.elevSurface1, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            if let modelFooterHint {
                Text(modelFooterHint)
                    .font(.caption)
                    .foregroundStyle(theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func modelRow(_ choice: ModelConfigOptions.Choice) -> some View {
        let isDisabled = choice.availability == .unavailable
        return Button {
            guard !isDisabled else { return }
            Haptics.selection()
            applyChoice(choice.next)
        } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(choice.label)
                        .font(.subheadline.weight(choice.selected ? .semibold : .medium))
                        .foregroundStyle(
                            choice.selected ? theme.primaryBright : (isDisabled ? theme.textMuted : theme.textPrimary)
                        )
                        .multilineTextAlignment(.leading)
                    if let meta = choice.meta {
                        Text(meta)
                            .font(.caption)
                            .foregroundStyle(theme.textSecondary)
                            .textCase(.lowercase)
                    }
                }
                Spacer(minLength: 8)
                if choice.selected {
                    Image(systemName: "checkmark")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(theme.primaryBright)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background(
                choice.selected ? theme.primarySoft : Color.clear,
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .accessibilityAddTraits(choice.selected ? [.isSelected] : [])
        .accessibilityLabel(choice.meta.map { "\(choice.label), \($0)" } ?? choice.label)
    }

    // MARK: - Thinking

    @ViewBuilder
    private var thinkingSection: some View {
        if let provider = activeProvider {
            let sliderChoices = ModelConfigOptions.thinkingChoices(current: currentConfig, provider: provider)
                .filter { $0.availability == .available }
            let unavailableEffort = ModelConfigOptions.unavailableEffort(current: currentConfig, provider: provider)
            if !sliderChoices.isEmpty || unavailableEffort != nil {
                let selectedIndex = sliderChoices.firstIndex(where: { $0.selected }) ?? 0
                let active = sliderChoices.indices.contains(selectedIndex) ? sliderChoices[selectedIndex] : nil
                let sliderBinding = Binding<Double>(
                    get: { Double(selectedIndex) },
                    set: { newValue in
                        guard !sliderChoices.isEmpty else { return }
                        let idx = min(max(0, Int(newValue.rounded())), sliderChoices.count - 1)
                        let choice = sliderChoices[idx]
                        guard unavailableEffort != nil || idx != selectedIndex else { return }
                        Haptics.selection()
                        reasoning = choice.next.reasoning
                    }
                )
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .firstTextBaseline) {
                        sectionHeader("THINKING")
                        Spacer()
                        if let unavailableEffort {
                            HStack(spacing: 4) {
                                Text(unavailableEffort)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(theme.warning)
                                Text("· unavailable")
                                    .font(.caption)
                                    .foregroundStyle(theme.textSecondary)
                            }
                        } else if let active {
                            HStack(spacing: 4) {
                                Text(active.label)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(theme.primaryBright)
                                if let meta = active.meta {
                                    Text("· \(meta)")
                                        .font(.caption)
                                        .foregroundStyle(theme.textSecondary)
                                }
                            }
                        }
                    }

                    if sliderChoices.count >= 2 {
                        Slider(
                            value: sliderBinding,
                            in: 0...Double(sliderChoices.count - 1),
                            step: 1
                        )
                        .tint(theme.primary)
                        .accessibilityLabel("Thinking level")
                        .accessibilityValue(
                            unavailableEffort.map { "\($0), unavailable" }
                                ?? active.map { choice in
                                    choice.meta.map { "\(choice.label), \($0)" } ?? choice.label
                                }
                                ?? ""
                        )
                    }

                    if let unavailableEffort {
                        HStack {
                            Text("Saved level “\(unavailableEffort)” is unavailable for this model.")
                                .font(.caption)
                                .foregroundStyle(theme.warning)
                            Spacer(minLength: 8)
                            Button("Use Auto") {
                                Haptics.selection()
                                reasoning = .disabled
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(theme.primaryBright)
                            .buttonStyle(.plain)
                        }
                    }

                    let compactStops = ModelConfigOptions.usesCompactStopLabels(choiceCount: sliderChoices.count)
                    HStack {
                        ForEach(Array(sliderChoices.enumerated()), id: \.element.id) { index, choice in
                            let isBound = index == 0 || index == sliderChoices.count - 1
                            if !compactStops || isBound {
                                Text(choice.label)
                                    .font(.caption2.weight(choice.selected ? .semibold : .regular))
                                    .foregroundStyle(choice.selected ? theme.primaryBright : theme.textSecondary)
                                    .lineLimit(1)
                                if index < sliderChoices.count - 1 {
                                    Spacer(minLength: 4)
                                }
                            }
                        }
                    }
                }
            }
        } else if providers.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                sectionHeader("THINKING")
                TextField("Effort value (blank for default)", text: $customEffortText)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    #endif
                    .font(BuddiesTheme.monoFont)
                    .foregroundStyle(theme.textPrimary)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 44)
                    .background(wellBackground, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(theme.borderSubtle, lineWidth: 1)
                    )
                    .onChange(of: customEffortText) { _, newValue in
                        let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                        reasoning = trimmed.isEmpty ? .default : .explicit(effort: trimmed)
                    }
            }
        }
    }

    private func sectionHeader(_ text: String) -> some View {
        Text(text)
            .font(BuddiesTheme.sectionLabelFont)
            .foregroundStyle(theme.textSecondary)
    }

    private func applyChoice(_ next: ConversationConfig) {
        if lockedProviderId == nil {
            providerId = next.provider
        }
        switch next.model {
        case .default:
            modelId = ""
            isExactPinned = false
        case let .explicit(id, exact):
            modelId = id
            isExactPinned = (exact == true)
        }
        reasoning = next.reasoning
    }
}

/// The one provider / model / reasoning picker sheet: a conversation's Model Settings,
/// a mention chip's reply model, and retry-with-model all open it. It mirrors mobile-web
/// `ChannelModelPicker` (`f0b2100`): scrolling visual options and a sticky bottom action bar
/// that stays reachable above the keyboard.
struct ModelConfigSheet: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.dismiss) private var dismiss

    let title: String
    let initial: ConversationConfig
    let providers: [CatalogProvider]
    /// Shown above the options, e.g. a saved config the catalog can no longer resolve.
    var status: String? = nil
    /// Optional provider predicate (e.g. `supportsRequiredMcp` for Buddy turns).
    var providerFilter: ((CatalogProvider) -> Bool)? = nil
    /// When true, restricts selectable providers to those reporting `supportsRequiredMcp`.
    var requiresMcpSupport: Bool = false
    /// When set, locks provider/harness switching (e.g. after a conversation turn has started).
    var lockedProviderId: String? = nil
    /// Optional footer note explaining the scope of this change.
    var note: String? = nil
    /// Label for the reset button when `onReset` is supplied.
    var resetTitle: String = "Use the thread’s model"
    /// Set when there is a choice to undo: drops it and closes.
    var onReset: (() -> Void)? = nil
    let onApply: (ConversationConfig) async throws -> Void

    init(
        title: String,
        initial: ConversationConfig,
        providers: [CatalogProvider],
        status: String? = nil,
        providerFilter: ((CatalogProvider) -> Bool)? = nil,
        requiresMcpSupport: Bool = false,
        lockedProviderId: String? = nil,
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
        self.requiresMcpSupport = requiresMcpSupport
        let trimmedLock = lockedProviderId?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.lockedProviderId = (trimmedLock?.isEmpty == false) ? trimmedLock : nil
        self.note = note
        self.resetTitle = resetTitle
        self.onReset = onReset
        self.onApply = onApply

        // Hydrate @State in init (not onAppear) so non-Claude saved models and efforts are preserved.
        let fields = ModelConfigOptions.initialFields(from: initial, lockedProviderId: self.lockedProviderId)
        self._selectedProviderId = State(initialValue: fields.providerId)
        self._selectedModelId = State(initialValue: fields.modelId)
        self._isExactPinned = State(initialValue: fields.isExactPinned)
        self._selectedReasoning = State(initialValue: fields.reasoning)
    }

    @State private var selectedProviderId: String
    @State private var selectedModelId: String
    @State private var isExactPinned: Bool
    @State private var selectedReasoning: ReasoningSelection
    @State private var isSaving: Bool = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if let errorMessage {
                            InlineErrorCard(message: errorMessage)
                        }

                        if let status {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("CURRENT STATUS")
                                    .font(BuddiesTheme.sectionLabelFont)
                                    .foregroundStyle(theme.danger)
                                InlineErrorCard(message: status)
                            }
                        }

                        ConversationConfigPickerView(
                            providerId: $selectedProviderId,
                            modelId: $selectedModelId,
                            isExactPinned: $isExactPinned,
                            reasoning: $selectedReasoning,
                            providers: providers,
                            providerFilter: providerFilter,
                            requiresMcpSupport: requiresMcpSupport,
                            lockedProviderId: lockedProviderId
                        )

                        if let note {
                            Text(note)
                                .font(.caption)
                                .foregroundStyle(theme.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        if let onReset {
                            Button {
                                onReset()
                                dismiss()
                            } label: {
                                Text(resetTitle)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(theme.primaryBright)
                                    .frame(maxWidth: .infinity, minHeight: 44)
                                    .background(theme.elevSurface1, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .accessibilityHint("Discards this unsent model change")
                        }
                    }
                    .padding(16)
                }
                .scrollDismissesKeyboard(.interactively)

                actionBar
            }
            .buddiesPane(.raised)
            .navigationTitle(title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            #if os(macOS)
            .frame(minWidth: 420, minHeight: 420)
            #endif
            .interactiveDismissDisabled(isSaving)
        }
        .environment(\.buddiesTheme, theme)
        .preferredColorScheme(theme.colorScheme)
        .tint(theme.primary)
        .presentationBackground(theme.paneRaised)
    }

    private var actionBar: some View {
        let visibleProviders = ModelConfigOptions.visibleProviders(
            from: providers,
            requiresMcpSupport: requiresMcpSupport,
            providerFilter: providerFilter
        )
        let canApply = !isSaving && ModelConfigOptions.canApply(
            providerId: selectedProviderId,
            providers: providers,
            visibleProviders: visibleProviders,
            lockedProviderId: lockedProviderId
        )
        return HStack(spacing: 10) {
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
            .disabled(isSaving)

            Button {
                apply()
            } label: {
                Group {
                    if isSaving {
                        ProgressView()
                            .controlSize(.small)
                            .tint(theme.textOnAccent)
                    } else {
                        Text("Apply")
                            .font(.subheadline.weight(.semibold))
                    }
                }
                .foregroundStyle(canApply ? theme.textOnAccent : theme.textMuted)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(
                    canApply ? theme.primaryBright : theme.elevSurface1,
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                )
            }
            .buttonStyle(.plain)
            .disabled(!canApply)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .overlay(alignment: .top) {
            HairlineDivider()
        }
        .background(theme.paneRaised)
    }

    private func apply() {
        isSaving = true
        errorMessage = nil

        let config = ModelConfigOptions.resolvedConfig(
            initial: initial,
            providerId: lockedProviderId ?? selectedProviderId,
            modelId: selectedModelId,
            isExactPinned: isExactPinned,
            reasoning: ModelConfigOptions.normalizedReasoning(from: selectedReasoning)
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
