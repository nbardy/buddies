import BuddiesCore
import BuddiesWire
import Foundation
import Testing

@Suite("Conversation Parity Wave 2")
struct ConversationParityWave2Tests {
    private func makeDefaults() throws -> (UserDefaults, String) {
        let suiteName = "buddies.tests.w2.\(UUID().uuidString.lowercased())"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return (defaults, suiteName)
    }

    private func makeRow(
        id: String = "conv_1",
        kind: RowKind = .chat,
        provider: String = "claude",
        cwd: String = "/Users/alice/git/buddies",
        messageCount: Int = 2,
        run: RunState = .idle
    ) -> ConversationRow {
        ConversationRow(
            id: id,
            kind: kind,
            provider: provider,
            cwd: cwd,
            label: "Test chat",
            createdAt: 1_000,
            activityAt: 2_000,
            messageCount: messageCount,
            run: run,
            done: false
        )
    }

    private func makeDetail(
        id: String = "conv_1",
        row: ConversationRow? = nil,
        config: ConversationConfig,
        resolvedModelId: String? = nil,
        resolvedEffort: String? = nil,
        observedModel: String? = nil,
        queue: [QueuedMessage] = [],
        attempt: TurnAttemptSnapshot? = nil
    ) -> ConversationDetail {
        let resolution: ConfigResolution = if let resolvedModelId {
            .resolved(
                catalogRevision: "rev1",
                value: ResolvedExecutionConfig(
                    provider: config.provider,
                    modelId: resolvedModelId,
                    reasoningEffort: resolvedEffort
                )
            )
        } else {
            .unavailable(
                catalogRevision: "rev1",
                error: ConfigError(code: "missing", message: "missing")
            )
        }
        return ConversationDetail(
            id: id,
            sessionId: "sess_1",
            row: row,
            config: ConversationConfigState(config: config, revision: 1, resolution: resolution),
            queue: queue,
            subAgents: [],
            latestTurn: TurnObservation(observedModel: observedModel),
            latestAttempt: attempt
        )
    }

    // MARK: - NEW Unseen Badge Tracking

    @Test("NEW unseen tracking persists seen indexes and clears on catch-up or deletion")
    @MainActor
    func unseenBadgePersistence() throws {
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(!ConversationsStore.hasUnseenAfter(lastSeen: nil, totalMessages: 5))
        #expect(!ConversationsStore.hasUnseenAfter(lastSeen: 0, totalMessages: 0))
        #expect(!ConversationsStore.hasUnseenAfter(lastSeen: 4, totalMessages: 5))
        #expect(ConversationsStore.hasUnseenAfter(lastSeen: 3, totalMessages: 5))

        let store = ConversationsStore(defaults: defaults)
        store.markMessagesSeen(conversationId: "c1", count: 3)
        #expect(store.seenMessageIndexByConversation["c1"] == 2)

        // Fresh store reads persisted value.
        let reloaded = ConversationsStore(defaults: defaults)
        #expect(reloaded.seenMessageIndexByConversation["c1"] == 2)
    }

    // MARK: - Header Model / Effort / Auto-Latest Labels

