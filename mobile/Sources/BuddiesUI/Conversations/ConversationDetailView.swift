import BuddiesCore
import BuddiesVoice
import BuddiesWire
import SwiftUI

/// Unified flat conversation / DM transcript view sharing `MessageRowView`, `DaySeparatorView`,
/// `TypingDotsView`, `ImageLightboxSheet`, and `ModelConfigSheet` with Channels and Threads,
/// plus turn diagnostics, out-of-tokens retry, restart recovery, DM chain notice,
/// token usage pill, and queue controls.
public struct ConversationDetailView: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openDestination) private var openDestination

    public let conversationId: String
    private let connection: AppConnectionStore
    private let voice: VoiceCoordinator
    private let onOpenConversation: (String) -> Void

    @State private var composerText = ""
    @State private var attachments: [MediaAttachmentUpload] = []
    @State private var lightboxItem: ImageLightboxItem?
    @State private var nextChat: String?
    @State private var isPresentingConfig = false
    @State private var isPresentingOutOfTokensRetry = false
    @State private var isConfirmingDelete = false
    @State private var isForking = false
    @State private var isCopyingThread = false
    @State private var copiedThreadToast = false
    @State private var isResumingRestart = false
    @State private var dismissedRestartAttemptId: String?
    @State private var optimisticSendingByConversation: [String: String] = [:]
    @State private var dmChainGenerations: [String] = []
    @State private var isRefreshingDmContext = false
    @State private var actionError: String?
    @State private var isLoadingInitial = false

    public init(
        conversationId: String,
        connection: AppConnectionStore,
        voice: VoiceCoordinator,
        onOpenConversation: @escaping (String) -> Void = { _ in }
    ) {
        self.onOpenConversation = onOpenConversation
        self.conversationId = conversationId
        self.connection = connection
        self.voice = voice
    }

    private var store: ConversationsStore { connection.conversationsStore }
    private var row: ConversationRow? { store.rowById[conversationId] ?? store.details[conversationId]?.row }
    private var detail: ConversationDetail? { store.details[conversationId] }
    private var messages: [ConversationMessage] { store.messagesByConversation[conversationId] ?? [] }
    private var streamingText: String { store.streamingText[conversationId] ?? "" }

    private var serverSendingMessage: QueuedMessage? {
        store.currentSendingMessage(for: conversationId)
    }

    private var pendingQueuedMessages: [QueuedMessage] {
        (detail?.queue ?? []).filter { $0.status == .pending }
    }

    private var optimisticSendingText: String? {
        optimisticSendingByConversation[conversationId]
    }

    private var currentSendingBannerText: String? {
        serverSendingMessage?.content ?? optimisticSendingText
    }

    private var isRunning: Bool {
        store.hasActiveTurn(conversationId: conversationId) || optimisticSendingText != nil
    }

    private var buddyKindInfo: (buddyId: String, workspaceId: String, visibility: BuddyVisibility)? {
        guard case let .buddy(buddyId, workspaceId, visibility) = row?.kind else { return nil }
        return (buddyId, workspaceId, visibility)
    }

    private var resolvedBuddyId: String? {
        buddyKindInfo?.buddyId
    }

    private var isForegroundBuddyDM: Bool {
        guard let info = buddyKindInfo, info.visibility == .foreground else { return false }
        return dmChainGenerations.contains(conversationId)
    }

    private var requiresBuddyMcp: Bool {
        guard let kind = row?.kind else { return false }
        switch kind {
        case .buddy, .builder: return true
        case .chat, .worker, .unknown: return false
        }
    }

    private var hasStarted: Bool {
        (row?.messageCount ?? 0) > 0 || !messages.isEmpty || !(detail?.sessionId.isEmpty ?? true)
    }

    private var canChangeHarness: Bool {
        if case .buddy(_, _, .foreground) = row?.kind {
            return true
        }
        return !hasStarted
    }

    private var providers: [CatalogProvider] {
        connection.providerCatalog?.providers ?? []
    }

    private var headerModel: HeaderModelLabel {
        store.headerModelLabel(for: conversationId, providers: providers, trimVendorPrefix: true)
    }

    private var outOfTokensRetryText: String? {
        guard !isRunning, detail?.latestAttempt?.terminalCause == .outOfTokens else { return nil }
        return ConversationsStore.lastUserMessageText(in: messages)
    }

    private var restartRecoveryPrompt: (attemptId: String, message: String, queuedCount: Int)? {
        guard !isRunning,
              let attempt = detail?.latestAttempt,
              attempt.state == .interrupted,
              attempt.terminalCause == .serverRestart,
              dismissedRestartAttemptId != attempt.attemptId,
              let lastMessage = ConversationsStore.lastUserMessageText(in: messages) else {
            return nil
        }
        return (attempt.attemptId, lastMessage, pendingQueuedMessages.count)
    }

    private var resolvedBuddy: Buddy? { resolvedBuddyId.flatMap { connection.buddy(for: $0) } }

    private var resolvedProviderName: String? {
        guard let providerId = row?.provider ?? detail?.config.config.provider else { return nil }
        if let provider = providers.first(where: { $0.id == providerId }) {
            return provider.shortName.isEmpty ? provider.displayName : provider.shortName
        }
        return providerId
    }

    private var assistantAuthor: ConversationTranscriptPresentation.AuthorIdentity {
        ConversationTranscriptPresentation.assistantAuthor(
            row: row, buddyName: resolvedBuddy?.name, providerName: resolvedProviderName
        )
    }

    private var displayTitle: String {
        if case .buddy(_, _, .foreground) = row?.kind, let name = resolvedBuddy?.name { return name }
        let fallback = resolvedBuddy?.name ?? "Conversation"
        return row.map { ConversationTranscriptPresentation.cleanNavigationTitle($0.label, fallback: fallback) } ?? fallback
    }

    private var configSheetNote: String? {
        if case .buddy(_, _, .foreground) = row?.kind {
            return "Changing the model or provider in a direct message starts a new chat. Go back to see this one."
        }
        if !canChangeHarness {
            return "Harness is fixed once a conversation starts."
        }
        return nil
    }

    private var buddyNamesById: [String: String] { ChannelFeedHelpers.allBuddyNames(connection: connection) }

    private var configProviderFilter: ((CatalogProvider) -> Bool)? {
        let currentProviderId = row?.provider ?? detail?.config.config.provider
        if !canChangeHarness, let currentProviderId, !currentProviderId.isEmpty {
            return { $0.id == currentProviderId }
        }
        if requiresBuddyMcp {
            return { $0.supportsRequiredMcp || $0.id == currentProviderId }
        }
        return nil
    }

    public var body: some View {
        screen.presentsBuddiesDestinations(connection: connection, voice: voice)
    }

    @ViewBuilder
    private var screen: some View {
        VStack(spacing: 0) {
            statusHeaderStrip

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if isLoadingInitial && messages.isEmpty && streamingText.isEmpty {
                            FeedSkeletonView(count: 3, showsAvatar: true)
                        } else if messages.isEmpty && streamingText.isEmpty && !isRunning {
                            EmptyStateView(
                                icon: "text.bubble",
                                title: "Start the Conversation",
                                message: "Send a message below or tap the mic for live dictation."
                            )
                            .padding(.top, BuddiesTheme.Spacing.xl)
                        } else {
                            ConversationTranscriptRows(
                                messages: messages,
                                conversationId: conversationId,
                                author: assistantAuthor,
                                authorBuddy: resolvedBuddy,
                                tappableBuddyId: resolvedBuddyId,
                                buddyNames: buddyNamesById,
                                voice: voice,
                                resolveMediaURL: { connection.mediaURL(for: $0) },
                                onOpenImage: { lightboxItem = ImageLightboxItem(url: $0, alt: $1) }
                            )

                            if !streamingText.isEmpty || isRunning {
                                LiveResponseRow(
                                    streamingText: streamingText,
                                    runState: row?.run ?? .running,
                                    author: assistantAuthor,
                                    authorBuddy: resolvedBuddy,
                                    buddyNames: buddyNamesById,
                                    resolveMediaURL: { connection.mediaURL(for: $0) },
                                    onOpenImage: { lightboxItem = ImageLightboxItem(url: $0, alt: $1) }
                                )
                                .id(streamingText.isEmpty ? "live-thinking" : "live-stream")
                            }
                        }

                        Color.clear.frame(height: 1).id("bottom-anchor")
                    }
                    .frame(maxWidth: 820, alignment: .leading)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, BuddiesTheme.Spacing.sm)
                }
                .scrollDismissesKeyboard(.interactively)
                .background(theme.paneCenter)
                .onChange(of: messages.count) { _, newCount in
                    if newCount > 0 {
                        store.markMessagesSeen(conversationId: conversationId, count: newCount)
                    }
                    scrollToBottom(proxy: proxy, animated: true)
                }
                .onChange(of: streamingText) { _, newValue in
                    if !newValue.isEmpty { scrollToBottom(proxy: proxy, animated: false) }
                }
                .onChange(of: isLoadingInitial) { _, loading in
                    if !loading { scrollToBottom(proxy: proxy, animated: false) }
                }
                .onChange(of: detail?.queue) { _, queue in
                    // Once the server publishes the queue item or clears the queue, clear our local placeholder.
                    if let queue, queue.contains(where: { $0.status == .sending }) {
                        optimisticSendingByConversation.removeValue(forKey: conversationId)
                    }
                }
            }
        }
        .buddiesPane(.center)
        .navigationTitle(displayTitle)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                HStack(spacing: 6) {
                    modelToolbarChip
                    actionsMenu
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                ComposerErrorBanner(message: $actionError, paneTier: .center)

                if let recovery = restartRecoveryPrompt {
                    RestartRecoveryBanner(
                        message: recovery.message,
                        queuedCount: recovery.queuedCount,
                        isResuming: isResumingRestart,
                        onContinue: { resumeFromRestart(recovery.message) },
                        onDismiss: { dismissedRestartAttemptId = recovery.attemptId }
                    )
                }

                if outOfTokensRetryText != nil {
                    OutOfTokensRetryBanner {
                        Haptics.impact(.light)
                        isPresentingOutOfTokensRetry = true
                    }
                }

                if let sendingText = currentSendingBannerText {
                    CurrentSendingMessageBanner(text: sendingText)
                }

                if !pendingQueuedMessages.isEmpty {
                    QueuedMessagesStrip(
                        messages: pendingQueuedMessages,
                        onPromote: promoteQueuedMessage,
                        onCancel: cancelQueuedMessage,
                        onClearAll: clearAllQueued
                    )
                }

                NativeComposerBar(
                    text: $composerText,
                    mode: .conversation(isRunning: isRunning, queueCount: pendingQueuedMessages.count),
                    buddies: [],
                    voice: voice,
                    attachments: $attachments,
                    isSending: store.uploading.contains(conversationId),
                    onSend: { sendDraft(interrupt: false) },
                    onInterruptAndSend: { sendDraft(interrupt: true) },
                    onStop: stopRunningTurn,
                    onAttachmentError: { actionError = $0 },
                    draftKey: ConversationsStore.draftKey(for: conversationId)
                )
            }
        }
        .sheet(item: $lightboxItem) { ImageLightboxSheet(item: $0) }
        .sheet(isPresented: $isPresentingConfig, onDismiss: {
            // Push after the sheet closes so Back returns to the original chat, including its draft.
            if let nextChat {
                self.nextChat = nil
                onOpenConversation(nextChat)
            }
        }) {
            ModelConfigSheet(
                title: "Model Settings",
                initial: detail?.config.config ?? ConversationConfig(
                    provider: row.flatMap { $0.provider.isEmpty ? nil : $0.provider }
                        ?? providers.first?.id ?? "claude"
                ),
                providers: providers,
                status: detail.flatMap { detail -> String? in
                    if case let .unavailable(_, error, _) = detail.config.resolution { return error.message }
                    return nil
                },
                providerFilter: configProviderFilter,
                requiresMcpSupport: requiresBuddyMcp,
                lockedProviderId: canChangeHarness ? nil : (row?.provider ?? detail?.config.config.provider),
                note: configSheetNote,
                onApply: { config in
                    // A started DM cannot change provider or model in place; show the chat it moved to.
                    let target = try await store.applyConfig(
                        config, to: conversationId, providers: providers
                    )
                    if target != conversationId { nextChat = target }
                }
            )
            .environment(\.buddiesTheme, theme)
            .preferredColorScheme(theme.colorScheme)
            .tint(theme.primary)
            .presentationBackground(theme.paneRaised)
        }
        .sheet(isPresented: $isPresentingOutOfTokensRetry, onDismiss: {
            if let nextChat {
                self.nextChat = nil
                onOpenConversation(nextChat)
            }
        }) {
            let currentProvider = row?.provider ?? detail?.config.config.provider ?? ""
            let candidates = providers.filter {
                $0.id != currentProvider && (!requiresBuddyMcp || $0.supportsRequiredMcp)
            }
            let fallbackProvider = candidates.first?.id
                ?? providers.first(where: { !requiresBuddyMcp || $0.supportsRequiredMcp })?.id
                ?? currentProvider
            ModelConfigSheet(
                title: "Retry on Another Model",
                initial: ConversationConfig(provider: fallbackProvider),
                providers: providers,
                providerFilter: candidates.isEmpty
                    ? (requiresBuddyMcp ? { $0.supportsRequiredMcp || $0.id == currentProvider } : nil)
                    : (requiresBuddyMcp
                        ? { $0.supportsRequiredMcp && $0.id != currentProvider }
                        : { $0.id != currentProvider }),
                note: "This harness is out of tokens. Retry starts a new chat on the model you choose and sends your last message there.",
                onApply: { config in
                    guard let retryText = outOfTokensRetryText else { return }
                    if isForegroundBuddyDM, let info = buddyKindInfo {
                        let response = try await store.newBuddyDirectChat(
                            buddyId: info.buddyId,
                            config: config,
                            message: retryText
                        )
                        nextChat = response.conversationId
                    } else if let cwd = row?.cwd {
                        let created = try await store.createConversation(
                            workingDirectory: cwd,
                            config: config,
                            initialMessage: retryText,
                            kind: .chat
                        )
                        if let id = created?.id {
                            nextChat = id
                        }
                    }
                }
            )
            .environment(\.buddiesTheme, theme)
            .preferredColorScheme(theme.colorScheme)
            .tint(theme.primary)
            .presentationBackground(theme.paneRaised)
        }
        .confirmationDialog("Delete Conversation?", isPresented: $isConfirmingDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                runAction {
                    try await store.deleteConversation(id: conversationId)
                    Haptics.notification(.success)
                    dismiss()
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the conversation and its transcript from the server.")
        }
        .task(id: conversationId) {
            isLoadingInitial = messages.isEmpty
            await store.openConversation(id: conversationId)
            if !messages.isEmpty {
                store.markMessagesSeen(conversationId: conversationId, count: messages.count)
            }
            isLoadingInitial = false
            await loadDmChainIfNeeded()
        }
    }

    // MARK: - Toolbar Controls

    private var modelToolbarChip: some View {
        let providerTint = theme.providerColor(for: row?.provider ?? detail?.config.config.provider ?? "")
        return Button {
            Haptics.impact(.light)
            isPresentingConfig = true
        } label: {
            HStack(spacing: 5) {
                Circle().fill(providerTint).frame(width: 6, height: 6)
                Text(headerModel.compactLabel)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(theme.primary.opacity(0.85))
            }
            .foregroundStyle(theme.textEmphasis)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(theme.elevSurface2, in: Capsule())
            .overlay { Capsule().strokeBorder(providerTint.opacity(0.32), lineWidth: 1) }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Configure model: \(headerModel.fullLabel)")
        .disabled(detail == nil)
    }

    private var actionsMenu: some View {
        Menu {
            Button { forkCurrentThread() } label: {
                Label(isForking ? "Forking…" : "Fork thread", systemImage: "arrow.branch")
            }
            .disabled(detail == nil || isForking)

            Button { copyFullThread() } label: {
                Label(
                    copiedThreadToast ? "Copied thread" : "Copy full thread",
                    systemImage: copiedThreadToast ? "checkmark" : "doc.on.clipboard"
                )
            }
            .disabled(detail == nil || isCopyingThread)

            if !pendingQueuedMessages.isEmpty {
                Button(role: .destructive) { clearAllQueued() } label: {
                    Label("Clear queue (\(pendingQueuedMessages.count))", systemImage: "trash.slash")
                }
            }

            Divider()

            Button {
                Task {
                    await store.openConversation(id: conversationId)
                    await loadDmChainIfNeeded()
                }
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
            }

            if let row {
                Button { toggleDone(row) } label: {
                    Label(row.done ? "Reopen" : "Mark Done", systemImage: row.done ? "arrow.uturn.backward" : "checkmark.circle")
                }
            }

            Button {
                ClipboardHelper.copy(conversationId)
                Haptics.notification(.success)
            } label: {
                Label("Copy ID", systemImage: "doc.on.doc")
            }

            Divider()

            Button(role: .destructive) { isConfirmingDelete = true } label: {
                Label("Delete", systemImage: "trash")
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.body.weight(.medium))
                .foregroundStyle(theme.textSecondary)
        }
        .accessibilityLabel("Conversation actions")
    }

    // MARK: - Top Status Strip (DM Notice, Diagnostics, Queue, Sub-agents, Usage)

    @ViewBuilder
    private var statusHeaderStrip: some View {
        let subAgents = detail?.subAgents ?? []
        let latestTurn = detail?.latestTurn
        let latestAttempt = detail?.latestAttempt
        let hasUsage = latestTurn?.usage != nil || (latestTurn?.observedModel?.isEmpty == false)
        let shouldTick = isRunning || (latestAttempt.map { TurnDiagnosticsSnapshot.isNonterminal($0.state) } ?? false)
        let showStrip = isForegroundBuddyDM || !subAgents.isEmpty || hasUsage || latestAttempt != nil || !pendingQueuedMessages.isEmpty || isRunning

        if showStrip {
            VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.xs) {
                if isForegroundBuddyDM, let info = buddyKindInfo {
                    DmChannelsNoticeBar(
                        isRefreshing: isRefreshingDmContext,
                        onOpenDm: {
                            openDestination(.directMessages(buddyId: info.buddyId))
                        },
                        onRefreshContext: {
                            refreshDmContext(buddyId: info.buddyId)
                        }
                    )
                }

                if shouldTick {
                    TimelineView(.periodic(from: .now, by: 1.0)) { context in
                        diagnosticsAndQueueRow(now: context.date)
                    }
                } else if latestAttempt != nil || !pendingQueuedMessages.isEmpty {
                    diagnosticsAndQueueRow(now: Date())
                }

                if hasUsage, let latestTurn {
                    TurnUsageBar(turn: latestTurn, provider: row?.provider ?? detail?.config.config.provider)
                }

                if !subAgents.isEmpty {
                    SubAgentsStrip(subAgents: subAgents)
                }
            }
            .frame(maxWidth: 820)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, BuddiesTheme.Spacing.lg)
            .padding(.vertical, BuddiesTheme.Spacing.sm)
            .background(theme.paneRaised)
            .overlay(alignment: .bottom) { HairlineDivider(thickness: 1) }
        }
    }

    @ViewBuilder
    private func diagnosticsAndQueueRow(now: Date) -> some View {
        let diagnostics = TurnDiagnosticsSnapshot.build(
            attempt: detail?.latestAttempt,
            isTurnActive: isRunning,
            now: now
        )
        if diagnostics != nil || !pendingQueuedMessages.isEmpty || isRunning {
            HStack(spacing: BuddiesTheme.Spacing.xs) {
                if let diagnostics {
                    TurnDiagnosticsPill(snapshot: diagnostics)
                } else if isRunning {
                    HStack(spacing: 5) {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(theme.aiBright)
                        Text(optimisticSendingText != nil ? "Sending…" : "Running")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(theme.aiBright)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(theme.aiSoft, in: Capsule())
                }

                Spacer(minLength: 4)

                if !pendingQueuedMessages.isEmpty {
                    HStack(spacing: 5) {
                        Text("\(pendingQueuedMessages.count) queued")
                            .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                            .foregroundStyle(theme.queueBright)
                            .monospacedDigit()
                        Button("Clear") {
                            clearAllQueued()
                        }
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(theme.danger)
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(theme.queueSoft, in: Capsule())
                    .overlay {
                        Capsule().strokeBorder(theme.queue.opacity(0.3), lineWidth: 1)
                    }
                }

                if isRunning && serverSendingMessage != nil {
                    Button {
                        stopRunningTurn()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 8.5, weight: .bold))
                            Text("Stop")
                                .font(.system(size: 10.5, weight: .semibold))
                        }
                        .foregroundStyle(theme.danger)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(theme.dangerSoft, in: Capsule())
                        .overlay {
                            Capsule().strokeBorder(theme.danger.opacity(0.32), lineWidth: 1)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Stop running turn")
                }
            }
        }
    }

    // MARK: - Actions

    private func loadDmChainIfNeeded() async {
        guard let info = buddyKindInfo, info.visibility == .foreground else {
            dmChainGenerations = []
            return
        }
        if let chain = try? await store.fetchDirectChain(buddyId: info.buddyId) {
            dmChainGenerations = chain.generations
        }
    }

    private func refreshDmContext(buddyId: String) {
        guard !isRefreshingDmContext else { return }
        isRefreshingDmContext = true
        actionError = nil
        Task {
            defer { isRefreshingDmContext = false }
            do {
                let config = detail?.config.config
                let response = try await store.newBuddyDirectChat(buddyId: buddyId, config: config)
                Haptics.notification(.success)
                onOpenConversation(response.conversationId)
            } catch {
                actionError = error.localizedDescription
                Haptics.notification(.error)
            }
        }
    }

    private func forkCurrentThread() {
        guard !isForking else { return }
        isForking = true
        actionError = nil
        Task {
            defer { isForking = false }
            do {
                let forkedId = try await store.forkConversation(from: conversationId)
                Haptics.notification(.success)
                onOpenConversation(forkedId)
            } catch {
                actionError = error.localizedDescription
                Haptics.notification(.error)
            }
        }
    }

    private func copyFullThread() {
        guard !isCopyingThread else { return }
        isCopyingThread = true
        Task {
            defer { isCopyingThread = false }
            let transcript = await store.copyFullTranscript(id: conversationId)
            ClipboardHelper.copy(transcript)
            Haptics.notification(.success)
            copiedThreadToast = true
            try? await Task.sleep(for: .seconds(1.6))
            copiedThreadToast = false
        }
    }

    private func resumeFromRestart(_ message: String) {
        guard !isResumingRestart else { return }
        isResumingRestart = true
        actionError = nil
        Task {
            defer { isResumingRestart = false }
            do {
                try await store.sendMessage(conversationId: conversationId, content: message, interrupt: false)
                dismissedRestartAttemptId = detail?.latestAttempt?.attemptId
                Haptics.notification(.success)
            } catch {
                actionError = error.localizedDescription
                Haptics.notification(.error)
            }
        }
    }

    private func sendDraft(interrupt: Bool) {
        let targetId = conversationId
        let targetDraftKey = ConversationsStore.draftKey(for: targetId)
        let draft = composerText
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let staged = attachments
        guard !trimmed.isEmpty || !staged.isEmpty else { return }
        composerText = ""
        attachments = []
        actionError = nil
        ComposerDraftStore.shared.clear(for: targetDraftKey)
        optimisticSendingByConversation[targetId] = trimmed.isEmpty ? "Sending attachments…" : trimmed
        Task {
            do {
                try await store.sendMessage(
                    conversationId: targetId, content: trimmed, attachments: staged, interrupt: interrupt
                )
                optimisticSendingByConversation.removeValue(forKey: targetId)
                Haptics.notification(.success)
            } catch {
                optimisticSendingByConversation.removeValue(forKey: targetId)
                if conversationId == targetId {
                    composerText = [draft, composerText].filter { !$0.isEmpty }.joined(separator: "\n")
                    attachments.insert(contentsOf: staged, at: 0)
                } else {
                    let existing = ComposerDraftStore.shared.load(for: targetDraftKey).text
                    let merged = [draft, existing].filter { !$0.isEmpty }.joined(separator: "\n")
                    ComposerDraftStore.shared.save(ComposerDraft(text: merged), for: targetDraftKey)
                }
                actionError = error.localizedDescription
                Haptics.notification(.error)
            }
        }
    }

    private func toggleDone(_ row: ConversationRow) {
        Haptics.impact(.medium)
        runAction {
            try await store.setDone(conversationId: conversationId, done: !row.done)
            Haptics.notification(.success)
        }
    }

    private func stopRunningTurn() {
        runAction {
            try await store.stopConversation(id: conversationId)
            Haptics.impact(.medium)
        }
    }

    private func promoteQueuedMessage(_ id: String) {
        Haptics.impact(.light)
        runAction { try await store.promoteQueuedMessage(conversationId: conversationId, messageId: id) }
    }

    private func cancelQueuedMessage(_ id: String) {
        Haptics.impact(.light)
        runAction { try await store.cancelQueuedMessage(conversationId: conversationId, messageId: id) }
    }

    private func clearAllQueued() {
        Haptics.impact(.medium)
        runAction { try await store.clearQueue(conversationId: conversationId) }
    }

    private func runAction(_ work: @escaping () async throws -> Void) {
        Task {
            do {
                try await work()
            } catch {
                actionError = error.localizedDescription
                Haptics.notification(.error)
            }
        }
    }

    private func scrollToBottom(proxy: ScrollViewProxy, animated: Bool) {
        if animated {
            withAnimation(.easeOut(duration: 0.22)) { proxy.scrollTo("bottom-anchor", anchor: .bottom) }
        } else {
            proxy.scrollTo("bottom-anchor", anchor: .bottom)
        }
    }
}

