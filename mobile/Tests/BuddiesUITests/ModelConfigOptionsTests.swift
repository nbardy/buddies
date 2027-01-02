import BuddiesUI
import BuddiesWire
import Testing

@Suite("ModelConfigOptions")
struct ModelConfigOptionsTests {
    private static let claude = CatalogProvider(
        id: "claude",
        displayName: "Claude Code",
        shortName: "Claude",
        models: [
            CatalogModel(
                id: "claude-sonnet-4-5",
                displayName: "Claude Sonnet 4.5",
                reasoning: ModelReasoning(levels: ["low", "high"], defaultEffort: "high"),
                supersededBy: "claude-sonnet-5"
            ),
            CatalogModel(
                id: "claude-sonnet-5",
                displayName: "Claude Sonnet 5",
                reasoning: ModelReasoning(levels: ["low", "medium", "high"], defaultEffort: "high")
            ),
            CatalogModel(
                id: "claude-opus-5",
                displayName: "Claude Opus 5",
                reasoning: ModelReasoning(levels: ["medium", "high"], defaultEffort: "high")
            ),
        ],
        defaultModelId: "claude-sonnet-5",
        supportsRequiredMcp: true
    )

    private static let gemini = CatalogProvider(
        id: "gemini",
        displayName: "Gemini",
        shortName: "Gemini",
        models: [
            CatalogModel(
                id: "gemini-helium",
                displayName: "Gemini Helium",
                reasoning: ModelReasoning(levels: ["low", "medium", "high"], defaultEffort: "medium")
            ),
        ],
        defaultModelId: "gemini-helium",
        supportsRequiredMcp: true
    )

    private static let cursor = CatalogProvider(
        id: "cursor",
        displayName: "Cursor",
        shortName: "Cursor",
        models: [
            CatalogModel(id: "grok-4.7-fast", displayName: "Grok 4.7 Fast"),
            CatalogModel(
                id: "sonnet-5.6",
                displayName: "Sonnet 5.6",
                reasoning: ModelReasoning(levels: ["low", "medium", "high"], defaultEffort: "medium")
            ),
            CatalogModel(
                id: "opus-5.6",
                displayName: "Opus 5.6",
                reasoning: ModelReasoning(levels: ["low", "medium", "high"], defaultEffort: "high")
            ),
        ],
        defaultModelId: "sonnet-5.6",
        supportsRequiredMcp: true
    )

    private static let codex = CatalogProvider(
        id: "codex",
        displayName: "Codex",
        shortName: "Codex",
        models: [
            CatalogModel(
                id: "gpt-6.3-astra",
                displayName: "GPT-6.3 Astra",
                reasoning: ModelReasoning(
                    levels: ["minimal", "low", "medium", "high", "xhigh", "max"],
                    defaultEffort: "medium"
                )
            ),
        ],
        defaultModelId: "gpt-6.3-astra",
        supportsRequiredMcp: true
    )

    @Test("Gemini Helium is selectable and defaults to medium thinking effort")
    func geminiHeliumSelectionAndDefaultEffort() {
        let start = ConversationConfig(provider: "gemini", model: .default, reasoning: .default)
        let models = ModelConfigOptions.modelChoices(current: start, provider: Self.gemini)
        #expect(models.count == 1)
        #expect(models[0].label == "Gemini Helium")
        #expect(models[0].meta == "default")
        #expect(models[0].selected)

        let efforts = ModelConfigOptions.thinkingChoices(current: start, provider: Self.gemini)
        #expect(efforts.map(\.label) == ["Auto", "low", "medium", "high"])
        #expect(efforts.first(where: \.selected)?.label == "medium")
        #expect(efforts.first(where: \.selected)?.meta == "default")
    }

    @Test("Cursor lists Grok 4.7 Fast, Sonnet 5.6 (default), and Opus 5.6")
    func cursorModelsListed() {
        let start = ConversationConfig(provider: "cursor", model: .default, reasoning: .default)
        let models = ModelConfigOptions.modelChoices(current: start, provider: Self.cursor)
        #expect(models.map(\.label) == ["Grok 4.7 Fast", "Sonnet 5.6", "Opus 5.6"])
        #expect(models.first(where: \.selected)?.label == "Sonnet 5.6")
        #expect(models.first(where: \.selected)?.meta == "default")
        // Choosing Grok (no reasoning block) hides the thinking slider cleanly.
        let grok = models[0].next
        #expect(ModelConfigOptions.thinkingChoices(current: grok, provider: Self.cursor).isEmpty)
    }

    @Test("Model list shows each family's newest plus any saved older pick")
    func familyRollupKeepsSavedOlder() {
        let defaultCfg = ConversationConfig(provider: "claude", model: .default, reasoning: .default)
        let defaultModels = ModelConfigOptions.modelChoices(current: defaultCfg, provider: Self.claude)
        #expect(defaultModels.map(\.label) == ["Claude Sonnet 5", "Claude Opus 5"])

        let savedOlder = ConversationConfig(
            provider: "claude",
            model: .explicit(modelId: "claude-sonnet-4-5", exact: true),
            reasoning: .default
        )
        let olderModels = ModelConfigOptions.modelChoices(current: savedOlder, provider: Self.claude)
        #expect(olderModels.map(\.label) == ["Claude Sonnet 4.5", "Claude Sonnet 5", "Claude Opus 5"])
        #expect(olderModels[0].meta == "older")
        #expect(olderModels[0].selected)
        // Re-selecting the saved model preserves `exact: true`.
        #expect(olderModels[0].next.model == .explicit(modelId: "claude-sonnet-4-5", exact: true))
    }

