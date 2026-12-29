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

    @State private var drafts: [String: ConversationDraft] = [:]
    @State private var editing = false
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

    private var pendingQueuedMessages: [QueuedMessage] {
        (detail?.queue ?? []).filter { $0.status == .pending }
    }

    private var optimisticSendingText: String? { drafts[conversationId]?.sending }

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
        if case .buddy(_, _, .foreground) = row?.kind, let row {
            guard detail?.queue.isEmpty == true, store.historyErrors[conversationId] == nil else { return nil }
            return ConversationTranscriptPresentation.retryMessage(row: row, attempt: detail?.latestAttempt, messages: messages)
        }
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
            if !editing { statusHeaderStrip }
            if let error = store.historyErrors[conversationId] {
                HStack(spacing: 12) {
                    Label("Couldn’t load messages. \(error)", systemImage: "exclamationmark.circle")
                        .foregroundStyle(theme.danger)
                    Spacer(minLength: 0)
                    Button("Retry") { Task { await loadHistory() } }
                        .disabled(isLoadingInitial)
                        .frame(minHeight: 44)
                }
                .font(.subheadline)
                .padding(.horizontal, MessageRowMetrics.horizontalPadding)
            }

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if isLoadingInitial && messages.isEmpty && streamingText.isEmpty {
                            FeedSkeletonView(count: 3, showsAvatar: true)
                        } else if messages.isEmpty && streamingText.isEmpty && !isRunning && store.historyErrors[conversationId] == nil {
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
                                    isContinuation: messages.last?.role == .assistant,
                                    streamingText: streamingText,
                                    runState: row?.run ?? .running,
                                    author: assistantAuthor,
                                    authorBuddy: resolvedBuddy,
                                    buddyNames: buddyNamesById,
                                    resolveMediaURL: { connection.mediaURL(for: $0) },
                                    onOpenImage: { lightboxItem = ImageLightboxItem(url: $0, alt: $1) }
                                )
                                .id(streamingText.isEmpty ? "live-thinking" : "live-stream")
                            } else if outOfTokensRetryText == nil && restartRecoveryPrompt == nil {
                                UnansweredReply(id: conversationId, store: store, error: $actionError) { isPresentingConfig = true }
                            }
                        }

                        conversationFooter
                        Color.clear.frame(height: 1).id(FeedAnchor.bottom)
                    }
                    .frame(maxWidth: 820, alignment: .leading)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, BuddiesTheme.Spacing.sm)
                }
                .scrollDismissesKeyboard(.interactively)
                .background(theme.paneCenter)
                .modifier(FeedScroll(proxy: proxy, latest: messages.last?.timestamp, isOwner: messages.last?.role == .user))
                .id(conversationId)
                .onChange(of: messages.count) { _, count in
                    if count > 0 { store.markMessagesSeen(conversationId: conversationId) }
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
            ConversationComposer(
                id: conversationId, store: store, voice: voice, drafts: $drafts, error: $actionError, editing: $editing
            )
            .id(conversationId)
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
            await loadHistory()
            if !Task.isCancelled { await loadDmChainIfNeeded() }
        }
    }

    private func loadHistory() async {
        isLoadingInitial = messages.isEmpty
        await store.openConversation(id: conversationId)
        guard !Task.isCancelled else { return }
        if !messages.isEmpty { store.markMessagesSeen(conversationId: conversationId) }
        isLoadingInitial = false
    }

    @ViewBuilder
    private var conversationFooter: some View {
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
        ConversationQueue(id: conversationId, store: store, sending: optimisticSendingText)
        ComposerErrorBanner(message: $actionError, paneTier: .center)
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

    // MARK: - Top Status Strip (DM Notice, Diagnostics, Sub-agents, Usage)

    @ViewBuilder
    private var statusHeaderStrip: some View {
        let subAgents = detail?.subAgents ?? []
        let latestTurn = detail?.latestTurn
        let latestAttempt = detail?.latestAttempt
        let hasUsage = latestTurn?.usage != nil || (latestTurn?.observedModel?.isEmpty == false)
        let shouldTick = isRunning || (latestAttempt.map { TurnDiagnosticsSnapshot.isNonterminal($0.state) } ?? false)
        let showStrip = isForegroundBuddyDM || !subAgents.isEmpty || hasUsage || latestAttempt != nil || isRunning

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
                        diagnosticsRow(now: context.date)
                    }
                } else if latestAttempt != nil {
                    diagnosticsRow(now: Date())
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
    private func diagnosticsRow(now: Date) -> some View {
        let diagnostics = TurnDiagnosticsSnapshot.build(
            attempt: detail?.latestAttempt,
            isTurnActive: isRunning,
            now: now
        )
        if let diagnostics {
            TurnDiagnosticsPill(snapshot: diagnostics)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else if isRunning {
            HStack(spacing: 5) {
                ProgressView().controlSize(.mini).tint(theme.aiBright)
                Text(optimisticSendingText != nil ? "Sending…" : "Running")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(theme.aiBright)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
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

    private func toggleDone(_ row: ConversationRow) {
        Haptics.impact(.medium)
        runAction {
            try await store.setDone(conversationId: conversationId, done: !row.done)
            Haptics.notification(.success)
        }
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
                    let key = group.key(conversationId: conversationId, firstTimestamp: messages[msgIndex].timestamp)
                    let text = message.body.plainText
                    TranscriptEntry(
                        key: key, avatar: MessageAvatarView(isOwner: true, fallbackId: "owner", fallbackName: "You"),
                        continuation: isContinuation, date: group.date, reason: nil, prose: text, voice: voice
                    ) {
                        MarkdownContentView(text, resolveMediaURL: resolveMediaURL, onOpenImage: onOpenImage, buddyNames: buddyNames)
                    }
                    .id(key)
                case .system:
                    let quota = ConversationTranscriptPresentation.isQuotaNotice(message)
                    Label(message.body.plainText, systemImage: quota ? "exclamationmark.circle" : "info.circle")
                        .font(.footnote)
                        .foregroundStyle(quota ? theme.danger : theme.textSecondary)
                        .textSelection(.enabled)
                        .padding(.leading, MessageRowMetrics.contentLeadingInset)
                        .padding(.trailing, MessageRowMetrics.horizontalPadding)
                        .padding(.vertical, 6)
                case .assistant:
                    EmptyView()
                }
            case let .assistant(reply):
                let key = group.key(conversationId: conversationId, firstTimestamp: messages[reply.firstIndex].timestamp)
                TranscriptEntry(
                    key: key, avatar: MessageAvatarView(buddy: authorBuddy, fallbackId: author.id, fallbackName: author.name, tappableBuddyId: tappableBuddyId),
                    continuation: false, date: group.date, reason: reply.completionReason, prose: reply.proseForSpeech, voice: voice
                ) {
                    ReplyContent(group: reply, buddyNames: buddyNames, resolveMediaURL: resolveMediaURL, onOpenImage: onOpenImage)
                }
                .id(key)
            }
        }
    }
}

// Pattern: one-definition (docs/patterns.md#one-definition)
// One copy, read-aloud and header implementation for either side of a conversation.
private struct TranscriptEntry<Content: View>: View {
    @Environment(\.buddiesTheme) private var theme
    let key: String
    let avatar: MessageAvatarView
    let continuation: Bool
    let date: Date
    let reason: CompletionReason?
    let prose: String
    let voice: VoiceCoordinator
    @ViewBuilder let content: Content
    @State private var didCopy = false

    private var isSpeaking: Bool { voice.isSpeaking && voice.currentItem?.sourceId == key }

    var body: some View {
        MessageRowView(isContinuation: continuation) {
            avatar
        } header: {
            if !continuation {
                MessageHeader(name: avatar.fallbackName, buddyId: avatar.tappableBuddyId, time: RelativeTimestampText(date: date)) {
                    if let reason, reason != .success { completionPill(reason) }
                }
            }
        } body: {
            content
        } footer: {
            if didCopy || isSpeaking || (!avatar.isOwner && !prose.isEmpty) {
                HStack(spacing: 14) {
                    if isSpeaking || (!avatar.isOwner && !prose.isEmpty) {
                        MessageSpeakButton(isSpeaking: isSpeaking, action: toggleSpeak)
                    }
                    if didCopy { MessageCopyFeedbackLabel(text: "Copied") }
                }
            }
        }
        .contextMenu {
            MessageTextContextMenuItems(text: prose, isSpeaking: isSpeaking, onCopy: {
                ClipboardHelper.copy(prose)
                Haptics.notification(.success)
                didCopy = true
            }, onToggleSpeak: toggleSpeak)
        }
        .task(id: didCopy) {
            guard didCopy else { return }
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { didCopy = false }
        }
    }

    private func toggleSpeak() {
        if isSpeaking { voice.stopSpeaking() }
        else { voice.speak(text: prose, sourceId: key, authorName: avatar.fallbackName) }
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

private struct ReplyContent: View {
    let group: ConversationTranscriptPresentation.AssistantGroup
    let buddyNames: [String: String]
    let resolveMediaURL: (String) -> URL?
    let onOpenImage: (URL, String) -> Void
    @State private var showsActivity = false

    var body: some View {
        if let summary = group.activitySummary {
            MessageActivity(title: summary, expanded: showsActivity) { showsActivity.toggle() }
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
            ExpeditionReceiptLine(id: id)
        case let .buddyBuilderResult(event):
            BuddyBuilderReceiptRow(event: event)
        case let .buddyWorkerThread(thread):
            ReceiptLine(icon: "arrow.branch", tint: theme.primary, text: thread.label)
        case let .swarmLaunch(command):
            ReceiptLine(icon: "square.grid.2x2.fill", tint: theme.meta, text: command, monospaced: true)
        case let .unknown(kind):
            ReceiptLine(icon: "questionmark.square.dashed", tint: theme.textMuted, text: "Part: \(kind)", monospaced: true)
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

private struct ReceiptLine: View {
    @Environment(\.buddiesTheme) private var theme
    let icon: String
    let tint: Color
    let text: String
    var detail: String? = nil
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
        .padding(.vertical, 4)
    }
}

private struct ExpeditionReceiptLine: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.openDestination) private var openDestination
    let id: String

    var body: some View {
        let tint = theme.primary
        Button {
            Haptics.impact(.light)
            openDestination(.expedition(id: id))
        } label: {
            ReceiptLine(
                icon: "map.fill",
                tint: tint,
                text: "Expedition",
                detail: id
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
    let isContinuation: Bool
    let streamingText: String
    let runState: RunState
    let author: ConversationTranscriptPresentation.AuthorIdentity
    let authorBuddy: Buddy?
    let buddyNames: [String: String]
    let resolveMediaURL: (String) -> URL?
    let onOpenImage: (URL, String) -> Void

    var body: some View {
        MessageRowView(isContinuation: isContinuation) {
            MessageAvatarView(buddy: authorBuddy, fallbackId: author.id, fallbackName: author.name)
        } header: {
            HStack(spacing: 7) {
                if !isContinuation { MessageAuthorLabel(author.name) }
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

// MARK: - Usage and subagents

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