    @Test("Header model label trims vendor prefix and shows auto-latest for Buddy models")
    @MainActor
    func headerModelLabelFormatting() {
        let claude = CatalogProvider(
            id: "claude",
            displayName: "Claude",
            shortName: "Claude",
            models: [
                CatalogModel(id: "opus-5", displayName: "Claude Opus 5")
            ],
            defaultModelId: "opus-5"
        )
        let codex = CatalogProvider(
            id: "codex",
            displayName: "Codex",
            shortName: "Codex",
            models: [
                CatalogModel(id: "gpt-6.2-astra", displayName: "GPT-6.2 Astra", supersededBy: "gpt-6.3-astra"),
                CatalogModel(id: "gpt-6.3-astra", displayName: "GPT-6.3 Astra"),
            ],
            defaultModelId: "gpt-6.3-astra"
        )
        let providers = [claude, codex]

        // Trims vendor prefix and capitalizes effort.
        let chatRow = makeRow(kind: .chat, provider: "claude")
        let chatDetail = makeDetail(
            row: chatRow,
            config: ConversationConfig(provider: "claude", model: .explicit(modelId: "opus-5"), reasoning: .explicit(effort: "high")),
            resolvedModelId: "opus-5",
            resolvedEffort: "high"
        )
        let chatHeader = ConversationsStore.headerModelLabel(row: chatRow, detail: chatDetail, providers: providers)
        #expect(chatHeader.model == "Opus 5")
        #expect(chatHeader.effort == "High")
        #expect(!chatHeader.isAutoLatest)
        #expect(chatHeader.compactLabel == "Opus 5 · High")

        // The toolbar has to carry the observed model even without a separate usage row.
        let astra = makeDetail(
            config: ConversationConfig(provider: "codex"),
            resolvedModelId: "gpt-6.2-astra", observedModel: "gpt-6.3-astra"
        )
        let observed = ConversationsStore.headerModelLabel(row: makeRow(kind: .chat, provider: "codex"), detail: astra, providers: providers)
        #expect(observed.compactLabel == "GPT-6.3 Astra")

        // Buddy unpinned superseded model resolves to auto-latest.
        let buddyRow = makeRow(
            kind: .buddy(buddyId: "b1", workspaceId: "w1", visibility: .foreground),
            provider: "codex"
        )
        let buddyDetail = makeDetail(
            row: buddyRow,
            config: ConversationConfig(provider: "codex", model: .explicit(modelId: "gpt-6.2-astra"), reasoning: .disabled),
            resolvedModelId: "gpt-6.3-astra"
        )
        let buddyHeader = ConversationsStore.headerModelLabel(row: buddyRow, detail: buddyDetail, providers: providers)
        #expect(buddyHeader.isAutoLatest)
        #expect(buddyHeader.model == "GPT-6.3 Astra (auto-latest Astra)")
        #expect(buddyHeader.effort == "No reasoning")

        // Buddy pinned model shows (pinned) without auto-latest.
        let pinnedDetail = makeDetail(
            row: buddyRow,
            config: ConversationConfig(provider: "codex", model: .explicit(modelId: "gpt-6.2-astra", exact: true)),
            resolvedModelId: "gpt-6.2-astra"
        )
        let pinnedHeader = ConversationsStore.headerModelLabel(row: buddyRow, detail: pinnedDetail, providers: providers)
        #expect(!pinnedHeader.isAutoLatest)
        #expect(pinnedHeader.model == "GPT-6.2 Astra (pinned)")
    }

    // MARK: - Active-Turn Pre-Stream Detection

    @Test("Active turn detection treats pre-stream sending queue item as active")
    @MainActor
    func activeTurnPreStreamDetection() {
        let idleRow = makeRow(run: .idle)
        let runningRow = makeRow(run: .running)
        let streamingRow = makeRow(run: .streaming)
        let queuedRow = makeRow(run: .queued)

        let pending = QueuedMessage(
            id: "q1",
            content: "waiting",
            queuedAt: FlexibleTimestamp(Date()),
            status: .pending
        )
        let sending = QueuedMessage(
            id: "q2",
            content: "starting now",
            queuedAt: FlexibleTimestamp(Date()),
            status: .sending
        )

        #expect(!ConversationsStore.hasActiveTurn(row: idleRow, queue: []))
        #expect(!ConversationsStore.hasActiveTurn(row: idleRow, queue: [pending]))
        #expect(ConversationsStore.hasActiveTurn(row: idleRow, queue: [sending]))
        #expect(ConversationsStore.hasActiveTurn(row: nil, queue: [sending]))
        #expect(ConversationsStore.hasActiveTurn(row: runningRow, queue: []))
        #expect(ConversationsStore.hasActiveTurn(row: streamingRow, queue: []))
        #expect(ConversationsStore.hasActiveTurn(row: queuedRow, queue: []))
    }

    // MARK: - Full Transcript & Fork Draft Formatting