    @Test("Switching providers resets model and reasoning to default")
    func providerSwitchResetsDependentSelections() {
        let initial = ConversationConfig(
            provider: "claude",
            model: .explicit(modelId: "claude-opus-5", exact: true),
            reasoning: .explicit(effort: "high")
        )
        let providers = [Self.claude, Self.gemini, Self.cursor]
        let choices = ModelConfigOptions.providerChoices(
            current: initial,
            providers: providers,
            visibleProviders: providers
        )
        #expect(choices.first(where: { $0.id == "claude" })?.meta == "default")
        let geminiChoice = choices.first(where: { $0.id == "gemini" })
        #expect(geminiChoice?.next == ConversationConfig(provider: "gemini", model: .default, reasoning: .default))
    }

    @Test("Untouched exact: false model selection is preserved byte for byte")
    func preservesExactFalseOnApply() {
        let initial = ConversationConfig(
            provider: "claude",
            model: .explicit(modelId: "claude-opus-5", exact: false),
            reasoning: .default
        )
        let applied = ModelConfigOptions.resolvedConfig(
            initial: initial,
            providerId: "claude",
            modelId: "claude-opus-5",
            isExactPinned: false,
            reasoning: .explicit(effort: "high")
        )
        #expect(applied.model == .explicit(modelId: "claude-opus-5", exact: false))
        #expect(applied.reasoning == .explicit(effort: "high"))
    }

    @Test("Six or more thinking stops use compact boundary labels on phones")
    func compactStopsForAstra() {
        let start = ConversationConfig(provider: "codex", model: .default, reasoning: .default)
        let efforts = ModelConfigOptions.thinkingChoices(current: start, provider: Self.codex)
        #expect(efforts.count == 7) // Auto + 6 levels
        #expect(ModelConfigOptions.usesCompactStopLabels(choiceCount: efforts.count))
        #expect(!ModelConfigOptions.usesCompactStopLabels(choiceCount: 4))
    }

    @Test("Unavailable saved model and effort remain visible as unavailable")
    func unavailableSavedValuesStayVisible() {
        let saved = ConversationConfig(
            provider: "claude",
            model: .explicit(modelId: "claude-removed", exact: true),
            reasoning: .explicit(effort: "turbo")
        )
        let models = ModelConfigOptions.modelChoices(current: saved, provider: Self.claude)
        #expect(models.first?.label == "claude-removed (unavailable)")
        #expect(models.first?.availability == .unavailable)
        #expect(models.first?.selected == true)

        let efforts = ModelConfigOptions.thinkingChoices(current: saved, provider: Self.claude)
        #expect(efforts.last?.label == "turbo (unavailable)")
        #expect(efforts.last?.availability == .unavailable)
        #expect(efforts.last?.selected == true)
        #expect(ModelConfigOptions.unavailableEffort(current: saved, provider: Self.claude) == "turbo")
    }

    @Test("Uninstalled saved provider stays visible as unavailable and disables Apply")
    func uninstalledProviderStaysUnavailableAndBlocksApply() {
        let missing = ConversationConfig(provider: "ghost-cli", model: .default, reasoning: .default)
        let providers = [Self.claude, Self.gemini]
        let choices = ModelConfigOptions.providerChoices(
            current: missing,
            providers: providers,
            visibleProviders: providers
        )
        #expect(choices.last?.id == "ghost-cli")
        #expect(choices.last?.label == "ghost-cli (unavailable)")
        #expect(choices.last?.availability == .unavailable)
        #expect(choices.last?.selected == true)
        #expect(!ModelConfigOptions.canApply(
            providerId: "ghost-cli",
            providers: providers,
            visibleProviders: providers,
            lockedProviderId: nil
        ))
        // Offline catalogs (empty providers list) still allow custom provider IDs.
        #expect(ModelConfigOptions.canApply(
            providerId: "ghost-cli",
            providers: [],
            visibleProviders: [],
            lockedProviderId: nil
        ))
    }

    @Test("Initial fields respect lockedProviderId and preserve explicit selections")
    func initialFieldsWithLock() {
        let config = ConversationConfig(
            provider: "claude",
            model: .explicit(modelId: "claude-opus-5", exact: true),
            reasoning: .explicit(effort: "high")
        )
        let fields = ModelConfigOptions.initialFields(from: config, lockedProviderId: "codex")
        #expect(fields.providerId == "codex")
        #expect(fields.modelId == "claude-opus-5")
        #expect(fields.isExactPinned == true)
        #expect(fields.reasoning == .explicit(effort: "high"))
    }
}