// MARK: - Unified Transcript Rows (Same MessageRowView as Channels/Threads)

struct ConversationTranscriptRows: View {
    @Environment(\.buddiesTheme) private var theme

    let messages: [ConversationMessage]
    let conversationId: String
    let author: ConversationTranscriptPresentation.AuthorIdentity
    let authorBuddy: Buddy?
    let tappableBuddyId: String?
    let buddyNames: [String: String]
    let voice: VoiceCoordinator
    let resolveMediaURL: (String) -> URL?
    let onOpenImage: (URL, String) -> Void

    var body: some View {
        let groups = ConversationTranscriptPresentation.groupMessages(messages)
        ForEach(Array(groups.enumerated()), id: \.element.id) { index, group in
            let previous = index > 0 ? groups[index - 1] : nil
            let needsDay = ConversationTranscriptPresentation.shouldShowDaySeparator(previous: previous, current: group)
            let isContinuation = !needsDay && ConversationTranscriptPresentation.isContinuation(previous: previous, current: group)

            if needsDay { DaySeparatorView(date: group.date) }

            switch group {
            case let .single(msgIndex, message):
                switch message.role {
                case .user:
                    UserMessageRow(
                        message: message,
                        messageKey: "\(conversationId):\(msgIndex)",
                        isContinuation: isContinuation,
                        buddyNames: buddyNames,
                        voice: voice,
                        resolveMediaURL: resolveMediaURL,
                        onOpenImage: onOpenImage
                    )
                    .id(group.id)
                case .system:
                    Label(message.body.plainText, systemImage: "info.circle")
                        .font(.caption)
                        .foregroundStyle(theme.textSecondary)
                        .textSelection(.enabled)
                        .padding(.leading, MessageRowMetrics.contentLeadingInset)
                        .padding(.trailing, MessageRowMetrics.horizontalPadding)
                        .padding(.vertical, 6)
                        .id(group.id)
                case .assistant:
                    EmptyView()
                }
            case let .assistant(reply):
                AssistantMessageRow(
                    group: reply,
                    messageKey: "\(conversationId):\(reply.firstIndex)",
                    author: author,
                    authorBuddy: authorBuddy,
                    tappableBuddyId: tappableBuddyId,
                    buddyNames: buddyNames,
                    voice: voice,
                    resolveMediaURL: resolveMediaURL,
                    onOpenImage: onOpenImage
                )
                .id(group.id)
            }
        }
    }
}