    @Test("Full transcript and fork draft format header, roles, and structured parts")
    @MainActor
    func transcriptAndForkDraftFormatting() {
        let row = makeRow(id: "conv_abc", provider: "codex", cwd: "/Users/alice/git/buddies")
        let detail = makeDetail(
            id: "conv_abc",
            row: row,
            config: ConversationConfig(provider: "codex"),
            resolvedModelId: "gpt-6.3-astra"
        )
        let ts = FlexibleTimestamp(Date(timeIntervalSince1970: 1_700_000_000))
        let messages: [ConversationMessage] = [
            ConversationMessage(role: .user, body: .text("Ship the feature"), timestamp: ts),
            ConversationMessage(
                role: .assistant,
                body: .parts([
                    .text("Checking files."),
                    .tool(name: "read_file", input: .object(["path": .string("README.md")]), displayText: "Read README.md", status: "completed"),
                    .expedition(id: "exp_42"),
                ]),
                timestamp: ts
            ),
        ]

        let transcript = ConversationsStore.formatTranscript(row: row, detail: detail, messages: messages)
        #expect(transcript.contains("Conversation: conv_abc"))
        #expect(transcript.contains("Provider:     codex"))
        #expect(transcript.contains("Model:        gpt-6.3-astra"))
        #expect(transcript.contains("Folder:       ~/git/buddies"))
        #expect(transcript.contains("User: Ship the feature"))
        #expect(transcript.contains("Assistant: Checking files."))
        #expect(transcript.contains("Read README.md"))
        #expect(transcript.contains("[Expedition] exp_42"))

        let forkDraft = ConversationsStore.buildForkDraft(row: row, detail: detail, messages: messages)
        #expect(forkDraft.hasPrefix(transcript))
        #expect(forkDraft.hasSuffix("Continue the original objective from this fork."))
        #expect(ConversationsStore.lastUserMessageText(in: messages) == "Ship the feature")
    }

    // MARK: - Turn Diagnostics Snapshot

    @Test("TurnDiagnosticsSnapshot flags silence notice, restart recovery, and out-of-tokens")
    func turnDiagnosticsStates() {
        let now = Date(timeIntervalSince1970: 1_700_001_000)
        let started = BuddiesDateCoding.formatISO8601(Date(timeIntervalSince1970: 1_700_000_000))

        let silentAttempt = TurnAttemptSnapshot(
            attemptId: "a1",
            conversationId: "c1",
            originServerBootId: "boot1",
            state: .running,
            createdAt: started,
            updatedAt: started,
            lastActivityAt: started,
            lastActivity: TurnAttemptActivity(
                source: .agentCliHeartbeat,
                providerEventType: "silence",
                heartbeat: TurnHeartbeat(rawStdoutSilentSeconds: 960)
            ),
            startedAt: started
        )
        let silentSnap = TurnDiagnosticsSnapshot.build(attempt: silentAttempt, isTurnActive: true, now: now)
        #expect(silentSnap?.tone == .warning)
        #expect(silentSnap?.isSilenceNotice == true)
        #expect(silentSnap?.label == "No output for 16 min")

        let restartAttempt = TurnAttemptSnapshot(
            attemptId: "a2",
            conversationId: "c1",
            originServerBootId: "boot1",
            state: .interrupted,
            terminalCause: .serverRestart,
            createdAt: started,
            updatedAt: started,
            startedAt: started
        )
        let restartSnap = TurnDiagnosticsSnapshot.build(attempt: restartAttempt, isTurnActive: false, now: now)
        #expect(restartSnap?.tone == .warning)
        #expect(restartSnap?.isInterruptedByRestart == true)
        #expect(restartSnap?.label == "Interrupted by restart")

        let tokensAttempt = TurnAttemptSnapshot(
            attemptId: "a3",
            conversationId: "c1",
            originServerBootId: "boot1",
            state: .failed,
            terminalCause: .outOfTokens,
            createdAt: started,
            updatedAt: started,
            startedAt: started
        )
        let tokensSnap = TurnDiagnosticsSnapshot.build(attempt: tokensAttempt, isTurnActive: false, now: now)
        #expect(tokensSnap?.tone == .danger)
        #expect(tokensSnap?.isOutOfTokens == true)
        #expect(tokensSnap?.label == "Out of tokens")

        // Hide stale terminal attempt while runtime turn is active.
        #expect(TurnDiagnosticsSnapshot.build(attempt: tokensAttempt, isTurnActive: true, now: now) == nil)
    }
}
