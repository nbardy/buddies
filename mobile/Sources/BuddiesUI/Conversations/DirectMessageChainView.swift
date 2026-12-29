import BuddiesCore
import BuddiesVoice
import BuddiesWire
import SwiftUI

/// Stitched Buddy DM chain view mirroring desktop `ChannelDm` (`client/src/components/buddies/ChannelDm.tsx`).
/// Loads all live DM generations for a Buddy, collapses earlier chats behind "Show N earlier chats",
/// draws harness/model change dividers, syncs the Buddy's default profile from the header model picker,
/// and sends directly into the active generation with draft persistence and optimistic send feedback.
public struct DirectMessageChainView: View {
    @Environment(\.buddiesTheme) private var theme

    public let buddyId: String
    private let connection: AppConnectionStore
    private let voice: VoiceCoordinator

    @State private var generations: [String] = []
    @State private var activeConversationId: String?
    @State private var earlierShown: Bool = false
    @State private var isLoadingChain: Bool = true
    @State private var isStartingNewChat: Bool = false
    @State private var isPresentingModelSheet: Bool = false
    @State private var isPresentingRetrySheet: Bool = false
    @State private var chainError: String?
    @State private var drafts: [String: ConversationDraft] = [:]
    @State private var editing = false
    @State private var lightboxItem: ImageLightboxItem?

    public init(buddyId: String, connection: AppConnectionStore, voice: VoiceCoordinator) {
        self.buddyId = buddyId
        self.connection = connection
        self.voice = voice
    }

    private var store: ConversationsStore {
        connection.conversationsStore
    }

    private var buddy: Buddy? {
        connection.buddy(for: buddyId)
    }

    private var buddyName: String {
        buddy?.name ?? "Buddy"
    }

    private var providers: [CatalogProvider] {
        connection.providerCatalog?.providers ?? []
    }

    private var latestConversationId: String? {
        generations.last
    }

    private var viewedConversationId: String? {
        activeConversationId ?? latestConversationId
    }

    private var isViewingLatest: Bool {
        guard let viewed = viewedConversationId, let latest = latestConversationId else { return true }
        return viewed == latest
    }

    private var timeline: [String] {
        guard let viewed = viewedConversationId else { return [] }
        return isViewingLatest ? generations : [viewed]
    }

    private var hiddenEarlierCount: Int {
        guard !earlierShown, timeline.count > 1 else { return 0 }
        return timeline.count - 1
    }

    private var visibleGenerations: [String] {
        Array(timeline.dropFirst(hiddenEarlierCount))
    }

    private var activeRow: ConversationRow? {
        guard let id = viewedConversationId else { return nil }
        return store.rowById[id] ?? store.details[id]?.row
    }

    private var activeDetail: ConversationDetail? {
        guard let id = viewedConversationId else { return nil }
        return store.details[id]
    }

    private var activeMessages: [ConversationMessage] {
        guard let id = viewedConversationId else { return [] }
        return store.messagesByConversation[id] ?? []
    }

    private var activeStreamingText: String {
        guard let id = viewedConversationId else { return "" }
        return store.streamingText[id] ?? ""
    }

    private var isRunning: Bool {
        guard let id = viewedConversationId else { return false }
        return store.hasActiveTurn(conversationId: id) || drafts[id]?.sending != nil
    }

    private var headerModel: HeaderModelLabel {
        guard let id = viewedConversationId else {
            return HeaderModelLabel(
                model: "Model",
                effort: nil,
                isAutoLatest: false,
                fullModelName: "Model",
                providerName: "Model"
            )
        }
        return store.headerModelLabel(for: id, providers: providers, trimVendorPrefix: true)
    }

    private var outOfTokensRetryText: String? {
        guard !isRunning, activeStreamingText.isEmpty, let row = activeRow,
              store.historyErrors[row.id] == nil,
              let attempt = activeDetail?.latestAttempt, attempt.terminalCause == .outOfTokens else { return nil }
        return ConversationTranscriptPresentation.retryMessage(row: row, attempt: attempt, messages: activeMessages)
    }