private struct UserMessageRow: View {
    let message: ConversationMessage
    let messageKey: String
    let isContinuation: Bool
    let buddyNames: [String: String]
    let voice: VoiceCoordinator
    let resolveMediaURL: (String) -> URL?
    let onOpenImage: (URL, String) -> Void

    @State private var didCopy = false

    private var text: String { message.body.plainText }
    private var isSpeaking: Bool { voice.isSpeaking && voice.currentItem?.sourceId == messageKey }

    var body: some View {
        MessageRowView(isContinuation: isContinuation) {
            MessageAvatarView(isOwner: true, fallbackId: "owner", fallbackName: "You")
        } header: {
            if !isContinuation {
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    MessageAuthorLabel("You")
                    RelativeTimestampText(date: message.timestamp.date, style: .compact)
                    Spacer(minLength: 0)
                }
            }
        } body: {
            MarkdownContentView(text, resolveMediaURL: resolveMediaURL, onOpenImage: onOpenImage, buddyNames: buddyNames)
        } footer: {
            if didCopy || isSpeaking {
                HStack(spacing: 14) {
                    if isSpeaking { MessageSpeakButton(isSpeaking: true) { voice.stopSpeaking() } }
                    if didCopy { MessageCopyFeedbackLabel(text: "Copied") }
                    Spacer(minLength: 0)
                }
                .padding(.top, 1)
            }
        }
        .contextMenu {
            MessageTextContextMenuItems(
                text: text,
                isSpeaking: isSpeaking,
                onCopy: {
                    ClipboardHelper.copy(text)
                    Haptics.notification(.success)
                    didCopy = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        didCopy = false
                    }
                },
                onToggleSpeak: {
                    if isSpeaking { voice.stopSpeaking() }
                    else { voice.speak(text: text, sourceId: messageKey, authorName: "You") }
                }
            )
        }
    }
}

