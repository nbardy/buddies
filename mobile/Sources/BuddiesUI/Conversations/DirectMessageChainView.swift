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
    @Environment(\.dismiss) private var dismiss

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
    @State private var composerText: String = ""
    @State private var attachments: [MediaAttachmentUpload] = []
    @State private var optimisticSendingText: String?
    @State private var lightboxItem: ChannelFeedLightboxItem?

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

    private var pendingQueue: [QueuedMessage] {
        (activeDetail?.queue ?? []).filter { $0.status == .pending }
    }

    private var serverSendingMessage: QueuedMessage? {
        guard let id = viewedConversationId else { return nil }
        return store.currentSendingMessage(for: id)
    }

    private var isRunning: Bool {
        guard let id = viewedConversationId else { return false }
        return store.hasActiveTurn(conversationId: id) || optimisticSendingText != nil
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
        guard !isRunning, activeDetail?.latestAttempt?.terminalCause == .outOfTokens else { return nil }
        return ConversationsStore.lastUserMessageText(in: activeMessages)
    }

    private var canRefreshContext: Bool {
        isViewingLatest && !isStartingNewChat && (activeMessages.count + (activeDetail?.queue.count ?? 0) > 0)
    }

    public var body: some View {
        VStack(spacing: 0) {
            dmNoticeStrip

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: BuddiesTheme.Spacing.md) {
                        if isLoadingChain && visibleGenerations.isEmpty {
                            VStack(spacing: BuddiesTheme.Spacing.md) {
                                SkeletonRowView(showsAvatar: false, lineCount: 2)
                                SkeletonRowView(showsAvatar: true, lineCount: 3)
                            }
                            .padding(.top, BuddiesTheme.Spacing.md)
                        } else if let chainError, visibleGenerations.isEmpty {
                            InlineErrorCard(message: chainError, retryTitle: "Retry") {
                                Task { await loadChain() }
                            }
                            .padding(.top, BuddiesTheme.Spacing.md)
                        } else {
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
                            }

                            ForEach(Array(visibleGenerations.enumerated()), id: \.element) { idx, genId in
                                let timelineIndex = hiddenEarlierCount + idx
                                let prevId = timelineIndex > 0 ? timeline[timelineIndex - 1] : nil
                                if let prevId {
                                    generationDivider(currentId: genId, previousId: prevId)
                                }
                                generationMessages(conversationId: genId)
                            }

                            if !activeStreamingText.isEmpty {
                                dmStreamingBubble(text: activeStreamingText)
                                    .id("dm-stream")
                            } else if isRunning {
                                dmThinkingRow
                                    .id("dm-thinking")
                            } else if activeMessages.isEmpty && visibleGenerations.count == 1 {
                                EmptyStateView(
                                    icon: "bubble.left.and.bubble.right",
                                    title: "Message \(buddyName)",
                                    message: "Send a message to start this direct conversation."
                                )
                                .padding(.top, BuddiesTheme.Spacing.xl)
                            }
                        }

                        Color.clear
                            .frame(height: 1)
                            .id("dm-bottom")
                    }
                    .frame(maxWidth: 820)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, BuddiesTheme.Spacing.lg)
                    .padding(.vertical, BuddiesTheme.Spacing.md)
                }
                .background(theme.paneCenter)
                .onChange(of: activeMessages.count) { _, newCount in
                    if let id = viewedConversationId, newCount > 0 {
                        store.markMessagesSeen(conversationId: id, count: newCount)
                    }
                    proxy.scrollTo("dm-bottom", anchor: .bottom)
                }
                .onChange(of: activeStreamingText) { _, newValue in
                    guard !newValue.isEmpty else { return }
                    proxy.scrollTo("dm-bottom", anchor: .bottom)
                }
                .onChange(of: viewedConversationId) { _, _ in
                    proxy.scrollTo("dm-bottom", anchor: .bottom)
                }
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
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                if let chainError, !visibleGenerations.isEmpty {
                    InlineErrorCard(message: chainError, retryTitle: "Dismiss") {
                        self.chainError = nil
                    }
                    .padding(.horizontal, BuddiesTheme.Spacing.md)
                }

                if outOfTokensRetryText != nil {
                    HStack(spacing: BuddiesTheme.Spacing.sm) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(theme.warning)
                        Text("This harness is out of tokens.")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(theme.textEmphasis)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button("Retry with model…") {
                            isPresentingRetrySheet = true
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(theme.primary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(theme.elevSurface2, in: Capsule())
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, BuddiesTheme.Spacing.md)
                    .padding(.vertical, 8)
                    .background(theme.warningSoft.opacity(theme.isLight ? 0.72 : 0.5))
                }

                if let sending = serverSendingMessage?.content ?? optimisticSendingText {
                    HStack(spacing: BuddiesTheme.Spacing.sm) {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(theme.aiBright)
                        Text("CURRENT")
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(theme.aiBright)
                        Text(sending)
                            .font(.caption)
                            .foregroundStyle(theme.textPrimary)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.horizontal, BuddiesTheme.Spacing.md)
                    .padding(.vertical, 7)
                    .background(theme.aiSoft.opacity(theme.isLight ? 0.55 : 0.42))
                }

                if !pendingQueue.isEmpty, let id = viewedConversationId {
                    dmQueueStrip(conversationId: id)
                }

                if let id = viewedConversationId {
                    NativeComposerBar(
                        text: $composerText,
                        mode: .conversation(isRunning: isRunning, queueCount: pendingQueue.count),
                        buddies: [],
                        voice: voice,
                        attachments: $attachments,
                        isSending: store.uploading.contains(id),
                        onSend: { sendDraft(to: id, interrupt: false) },
                        onInterruptAndSend: { sendDraft(to: id, interrupt: true) },
                        onStop: { stopTurn(conversationId: id) },
                        onAttachmentError: { chainError = $0 },
                        draftKey: ConversationsStore.draftKey(for: id)
                    )
                }
            }
        }
        .sheet(item: $lightboxItem) { item in
            ChannelFeedImageLightboxSheet(item: item)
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
                    await applyBuddyModel(config)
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
        let showBar = !isViewingLatest || canRefreshContext
        if showBar {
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
            Rectangle().fill(theme.borderSubtle).frame(height: 1)
            Text(label)
                .font(.caption2.weight(.medium))
                .foregroundStyle(theme.textMuted)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Rectangle().fill(theme.borderSubtle).frame(height: 1)
        }
        .padding(.vertical, BuddiesTheme.Spacing.xs)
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

    @ViewBuilder
    private func generationMessages(conversationId: String) -> some View {
        let msgs = store.messagesByConversation[conversationId] ?? []
        ForEach(Array(msgs.enumerated()), id: \.offset) { _, message in
            dmMessageRow(message: message)
        }
    }

    @ViewBuilder
    private func dmMessageRow(message: ConversationMessage) -> some View {
        let text = message.body.plainText
        switch message.role {
        case .user:
            HStack {
                Spacer(minLength: 36)
                VStack(alignment: .trailing, spacing: 4) {
                    MarkdownContentView(
                        text,
                        resolveMediaURL: { connection.mediaURL(for: $0) },
                        onOpenImage: { lightboxItem = ChannelFeedLightboxItem(url: $0, alt: $1) }
                    )
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(
                        theme.bgUserMessage,
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                    )
                    .overlay {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(theme.user.opacity(0.28), lineWidth: 1)
                    }
                    RelativeTimestampText(date: message.timestamp.date, style: .compact)
                }
            }
        case .assistant:
            VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.xs) {
                HStack(spacing: BuddiesTheme.Spacing.sm) {
                    AvatarView(id: buddyId, name: buddyName, size: 22, shape: .squircle)
                    Text(buddyName)
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(theme.textBright)
                    Spacer(minLength: 4)
                    RelativeTimestampText(date: message.timestamp.date, style: .compact)
                }
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    MarkdownContentView(
                        text,
                        resolveMediaURL: { connection.mediaURL(for: $0) },
                        onOpenImage: { lightboxItem = ChannelFeedLightboxItem(url: $0, alt: $1) }
                    )
                }
            }
            .padding(14)
            .buddiesElevation(.level1, cornerRadius: 12, specularTop: true)
        case .system:
            Text(text)
                .font(.caption)
                .foregroundStyle(theme.textSecondary)
                .padding(.horizontal, BuddiesTheme.Spacing.md)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(theme.codeBackground, in: RoundedRectangle(cornerRadius: BuddiesTheme.Radius.sm, style: .continuous))
        }
    }

    private func dmStreamingBubble(text: String) -> some View {
        VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.xs) {
            HStack(spacing: 6) {
                Circle()
                    .fill(theme.aiBright)
                    .frame(width: 6.5, height: 6.5)
                Text("STREAMING")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(theme.aiBright)
            }
            MarkdownContentView(text)
        }
        .padding(14)
        .buddiesElevation(.level1, cornerRadius: BuddiesTheme.Radius.md, borderColor: theme.ai.opacity(0.45), specularTop: true)
    }

    private var dmThinkingRow: some View {
        HStack(spacing: BuddiesTheme.Spacing.sm) {
            ProgressView()
                .controlSize(.small)
                .tint(theme.aiBright)
            Text("\(buddyName) is replying…")
                .font(.caption.weight(.medium))
                .foregroundStyle(theme.textSecondary)
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .buddiesElevation(.level1, cornerRadius: BuddiesTheme.Radius.md, specularTop: true)
    }

    private func dmQueueStrip(conversationId: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("QUEUED (\(pendingQueue.count))")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(theme.queueBright)
                Spacer()
                Button("Clear all") {
                    Task {
                        try? await store.clearQueue(conversationId: conversationId)
                    }
                }
                .font(.caption2.weight(.semibold))
                .foregroundStyle(theme.danger)
                .buttonStyle(.plain)
            }
            ForEach(pendingQueue) { item in
                HStack(spacing: BuddiesTheme.Spacing.sm) {
                    Text(item.content)
                        .font(.caption)
                        .foregroundStyle(theme.textPrimary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button {
                        Task { try? await store.promoteQueuedMessage(conversationId: conversationId, messageId: item.id) }
                    } label: {
                        Image(systemName: "arrow.up.circle.fill")
                            .foregroundStyle(theme.primary)
                    }
                    .buttonStyle(.plain)
                    Button {
                        Task { try? await store.cancelQueuedMessage(conversationId: conversationId, messageId: item.id) }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(theme.textMuted)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, BuddiesTheme.Spacing.md)
        .padding(.vertical, BuddiesTheme.Spacing.sm)
        .background(theme.queueSoft.opacity(theme.isLight ? 0.5 : 0.35))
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
            if let viewed = viewedConversationId {
                let count = store.messagesByConversation[viewed]?.count ?? 0
                if count > 0 {
                    store.markMessagesSeen(conversationId: viewed, count: count)
                }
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

    private func sendDraft(to targetId: String, interrupt: Bool) {
        let draft = composerText
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let staged = attachments
        guard !trimmed.isEmpty || !staged.isEmpty else { return }
        let key = ConversationsStore.draftKey(for: targetId)
        composerText = ""
        attachments = []
        chainError = nil
        ComposerDraftStore.shared.clear(for: key)
        optimisticSendingText = trimmed.isEmpty ? "Sending attachments…" : trimmed
        Task {
            do {
                try await store.sendMessage(
                    conversationId: targetId,
                    content: trimmed,
                    attachments: staged,
                    interrupt: interrupt
                )
                optimisticSendingText = nil
                Haptics.notification(.success)
            } catch {
                optimisticSendingText = nil
                if viewedConversationId == targetId {
                    composerText = [draft, composerText].filter { !$0.isEmpty }.joined(separator: "\n")
                    attachments.insert(contentsOf: staged, at: 0)
                } else {
                    let existing = ComposerDraftStore.shared.load(for: key).text
                    let merged = [draft, existing].filter { !$0.isEmpty }.joined(separator: "\n")
                    ComposerDraftStore.shared.save(ComposerDraft(text: merged), for: key)
                }
                chainError = error.localizedDescription
                Haptics.notification(.error)
            }
        }
    }

    private func stopTurn(conversationId: String) {
        Task {
            do {
                try await store.stopConversation(id: conversationId)
                Haptics.impact(.medium)
            } catch {
                chainError = error.localizedDescription
                Haptics.notification(.error)
            }
        }
    }
}