    private var canRefreshContext: Bool {
        isViewingLatest && !isStartingNewChat && (activeMessages.count + (activeDetail?.queue.count ?? 0) > 0)
    }

    public var body: some View {
        VStack(spacing: 0) {
            dmNoticeStrip

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if isLoadingChain && visibleGenerations.isEmpty {
                            FeedSkeletonView(count: 3, showsAvatar: true)
                        } else if let chainError, visibleGenerations.isEmpty {
                            InlineErrorCard(message: chainError, retryTitle: "Retry") {
                                Task { await loadChain() }
                            }
                            .padding(.horizontal, BuddiesTheme.Spacing.lg)
                            .padding(.top, BuddiesTheme.Spacing.md)
                        } else {
                            let buddyNames = ChannelFeedHelpers.allBuddyNames(connection: connection)

                            if hiddenEarlierCount > 0 {
                                Button {
                                    Haptics.impact(.light)
                                    withAnimation(.easeInOut(duration: 0.2)) {
                                        earlierShown = true
                                    }
                                    Task { await loadVisibleGenerations() }
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: "clock.arrow.circlepath")
                                            .font(.caption2.weight(.semibold))
                                        Text(
                                            hiddenEarlierCount == 1
                                                ? "Show 1 earlier chat"
                                                : "Show \(hiddenEarlierCount) earlier chats"
                                        )
                                        .font(.caption.weight(.semibold))
                                    }
                                    .foregroundStyle(theme.primary)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                    .frame(maxWidth: .infinity)
                                    .background(theme.elevSurface2, in: Capsule())
                                    .overlay {
                                        Capsule().strokeBorder(theme.borderSubtle, lineWidth: 1)
                                    }
                                }
                                .buttonStyle(.plain)
                                .padding(.horizontal, BuddiesTheme.Spacing.lg)
                                .padding(.vertical, BuddiesTheme.Spacing.sm)
                            }

                            ForEach(Array(visibleGenerations.enumerated()), id: \.element) { idx, genId in
                                let timelineIndex = hiddenEarlierCount + idx
                                let prevId = timelineIndex > 0 ? timeline[timelineIndex - 1] : nil
                                if let prevId {
                                    generationDivider(currentId: genId, previousId: prevId)
                                }
                                // A plainText loop drew empty cards for tools and dropped receipts.
                                // Group each generation separately so replies never span a model change.
                                ConversationTranscriptRows(
                                    messages: store.messagesByConversation[genId] ?? [],
                                    conversationId: genId,
                                    author: .init(id: buddyId, name: buddyName),
                                    authorBuddy: buddy,
                                    tappableBuddyId: buddyId,
                                    buddyNames: buddyNames,
                                    voice: voice,
                                    resolveMediaURL: { connection.mediaURL(for: $0) },
                                    onOpenImage: { lightboxItem = ImageLightboxItem(url: $0, alt: $1) }
                                )
                                if let error = store.historyErrors[genId] {
                                    InlineErrorCard(message: "Couldn’t load messages. \(error)", retryTitle: "Retry") {
                                        Task { await store.openConversation(id: genId) }
                                    }
                                    .padding(.horizontal, MessageRowMetrics.horizontalPadding)
                                }
                            }

                            if !activeStreamingText.isEmpty || isRunning {
                                LiveResponseRow(
                                    isContinuation: activeMessages.last?.role == .assistant,
                                    streamingText: activeStreamingText,
                                    runState: activeRow?.run ?? .running,
                                    author: .init(id: buddyId, name: buddyName),
                                    authorBuddy: buddy,
                                    buddyNames: buddyNames,
                                    resolveMediaURL: { connection.mediaURL(for: $0) },
                                    onOpenImage: { lightboxItem = ImageLightboxItem(url: $0, alt: $1) }
                                )
                                .id(activeStreamingText.isEmpty ? "dm-thinking" : "dm-stream")
                            } else if let id = viewedConversationId, store.historyErrors[id] == nil {
                                if activeMessages.isEmpty && visibleGenerations.count == 1 {
                                    if isLoadingChain {
                                        FeedSkeletonView(count: 3, showsAvatar: true)
                                    } else {
                                        EmptyStateView(
                                            icon: "bubble.left.and.bubble.right",
                                            title: "Message \(buddyName)",
                                            message: "Send a message to start this direct conversation."
                                        )
                                        .padding(.top, BuddiesTheme.Spacing.xl)
                                    }
                                } else if outOfTokensRetryText != nil {
                                    MessageRetryActions {
                                        Label("Out of tokens", systemImage: "exclamationmark.triangle")
                                            .foregroundStyle(theme.warning)
                                        Button("Retry with model…") { isPresentingRetrySheet = true }
                                            .frame(minHeight: 44)
                                    }
                                    .font(.subheadline)
                                    .padding(.leading, MessageRowMetrics.contentLeadingInset)
                                    .padding(.trailing, MessageRowMetrics.horizontalPadding)
                                } else {
                                    UnansweredReply(id: id, store: store, error: $chainError, onChangeModel: { isPresentingModelSheet = true })
                                }
                            }

                            // Expanded queue rows used to push Send under the keyboard. Only the
                            // composer stays pinned. The rest of the conversation can scroll.
                            if let id = viewedConversationId {
                                ConversationQueue(id: id, store: store, sending: drafts[id]?.sending, error: $chainError)
                            } else {
                                ComposerErrorBanner(message: $chainError)
                            }
                        }