private struct AssistantMessageRow: View {
    @Environment(\.buddiesTheme) private var theme

    let group: ConversationTranscriptPresentation.AssistantGroup
    let messageKey: String
    let author: ConversationTranscriptPresentation.AuthorIdentity
    let authorBuddy: Buddy?
    let tappableBuddyId: String?
    let buddyNames: [String: String]
    let voice: VoiceCoordinator
    let resolveMediaURL: (String) -> URL?
    let onOpenImage: (URL, String) -> Void

    @State private var showsActivity = false
    @State private var didCopy = false

    private var prose: String { group.proseForSpeech }
    private var isSpeaking: Bool { voice.isSpeaking && voice.currentItem?.sourceId == messageKey }

    var body: some View {
        MessageRowView {
            MessageAvatarView(buddy: authorBuddy, fallbackId: author.id, fallbackName: author.name, tappableBuddyId: tappableBuddyId)
        } header: {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                MessageAuthorLabel(author.name, tappableBuddyId: tappableBuddyId)
                RelativeTimestampText(date: group.timestamp.date, style: .compact)
                if let reason = group.completionReason, reason != .success { completionPill(reason) }
                Spacer(minLength: 0)
            }
        } body: {
            if let summary = group.activitySummary {
                Button {
                    Haptics.impact(.light)
                    withAnimation(.easeInOut(duration: 0.18)) { showsActivity.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: showsActivity ? "chevron.down" : "chevron.right")
                            .font(.caption2.bold())
                            .frame(width: 12)
                        Text(summary).font(.footnote)
                    }
                    .foregroundStyle(theme.textSecondary)
                    .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint(showsActivity ? "Hide tool activity" : "Show tool activity")
            }

            ForEach(Array(group.segments.enumerated()), id: \.offset) { _, segment in
                switch segment {
                case let .content(part):
                    ContentPartView(part: part, buddyNames: buddyNames, resolveMediaURL: resolveMediaURL, onOpenImage: onOpenImage)
                case let .toolCalls(tools):
                    if showsActivity {
                        ForEach(Array(tools.enumerated()), id: \.offset) { _, tool in ToolCallRow(tool: tool) }
                    }
                }
            }
        } footer: {
            if !prose.isEmpty || didCopy {
                HStack(spacing: 14) {
                    if !prose.isEmpty { MessageSpeakButton(isSpeaking: isSpeaking, action: toggleSpeak) }
                    if didCopy { MessageCopyFeedbackLabel(text: "Copied") }
                    Spacer(minLength: 0)
                }
                .padding(.top, 1)
            }
        }
        .contextMenu {
            MessageTextContextMenuItems(
                text: prose,
                isSpeaking: isSpeaking,
                onCopy: {
                    ClipboardHelper.copy(prose)
                    Haptics.notification(.success)
                    didCopy = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        didCopy = false
                    }
                },
                onToggleSpeak: toggleSpeak
            )
        }
    }

    private func toggleSpeak() {
        if isSpeaking { voice.stopSpeaking() }
        else { voice.speak(text: prose, sourceId: messageKey, authorName: author.name) }
    }

    private func completionPill(_ reason: CompletionReason) -> some View {
        let (label, tint): (String, Color) = switch reason {
        case .success: ("Done", theme.success)
        case .error: ("Error", theme.danger)
        case .outOfTokens: ("Token limit", theme.warning)
        case .killed: ("Stopped", theme.warning)
        }
        return StatusPill(text: label, tint: tint, borderOpacity: 0.30)
    }
}

// MARK: - Content Parts (Flat Tool Rows, Questions, Receipts)

private struct ContentPartView: View {
    @Environment(\.buddiesTheme) private var theme
    let part: ContentPart
    let buddyNames: [String: String]
    let resolveMediaURL: (String) -> URL?
    let onOpenImage: (URL, String) -> Void

    var body: some View {
        switch part {
        case let .text(text):
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                MarkdownContentView(text, resolveMediaURL: resolveMediaURL, onOpenImage: onOpenImage, buddyNames: buddyNames)
            }
        case let .tool(name, input, displayText, status):
            ToolCallRow(tool: .init(name: name, input: input, displayText: displayText, status: status))
        case let .question(question):
            AskUserQuestionView(question: question)
        case let .expedition(id):
            ExpeditionReceiptChip(id: id)
        case let .buddyBuilderResult(event):
            BuddyBuilderReceiptRow(event: event)
        case let .buddyWorkerThread(thread):
            ReceiptChip(icon: "arrow.branch", tint: theme.primary, text: thread.label)
        case let .swarmLaunch(command):
            ReceiptChip(icon: "square.grid.2x2.fill", tint: theme.meta, text: command, monospaced: true)
        case let .unknown(kind):
            ReceiptChip(icon: "questionmark.square.dashed", tint: theme.textMuted, text: "Part: \(kind)", monospaced: true)
        }
    }
}