                        Color.clear.frame(height: 1).id(FeedAnchor.bottom)
                    }
                    .frame(maxWidth: 820, alignment: .leading)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, BuddiesTheme.Spacing.sm)
                }
                .scrollDismissesKeyboard(.interactively)
                .background(theme.paneCenter)
                .modifier(FeedScroll(proxy: proxy, latest: activeMessages.last?.timestamp, isOwner: activeMessages.last?.role == .user))
                .onChange(of: activeMessages.count) { _, newCount in
                    if let id = viewedConversationId, newCount > 0 {
                        store.markMessagesSeen(conversationId: id)
                    }
                }
                .id(viewedConversationId)
            }

            if let id = viewedConversationId {
                ConversationComposer(
                    id: id, store: store, voice: voice, drafts: $drafts, error: $chainError, editing: $editing
                )
                .id(id)
            }
        }
        .buddiesPane(.center)
        .navigationTitle(buddyName)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                HStack(spacing: 6) {
                    Button {
                        Haptics.impact(.light)
                        isPresentingModelSheet = true
                    } label: {
                        let providerTint = theme.providerColor(for: activeRow?.provider ?? activeDetail?.config.config.provider ?? "")
                        HStack(spacing: 5) {
                            Circle()
                                .fill(providerTint)
                                .frame(width: 6, height: 6)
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
                        .overlay {
                            Capsule().strokeBorder(providerTint.opacity(0.32), lineWidth: 1)
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(activeDetail == nil)
                    .accessibilityLabel("Default model for \(buddyName): \(headerModel.fullLabel)")

                    Menu {
                        Button {
                            startNewChat(config: activeDetail?.config.config, message: nil)
                        } label: {
                            Label(
                                canRefreshContext ? "Refresh context" : "New chat",
                                systemImage: "square.and.pencil"
                            )
                        }
                        .disabled(isStartingNewChat)

                        if !isViewingLatest, let latest = latestConversationId {
                            Button {
                                activeConversationId = latest
                                Task { await store.openConversation(id: latest) }
                            } label: {
                                Label("Latest chat", systemImage: "arrow.down.to.line")
                            }
                        }

                        Button {
                            Task { await loadChain() }
                        } label: {
                            Label("Refresh", systemImage: "arrow.clockwise")
                        }

                        if let viewed = viewedConversationId {
                            Button {
                                ClipboardHelper.copy(viewed)
                                Haptics.notification(.success)
                            } label: {
                                Label("Copy ID", systemImage: "doc.on.doc")
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.body.weight(.medium))
                            .foregroundStyle(theme.textSecondary)
                    }
                    .accessibilityLabel("Direct message actions")
                }
            }
        }
        .sheet(item: $lightboxItem) { item in
            ImageLightboxSheet(item: item)
        }
        .sheet(isPresented: $isPresentingModelSheet) {
            let fallbackProvider = providers.first(where: { $0.supportsRequiredMcp })?.id
                ?? providers.first?.id
                ?? "claude"
            ModelConfigSheet(
                title: "\(buddyName)’s Model",
                initial: activeDetail?.config.config ?? ConversationConfig(provider: fallbackProvider),
                providers: providers,
                providerFilter: { $0.supportsRequiredMcp },
                requiresMcpSupport: true,
                note: "Sets the default model for this DM and future @mentions of \(buddyName). Changing the harness or model starts a new chat; saved memory persists.",
                onApply: { config in
                    try await applyBuddyModel(config)
                }
            )
            .environment(\.buddiesTheme, theme)
            .preferredColorScheme(theme.colorScheme)
            .tint(theme.primary)
            .presentationBackground(theme.paneRaised)
        }
        .sheet(isPresented: $isPresentingRetrySheet) {
            let currentProvider = activeRow?.provider ?? activeDetail?.config.config.provider ?? ""
            let candidates = providers.filter { $0.supportsRequiredMcp && $0.id != currentProvider }
            let defaultProvider = candidates.first?.id
                ?? providers.first(where: { $0.supportsRequiredMcp })?.id
                ?? currentProvider
            ModelConfigSheet(
                title: "Retry on Another Model",
                initial: ConversationConfig(provider: defaultProvider),
                providers: providers,
                providerFilter: candidates.isEmpty
                    ? { $0.supportsRequiredMcp || $0.id == currentProvider }
                    : { $0.supportsRequiredMcp && $0.id != currentProvider },
                note: "Choose another harness to retry your last message in a new chat. Saved Buddy memory carries forward.",
                onApply: { config in
                    guard let retryText = outOfTokensRetryText else { return }
                    let response = try await store.newBuddyDirectChat(
                        buddyId: buddyId,
                        config: config,
                        message: retryText
                    )
                    await loadChain(selecting: response.conversationId)
                }
            )
            .environment(\.buddiesTheme, theme)
            .preferredColorScheme(theme.colorScheme)
            .tint(theme.primary)
            .presentationBackground(theme.paneRaised)
        }
        .task(id: buddyId) {
            await loadChain()
        }
    }

    // MARK: - Subviews

    @ViewBuilder
    private var dmNoticeStrip: some View {
        if !isViewingLatest || (!editing && canRefreshContext) {
            HStack(spacing: BuddiesTheme.Spacing.sm) {
                if !isViewingLatest, let latest = latestConversationId {
                    Image(systemName: "clock")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(theme.warning)
                    Text("Viewing earlier chat")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(theme.textSecondary)
                    Spacer(minLength: 4)
                    Button("Latest chat") {
                        activeConversationId = latest
                        Task { await store.openConversation(id: latest) }
                    }
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(theme.primary)
                    .buttonStyle(.plain)
                } else {
                    Image(systemName: "sparkles")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(theme.primary)
                    Text("Memories carry across new chats")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(theme.textSecondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Button(action: {
                        startNewChat(config: activeDetail?.config.config, message: nil)
                    }) {
                        if isStartingNewChat {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(theme.primary)
                        } else {
                            Text("Refresh context")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(theme.primary)
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(isStartingNewChat)
                }
            }
            .padding(.horizontal, BuddiesTheme.Spacing.lg)
            .padding(.vertical, 7)
            .background(theme.paneRaised)
            .overlay(alignment: .bottom) {
                Rectangle().fill(theme.borderSubtle).frame(height: 1)
            }
        }
    }

    @ViewBuilder
    private func generationDivider(currentId: String, previousId: String) -> some View {
        let currentConfig = store.details[currentId]?.config.config
        let previousConfig = store.details[previousId]?.config.config
        let label = dividerLabel(current: currentConfig, previous: previousConfig)

        HStack(spacing: 8) {
            HairlineDivider(thickness: 1)
            Text(label)
                .font(.caption2.weight(.medium))
                .foregroundStyle(theme.textMuted)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            HairlineDivider(thickness: 1)
        }
        .padding(.horizontal, BuddiesTheme.Spacing.lg)
        .padding(.vertical, BuddiesTheme.Spacing.sm)
    }

    private func dividerLabel(current: ConversationConfig?, previous: ConversationConfig?) -> String {
        guard let current else { return "Context refreshed · New chat" }
        if let previous {
            let currentSummary = modelSummary(current)
            let previousSummary = modelSummary(previous)
            if current.provider != previous.provider || currentSummary != previousSummary {
                return "New chat · switched to \(current.provider) · \(currentSummary)"
            }
        }
        return "Context refreshed · New chat"
    }

    private func modelSummary(_ config: ConversationConfig) -> String {
        let provider = providers.first(where: { $0.id == config.provider })
        switch config.model {
        case .default:
            let id = provider?.defaultModelId
            return provider?.models.first(where: { $0.id == id })?.displayName
                ?? id
                ?? provider?.shortName
                ?? config.provider
        case let .explicit(modelId, _):
            return provider?.models.first(where: { $0.id == modelId })?.displayName ?? modelId
        }
    }

    // MARK: - Actions

    private func loadChain(selecting targetId: String? = nil) async {
        isLoadingChain = generations.isEmpty
        chainError = nil
        defer { isLoadingChain = false }
        do {
            let chain = try await store.fetchDirectChain(buddyId: buddyId)
            var ids = chain.generations
            if ids.isEmpty, let http = connection.httpClient {
                let opened = try await http.openBuddyDirect(buddyId: buddyId)
                ids = [opened.conversationId]
            }
            generations = ids
            activeConversationId = targetId ?? ids.last
            await loadVisibleGenerations()
            if let viewed = viewedConversationId, !activeMessages.isEmpty {
                store.markMessagesSeen(conversationId: viewed)
            }
        } catch {
            chainError = error.localizedDescription
        }
    }

    private func loadVisibleGenerations() async {
        for id in visibleGenerations {
            await store.openConversation(id: id)
        }
    }

    private func startNewChat(config: ConversationConfig?, message: String?) {
        guard !isStartingNewChat else { return }
        isStartingNewChat = true
        chainError = nil
        Task {
            defer { isStartingNewChat = false }
            do {
                let response = try await store.newBuddyDirectChat(
                    buddyId: buddyId,
                    config: config,
                    message: message
                )
                Haptics.notification(.success)
                await loadChain(selecting: response.conversationId)
            } catch {
                chainError = error.localizedDescription
                Haptics.notification(.error)
            }
        }
    }

    private func applyBuddyModel(_ config: ConversationConfig) async throws {
        guard let viewedId = viewedConversationId else { return }
        let targetId = try await store.applyConfig(config, to: viewedId, providers: providers)
        // Always sync the Buddy's default profile so @mentions match this DM pick.
        _ = try? await store.updateBuddyDefault(buddyId: buddyId, config: config)
        await connection.refreshOverview()
        if targetId != viewedId {
            await loadChain(selecting: targetId)
        } else {
            await store.openConversation(id: viewedId)
        }
    }
}