private struct ToolCallRow: View {
    @Environment(\.buddiesTheme) private var theme
    let tool: ConversationTranscriptPresentation.ToolCallItem
    @State private var copiedPayload = false

    var body: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.sm) {
                Text(tool.name).font(.caption.monospaced()).foregroundStyle(theme.textSecondary)
                if let text = tool.displayText, !text.isEmpty { Text(text).font(.footnote) }
                if let input = tool.input, !input.isNull {
                    let payload = Self.prettyJSON(input)
                    Button {
                        ClipboardHelper.copy(payload)
                        Haptics.notification(.success)
                        copiedPayload = true
                        Task {
                            try? await Task.sleep(for: .seconds(1.4))
                            copiedPayload = false
                        }
                    } label: {
                        Label(copiedPayload ? "Copied" : "Copy input", systemImage: copiedPayload ? "checkmark" : "doc.on.doc")
                            .font(.caption)
                    }
                    Text(payload).font(.caption.monospaced())
                }
            }
            .textSelection(.enabled)
            .foregroundStyle(theme.textPrimary)
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            HStack {
                Text(tool.title).foregroundStyle(theme.textEmphasis)
                Spacer()
                if let status = tool.status, !status.isEmpty {
                    Text(status).foregroundStyle(tool.failed ? theme.danger : theme.textSecondary)
                }
            }
            .font(.footnote)
            .frame(minHeight: 32)
            .contentShape(Rectangle())
        }
        .tint(theme.textSecondary)
        .padding(.leading, BuddiesTheme.Spacing.md)
    }

    private static func prettyJSON(_ value: JSONValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value), let string = String(data: data, encoding: .utf8) else {
            return String(describing: value)
        }
        return string
    }
}

private struct AskUserQuestionView: View {
    @Environment(\.buddiesTheme) private var theme
    let question: AskUserQuestion

    var body: some View {
        VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.sm) {
            StatusPill(
                text: question.questions.count == 1 ? "QUESTION" : "QUESTIONS (\(question.questions.count))",
                tint: theme.aiBright, background: theme.aiSoft, monospaced: true, shape: .rounded(5)
            )
            ForEach(Array(question.questions.enumerated()), id: \.offset) { _, item in
                VStack(alignment: .leading, spacing: 5) {
                    if let header = item.header, !header.isEmpty {
                        HStack(spacing: 6) {
                            StatusPill(text: header.uppercased(), tint: theme.ai, background: theme.aiSoft.opacity(0.65), monospaced: true, shape: .rounded(4))
                            if item.multiSelect == true { Text("Multi-select").font(.caption2).foregroundStyle(theme.textMuted) }
                        }
                    }
                    Text(item.question).font(.subheadline.weight(.medium)).foregroundStyle(theme.textEmphasis).textSelection(.enabled)
                    ForEach(Array(item.options.enumerated()), id: \.offset) { _, option in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("• \(option.label)").font(.caption.weight(.semibold)).foregroundStyle(theme.textEmphasis)
                            if let desc = option.description, !desc.isEmpty {
                                Text(desc).font(.caption2).foregroundStyle(theme.textMuted).padding(.leading, 10)
                            }
                        }
                    }
                }
            }
        }
        .padding(.leading, 10)
        .overlay(alignment: .leading) { Rectangle().fill(theme.ai.opacity(0.55)).frame(width: 2) }
    }
}

private struct ReceiptChip: View {
    @Environment(\.buddiesTheme) private var theme
    let icon: String
    let tint: Color
    let text: String
    var detail: String? = nil
    var background: Color? = nil
    var borderColor: Color? = nil
    var monospaced = false

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon).font(.caption2.weight(.semibold)).foregroundStyle(tint)
            Text(text)
                .font(monospaced ? .caption2.monospaced() : .caption2.weight(.semibold))
                .foregroundStyle(theme.textEmphasis)
                .lineLimit(1)
            if let detail {
                Text(detail).font(.caption2.monospaced()).foregroundStyle(theme.textSecondary).lineLimit(1)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(background ?? theme.elevSurface1, in: Capsule())
        .overlay { Capsule().strokeBorder(borderColor ?? theme.borderSubtle, lineWidth: 1) }
    }
}

private struct ExpeditionReceiptChip: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.openDestination) private var openDestination
    let id: String

    var body: some View {
        let tint = theme.primary
        Button {
            Haptics.impact(.light)
            openDestination(.expedition(id: id))
        } label: {
            ReceiptChip(
                icon: "map.fill",
                tint: tint,
                text: "Expedition",
                detail: id,
                background: theme.primarySoft,
                borderColor: tint.opacity(0.32)
            )
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                ClipboardHelper.copy(id)
                Haptics.notification(.success)
            } label: {
                Label("Copy Expedition ID", systemImage: "doc.on.doc")
            }
        }
        .accessibilityLabel("Open expedition \(id)")
    }
}

private struct BuddyBuilderReceiptRow: View {
    @Environment(\.buddiesTheme) private var theme
    let event: BuddyBuilderEvent

    var body: some View {
        let (kicker, tint, icon, title, subtitle): (String, Color, String, String, String?) = switch event {
        case let .created(r): ("CREATED", theme.success, "person.badge.plus", r.buddy.name, r.buddy.role)
        case let .updated(r, rev): ("UPDATED · R\(rev)", theme.ai, "person.crop.circle.badge.checkmark", r.buddy.name, r.buddy.role)
        case let .workCreated(r, p): ("WORK", theme.primary, "briefcase.fill", p.title, r.buddy.name)
        case let .unknown(action): ("BUILDER", theme.meta, "sparkles", action, nil)
        }
        return HStack(spacing: BuddiesTheme.Spacing.sm) {
            Image(systemName: icon)
                .font(.caption.weight(.semibold))
                .foregroundStyle(tint)
                .frame(width: 24, height: 24)
                .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(kicker).font(.system(size: 9.5, weight: .bold, design: .monospaced)).foregroundStyle(tint)
                    Text(title).font(.caption.weight(.semibold)).foregroundStyle(theme.textEmphasis).lineLimit(1)
                }
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle).font(.caption2).foregroundStyle(theme.textSecondary).lineLimit(2)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Flat Live Response & Thinking Row (Reuses MessageRowView + TypingDotsView)

struct LiveResponseRow: View {
    @Environment(\.buddiesTheme) private var theme
    let streamingText: String
    let runState: RunState
    let author: ConversationTranscriptPresentation.AuthorIdentity
    let authorBuddy: Buddy?
    let buddyNames: [String: String]
    let resolveMediaURL: (String) -> URL?
    let onOpenImage: (URL, String) -> Void

    var body: some View {
        MessageRowView {
            MessageAvatarView(buddy: authorBuddy, fallbackId: author.id, fallbackName: author.name)
        } header: {
            HStack(spacing: 7) {
                MessageAuthorLabel(author.name)
                if !streamingText.isEmpty {
                    TypingDotsView(size: .sm, tint: theme.aiBright)
                    Text("Writing…").font(BuddiesTheme.captionFont.italic()).foregroundStyle(theme.aiBright)
                }
                Spacer(minLength: 0)
            }
        } body: {
            if !streamingText.isEmpty {
                MarkdownContentView(streamingText, resolveMediaURL: resolveMediaURL, onOpenImage: onOpenImage, buddyNames: buddyNames)
            } else {
                HStack(spacing: BuddiesTheme.Spacing.sm) {
                    TypingDotsView(size: .md, tint: theme.aiBright)
                    Text(runState == .streaming ? "Streaming response…" : "Working…")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(theme.textSecondary)
                }
                .padding(.top, 2)
            }
        }
    }
}

// MARK: - Usage, Sub-agents & Queued Strips

private struct TurnUsageBar: View {
    @Environment(\.buddiesTheme) private var theme
    let turn: TurnObservation
    let provider: String?

    var body: some View {
        HStack(spacing: BuddiesTheme.Spacing.sm) {
            if let model = turn.observedModel, !model.isEmpty {
                HStack(spacing: 4.5) {
                    Image(systemName: "cpu").font(.system(size: 10, weight: .semibold)).foregroundStyle(theme.primary)
                    Text(model).font(.system(size: 11, weight: .medium, design: .monospaced)).foregroundStyle(theme.textEmphasis).lineLimit(1)
                }
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(theme.elevSurface2, in: Capsule())
                .overlay { Capsule().strokeBorder(theme.borderSubtle, lineWidth: 1) }
            }
            Spacer(minLength: 4)
            if let usage = turn.usage {
                HStack(spacing: 5) {
                    Text(contextLabel(usage)).foregroundStyle(contextTint(usage)).monospacedDigit().lineLimit(1)
                    Text("·").foregroundStyle(theme.textMuted)
                    Text("out \(formatTokens(usage.outputTokens))").foregroundStyle(theme.textSecondary).monospacedDigit().lineLimit(1)
                }
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(theme.codeBackground, in: Capsule())
                .overlay { Capsule().strokeBorder(theme.borderSubtle, lineWidth: 1) }
            }
        }
    }

    private func contextTint(_ usage: ProviderTurnUsage) -> Color {
        guard provider != "gemini", let window = usage.contextWindow, window > 0 else { return theme.textSecondary }
        let ratio = Double(usage.contextTokens) / Double(window)
        return ratio >= 0.90 ? theme.danger : (ratio >= 0.75 ? theme.warning : theme.textSecondary)
    }

    private func contextLabel(_ usage: ProviderTurnUsage) -> String {
        if provider == "gemini" { return "total in \(formatTokens(usage.contextTokens))" }
        if let window = usage.contextWindow, window > 0 {
            let pct = Int(round((Double(usage.contextTokens) / Double(window)) * 100))
            return "ctx \(formatTokens(usage.contextTokens))/\(formatTokens(window)) (\(pct)%)"
        }
        return "ctx \(formatTokens(usage.contextTokens))"
    }

    private func formatTokens(_ count: Int) -> String {
        if count >= 1_000_000 {
            return count % 1_000_000 == 0 ? "\(count / 1_000_000)M" : String(format: "%.1fM", Double(count) / 1_000_000.0)
        }
        if count >= 1_000 {
            return count % 1_000 == 0 ? "\(count / 1_000)k" : String(format: "%.1fk", Double(count) / 1_000.0)
        }
        return "\(count)"
    }
}

private struct SubAgentsStrip: View {
    @Environment(\.buddiesTheme) private var theme
    let subAgents: [SubAgent]

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(subAgents) { agent in
                    let tint = color(for: agent.status)
                    HStack(spacing: 5) {
                        Circle().fill(tint).frame(width: 6.5, height: 6.5)
                        Text(agent.description).font(.caption2.weight(.semibold)).foregroundStyle(theme.textEmphasis).lineLimit(1).frame(maxWidth: 160)
                        if agent.toolUses > 0 {
                            Text("\(agent.toolUses) tools").font(.system(size: 10, weight: .medium, design: .monospaced)).foregroundStyle(theme.textMuted).monospacedDigit()
                        }
                    }
                    .padding(.horizontal, 8.5).padding(.vertical, 4)
                    .background(theme.elevSurface2, in: Capsule())
                    .overlay {
                        Capsule().strokeBorder(agent.status == .running || agent.status == .error ? tint.opacity(0.35) : theme.borderSubtle, lineWidth: 1)
                    }
                }
            }
        }
    }

    private func color(for status: SubAgentStatus) -> Color {
        switch status {
        case .pending: theme.warning
        case .running: theme.ai
        case .completed: theme.success
        case .error: theme.danger
        }
    }
}

private struct QueuedMessagesStrip: View {
    @Environment(\.buddiesTheme) private var theme
    let messages: [QueuedMessage]
    let onPromote: (String) -> Void
    let onCancel: (String) -> Void
    let onClearAll: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                HStack(spacing: 5) {
                    Image(systemName: "clock.arrow.circlepath").font(.caption2.weight(.semibold)).foregroundStyle(theme.queueBright)
                    Text("QUEUED (\(messages.count))").font(.system(size: 10, weight: .bold, design: .monospaced)).foregroundStyle(theme.queueBright)
                }
                Spacer()
                if !messages.isEmpty {
                    Button("Clear all", action: onClearAll).font(.caption2.weight(.semibold)).foregroundStyle(theme.danger).buttonStyle(.plain)
                }
            }
            ForEach(messages) { item in
                let shape = RoundedRectangle(cornerRadius: BuddiesTheme.Radius.sm, style: .continuous)
                HStack(spacing: BuddiesTheme.Spacing.sm) {
                    Text(item.content).font(.caption).foregroundStyle(theme.textPrimary).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                    if item.status == .sending {
                        ProgressView().controlSize(.mini).tint(theme.queueBright)
                    } else {
                        Button { onPromote(item.id) } label: {
                            Image(systemName: "arrow.up.circle.fill").font(.body).foregroundStyle(theme.primary)
                        }
                        .buttonStyle(.plain).accessibilityLabel("Promote queued message")
                        Button { onCancel(item.id) } label: {
                            Image(systemName: "xmark.circle.fill").font(.body).foregroundStyle(theme.textMuted)
                        }
                        .buttonStyle(.plain).accessibilityLabel("Cancel queued message")
                    }
                }
                .padding(.horizontal, 10).padding(.vertical, 6.5)
                .background(theme.elevSurface1, in: shape)
                .overlay { shape.strokeBorder(theme.borderSubtle, lineWidth: 1) }
            }
        }
        .frame(maxWidth: 820)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, BuddiesTheme.Spacing.md)
        .padding(.vertical, BuddiesTheme.Spacing.sm)
        .background { ZStack { theme.paneBase; theme.queueSoft.opacity(theme.isLight ? 0.55 : 0.45) } }
        .overlay(alignment: .top) { HairlineDivider(color: theme.queue.opacity(0.32), thickness: 1) }
    }
}

// MARK: - DM Notice, Turn Diagnostics, Sending, Out-of-Tokens & Restart Recovery

private struct DmChannelsNoticeBar: View {
    @Environment(\.buddiesTheme) private var theme
    let isRefreshing: Bool
    let onOpenDm: () -> Void
    let onRefreshContext: () -> Void

    var body: some View {
        HStack(spacing: BuddiesTheme.Spacing.sm) {
            Image(systemName: "bubble.left.and.bubble.right")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(theme.primary)

            Text("Buddy DM generation")
                .font(.caption2.weight(.medium))
                .foregroundStyle(theme.textSecondary)
                .lineLimit(1)

            Spacer(minLength: 4)

            Button("Open DM", action: onOpenDm)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(theme.primary)
                .buttonStyle(.plain)

            Text("·")
                .font(.caption2)
                .foregroundStyle(theme.textMuted)

            Button(action: onRefreshContext) {
                if isRefreshing {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(theme.textSecondary)
                } else {
                    Text("Refresh context")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(theme.textEmphasis)
                }
            }
            .buttonStyle(.plain)
            .disabled(isRefreshing)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(theme.elevSurface2, in: RoundedRectangle(cornerRadius: BuddiesTheme.Radius.sm, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: BuddiesTheme.Radius.sm, style: .continuous)
                .strokeBorder(theme.borderSubtle, lineWidth: 1)
        }
    }
}

private struct TurnDiagnosticsPill: View {
    @Environment(\.buddiesTheme) private var theme
    let snapshot: TurnDiagnosticsSnapshot

    private var tint: Color {
        switch snapshot.tone {
        case .neutral: theme.textSecondary
        case .active: theme.aiBright
        case .success: theme.success
        case .warning: theme.warning
        case .danger: theme.danger
        }
    }

    private var background: Color {
        switch snapshot.tone {
        case .neutral: theme.elevSurface2
        case .active: theme.aiSoft
        case .success: theme.successSoft
        case .warning: theme.warningSoft
        case .danger: theme.dangerSoft
        }
    }

    private var showsTrail: Bool {
        snapshot.tone == .warning || snapshot.tone == .danger || snapshot.isSilenceNotice
    }

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(tint)
                .frame(width: 6, height: 6)

            Text(snapshot.label)
                .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                .foregroundStyle(tint)
                .lineLimit(1)

            if let duration = snapshot.durationText, !duration.isEmpty {
                Text(duration)
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(theme.textEmphasis)
                    .monospacedDigit()
                    .lineLimit(1)
            }

            if showsTrail, let activity = snapshot.lastActivityText, !activity.isEmpty {
                Text("· \(activity)")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(theme.textSecondary)
                    .lineLimit(1)
            }

            if showsTrail, let reason = snapshot.reasonText, !reason.isEmpty {
                Text("· \(reason)")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(tint.opacity(0.9))
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 8.5)
        .padding(.vertical, 3.5)
        .background(background, in: Capsule())
        .overlay {
            Capsule().strokeBorder(tint.opacity(0.3), lineWidth: 1)
        }
        .accessibilityLabel(snapshot.title)
    }
}

private struct CurrentSendingMessageBanner: View {
    @Environment(\.buddiesTheme) private var theme
    let text: String

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: BuddiesTheme.Spacing.sm) {
                ProgressView()
                    .controlSize(.mini)
                    .tint(theme.aiBright)

                Text("CURRENT")
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(theme.aiBright)

                Text(text)
                    .font(.caption)
                    .foregroundStyle(theme.textPrimary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: 820)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, BuddiesTheme.Spacing.md)
            .padding(.vertical, 7)
        }
        .background(theme.aiSoft.opacity(theme.isLight ? 0.55 : 0.42))
        .overlay(alignment: .top) {
            Rectangle()
                .fill(theme.ai.opacity(0.32))
                .frame(height: 1)
        }
    }
}

private struct OutOfTokensRetryBanner: View {
    @Environment(\.buddiesTheme) private var theme
    let onRetry: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: BuddiesTheme.Spacing.sm) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(theme.warning)

                Text("This harness is out of tokens.")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(theme.textEmphasis)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Button("Retry with model…", action: onRetry)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(theme.primary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(theme.elevSurface2, in: Capsule())
                    .overlay {
                        Capsule().strokeBorder(theme.primary.opacity(0.32), lineWidth: 1)
                    }
                    .buttonStyle(.plain)
            }
            .frame(maxWidth: 820)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, BuddiesTheme.Spacing.md)
            .padding(.vertical, 8)
        }
        .background(theme.warningSoft.opacity(theme.isLight ? 0.72 : 0.5))
        .overlay(alignment: .top) {
            Rectangle()
                .fill(theme.warning.opacity(0.35))
                .frame(height: 1)
        }
    }
}

private struct RestartRecoveryBanner: View {
    @Environment(\.buddiesTheme) private var theme
    let message: String
    let queuedCount: Int
    let isResuming: Bool
    let onContinue: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: BuddiesTheme.Spacing.sm) {
                Image(systemName: "arrow.clockwise.circle.fill")
                    .font(.subheadline)
                    .foregroundStyle(theme.warning)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Interrupted by server restart")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(theme.textEmphasis)
                    Text(message)
                        .font(.caption2)
                        .foregroundStyle(theme.textSecondary)
                        .lineLimit(1)
                    if queuedCount > 0 {
                        Text("Resubmit last message (\(queuedCount) queued)")
                            .font(.caption2)
                            .foregroundStyle(theme.textMuted)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Button(action: onContinue) {
                    if isResuming {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(theme.primary)
                    } else {
                        Text("Continue")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(theme.primary)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(theme.elevSurface2, in: Capsule())
                .overlay {
                    Capsule().strokeBorder(theme.primary.opacity(0.32), lineWidth: 1)
                }
                .buttonStyle(.plain)
                .disabled(isResuming)

                Button("Dismiss", action: onDismiss)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(theme.textSecondary)
                    .buttonStyle(.plain)
                    .disabled(isResuming)
            }
            .frame(maxWidth: 820)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, BuddiesTheme.Spacing.md)
            .padding(.vertical, 8)
        }
        .background(theme.warningSoft.opacity(theme.isLight ? 0.65 : 0.45))
        .overlay(alignment: .top) {
            Rectangle()
                .fill(theme.warning.opacity(0.35))
                .frame(height: 1)
        }
    }
}
