import BuddiesCore
import BuddiesVoice
import BuddiesWire
import SwiftUI

/// Full conversation transcript view with live streaming text, inline tool activity,
/// AskUserQuestion cards, expedition receipts, Kokoro read-aloud, sub-agent strip,
/// token usage pill, queue controls, model config sheet, and pinned composer bar.
public struct ConversationDetailView: View {
    @Environment(\.buddiesTheme) private var theme

    public let conversationId: String
    private let connection: AppConnectionStore
    private let voice: VoiceCoordinator
    private let onOpenConversation: (String) -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var composerText: String = ""
    @State private var attachments: [MediaAttachmentUpload] = []
    @State private var lightboxItem: ChannelFeedLightboxItem?
    @State private var nextChat: String?
    @State private var isPresentingConfig: Bool = false
    @State private var isConfirmingDelete: Bool = false
    @State private var actionError: String?
    @State private var isLoadingInitial: Bool = false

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

    private var store: ConversationsStore {
        connection.conversationsStore
    }

    private var row: ConversationRow? {
        store.rowById[conversationId] ?? store.details[conversationId]?.row
    }

    private var detail: ConversationDetail? {
        store.details[conversationId]
    }

    private var messages: [ConversationMessage] {
        store.messagesByConversation[conversationId] ?? []
    }

    private var streamingText: String {
        store.streamingText[conversationId] ?? ""
    }

    private var isRunning: Bool {
        row?.run == .running || row?.run == .streaming
    }

    private var queuedMessages: [QueuedMessage] {
        detail?.queue ?? []
    }

    private var resolvedBuddyName: String? {
        guard let row, case let .buddy(buddyId, _, _) = row.kind else { return nil }
        return connection.buddy(for: buddyId)?.name
    }

    private var resolvedProviderName: String? {
        guard let providerId = row?.provider ?? detail?.config.config.provider else { return nil }
        if let provider = connection.providerCatalog?.providers.first(where: { $0.id == providerId }) {
            return provider.shortName.isEmpty ? provider.displayName : provider.shortName
        }
        return providerId
    }

    private var assistantAuthor: ConversationTranscriptPresentation.AuthorIdentity {
        ConversationTranscriptPresentation.assistantAuthor(
            row: row,
            buddyName: resolvedBuddyName,
            providerName: resolvedProviderName
        )
    }

    private var displayTitle: String {
        if case .buddy(_, _, .foreground) = row?.kind, let resolvedBuddyName {
            return resolvedBuddyName
        }
        let fallback = resolvedBuddyName ?? "Conversation"
        if let label = row?.label {
            return ConversationTranscriptPresentation.cleanNavigationTitle(label, fallback: fallback)
        }
        return fallback
    }

    private var activeModelChipLabel: String {
        if let observed = detail?.latestTurn.observedModel, !observed.isEmpty {
            return observed
        }
        if let resolved = detail?.config.resolution.resolvedValue?.modelId, !resolved.isEmpty {
            return resolved
        }
        if let providerId = row?.provider ?? detail?.config.config.provider {
            if let provider = connection.providerCatalog?.providers.first(where: { $0.id == providerId }) {
                return provider.shortName.isEmpty ? provider.displayName : provider.shortName
            }
            return providerId
        }
        return "Model"
    }

    public var body: some View {
        VStack(spacing: 0) {
            statusHeaderStrip

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: BuddiesTheme.Spacing.xl) {
                        if isLoadingInitial && messages.isEmpty && streamingText.isEmpty {
                            VStack(spacing: BuddiesTheme.Spacing.md) {
                                SkeletonRowView(showsAvatar: false, lineCount: 2)
                                SkeletonRowView(showsAvatar: true, lineCount: 3)
                                SkeletonRowView(showsAvatar: false, lineCount: 2)
                            }
                            .padding(.top, BuddiesTheme.Spacing.md)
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
                                voice: voice,
                                resolveMediaURL: { connection.mediaURL(for: $0) },
                                onOpenImage: { lightboxItem = ChannelFeedLightboxItem(url: $0, alt: $1) }
                            )

                            if !streamingText.isEmpty {
                                LiveStreamingBubble(text: streamingText)
                                    .id("live-stream")
                            } else if isRunning {
                                ThinkingIndicatorRow(runState: row?.run ?? .running)
                                    .id("live-thinking")
                            }
                        }

                        Color.clear
                            .frame(height: 1)
                            .id("bottom-anchor")
                    }
                    .frame(maxWidth: 820)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, BuddiesTheme.Spacing.lg)
                    .padding(.vertical, BuddiesTheme.Spacing.md)
                }
                .background(theme.paneCenter)
                .onChange(of: messages.count) { _, _ in
                    scrollToBottom(proxy: proxy, animated: true)
                }
                .onChange(of: streamingText) { _, newValue in
                    guard !newValue.isEmpty else { return }
                    scrollToBottom(proxy: proxy, animated: false)
                }
                .onChange(of: isLoadingInitial) { _, loading in
                    if !loading {
                        scrollToBottom(proxy: proxy, animated: false)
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
                    Button {
                        Haptics.impact(.light)
                        isPresentingConfig = true
                    } label: {
                        let providerTint = theme.providerColor(for: row?.provider ?? detail?.config.config.provider ?? "")
                        HStack(spacing: 5) {
                            Circle()
                                .fill(providerTint)
                                .frame(width: 6, height: 6)
                            Text(activeModelChipLabel)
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
                            Capsule()
                                .strokeBorder(providerTint.opacity(0.32), lineWidth: 1)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Configure provider and model")
                    .disabled(detail == nil)

                    Menu {
                        Button {
                            Task { await store.openConversation(id: conversationId) }
                        } label: {
                            Label("Refresh", systemImage: "arrow.clockwise")
                        }

                        if let row {
                            Button {
                                toggleDone(row)
                            } label: {
                                Label(
                                    row.done ? "Reopen" : "Mark Done",
                                    systemImage: row.done ? "arrow.uturn.backward" : "checkmark.circle"
                                )
                            }
                        }

                        Button {
                            ClipboardHelper.copy(conversationId)
                            Haptics.notification(.success)
                        } label: {
                            Label("Copy ID", systemImage: "doc.on.doc")
                        }

                        Divider()

                        Button(role: .destructive) {
                            isConfirmingDelete = true
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.body.weight(.medium))
                            .foregroundStyle(theme.textSecondary)
                    }
                    .accessibilityLabel("Conversation actions")
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                if let actionError {
                    InlineErrorCard(message: actionError, retryTitle: "Dismiss") { self.actionError = nil }
                        .padding(.horizontal, BuddiesTheme.Spacing.md)
                }
                if !queuedMessages.isEmpty {
                    QueuedMessagesStrip(
                        messages: queuedMessages,
                        onPromote: promoteQueuedMessage,
                        onCancel: cancelQueuedMessage,
                        onClearAll: clearAllQueued
                    )
                }

                NativeComposerBar(
                    text: $composerText,
                    mode: .conversation(isRunning: isRunning, queueCount: queuedMessages.count),
                    buddies: [],
                    voice: voice,
                    attachments: $attachments,
                    isSending: store.uploading.contains(conversationId),
                    onSend: { sendDraft(interrupt: false) },
                    onInterruptAndSend: { sendDraft(interrupt: true) },
                    onStop: stopRunningTurn,
                    onAttachmentError: { actionError = $0 }
                )
            }
        }
        .sheet(item: $lightboxItem) { item in
            ChannelFeedImageLightboxSheet(item: item)
        }
        .sheet(isPresented: $isPresentingConfig, onDismiss: {
            // Push after the sheet closes so Back returns to the original chat, including its draft.
            if let nextChat {
                self.nextChat = nil
                onOpenConversation(nextChat)
            }
        }) {
            ConversationConfigSheet(
                conversationId: conversationId,
                connection: connection,
                onNewChat: { nextChat = $0 }
            )
            .environment(\.buddiesTheme, theme)
            .preferredColorScheme(theme.colorScheme)
            .tint(theme.primary)
            .presentationBackground(theme.paneRaised)
        }
        .confirmationDialog(
            "Delete Conversation?",
            isPresented: $isConfirmingDelete,
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                deleteConversation()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the conversation and its transcript from the server.")
        }
        .task(id: conversationId) {
            isLoadingInitial = messages.isEmpty
            await store.openConversation(id: conversationId)
            isLoadingInitial = false
        }
    }

    // MARK: - Top Status Strip (Sub-agents & Turn Usage)

    @ViewBuilder
    private var statusHeaderStrip: some View {
        let subAgents = detail?.subAgents ?? []
        let latestTurn = detail?.latestTurn
        let hasUsage = latestTurn?.usage != nil || (latestTurn?.observedModel?.isEmpty == false)

        if !subAgents.isEmpty || hasUsage {
            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.xs) {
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
            }
            .background(theme.paneRaised)
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(theme.borderSubtle)
                    .frame(height: 1)
            }
        }
    }

    // MARK: - Actions

    private func sendDraft(interrupt: Bool) {
        let draft = composerText
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let staged = attachments
        guard !trimmed.isEmpty || !staged.isEmpty else { return }
        // Clear before awaiting admission. On rejection restore this send without erasing later edits.
        composerText = ""
        attachments = []
        actionError = nil
        Task {
            do {
                try await store.sendMessage(
                    conversationId: conversationId, content: trimmed, attachments: staged, interrupt: interrupt
                )
                Haptics.notification(.success)
            } catch {
                composerText = [draft, composerText].filter { !$0.isEmpty }.joined(separator: "\n")
                attachments.insert(contentsOf: staged, at: 0)
                actionError = error.localizedDescription
                Haptics.notification(.error)
            }
        }
    }

    private func stopRunningTurn() {
        Task {
            do {
                try await store.stopConversation(id: conversationId)
                Haptics.impact(.medium)
            } catch {
                actionError = error.localizedDescription
                Haptics.notification(.error)
            }
        }
    }

    private func promoteQueuedMessage(_ messageId: String) {
        Haptics.impact(.light)
        Task {
            do {
                try await store.promoteQueuedMessage(conversationId: conversationId, messageId: messageId)
            } catch {
                actionError = error.localizedDescription
                Haptics.notification(.error)
            }
        }
    }

    private func cancelQueuedMessage(_ messageId: String) {
        Haptics.impact(.light)
        Task {
            do {
                try await store.cancelQueuedMessage(conversationId: conversationId, messageId: messageId)
            } catch {
                actionError = error.localizedDescription
                Haptics.notification(.error)
            }
        }
    }

    private func clearAllQueued() {
        Haptics.impact(.medium)
        Task {
            do {
                try await store.clearQueue(conversationId: conversationId)
            } catch {
                actionError = error.localizedDescription
                Haptics.notification(.error)
            }
        }
    }

    private func toggleDone(_ row: ConversationRow) {
        Haptics.impact(.medium)
        Task {
            do {
                try await store.setDone(conversationId: conversationId, done: !row.done)
                Haptics.notification(.success)
            } catch {
                actionError = error.localizedDescription
                Haptics.notification(.error)
            }
        }
    }

    private func deleteConversation() {
        Task {
            do {
                try await store.deleteConversation(id: conversationId)
                Haptics.notification(.success)
                dismiss()
            } catch {
                actionError = error.localizedDescription
                Haptics.notification(.error)
            }
        }
    }

    private func scrollToBottom(proxy: ScrollViewProxy, animated: Bool) {
        if animated {
            withAnimation(.easeOut(duration: 0.22)) {
                proxy.scrollTo("bottom-anchor", anchor: .bottom)
            }
        } else {
            proxy.scrollTo("bottom-anchor", anchor: .bottom)
        }
    }
}

// MARK: - Transcript rows

struct ConversationTranscriptRows: View {
    @Environment(\.buddiesTheme) private var theme
    let messages: [ConversationMessage]
    let conversationId: String
    let author: ConversationTranscriptPresentation.AuthorIdentity
    let voice: VoiceCoordinator
    let resolveMediaURL: (String) -> URL?
    let onOpenImage: (URL, String) -> Void

    var body: some View {
        ForEach(ConversationTranscriptPresentation.groupMessages(messages), id: \.id) { group in
            switch group {
            case let .single(_, message):
                switch message.role {
                case .user:
                    userRow(message)
                case .system:
                    Label(message.body.plainText, systemImage: "info.circle")
                        .font(.caption)
                        .foregroundStyle(theme.textSecondary)
                        .textSelection(.enabled)
                case .assistant:
                    EmptyView() // Always grouped by groupMessages.
                }
            case let .assistant(reply):
                AssistantMessageGroupRow(
                    group: reply,
                    messageKey: "\(conversationId):\(reply.firstIndex)",
                    author: author,
                    voice: voice,
                    resolveMediaURL: resolveMediaURL,
                    onOpenImage: onOpenImage
                )
            }
        }
    }

    private func userRow(_ message: ConversationMessage) -> some View {
        VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.xs) {
            HStack(spacing: BuddiesTheme.Spacing.sm) {
                Text("You")
                    .font(.subheadline.bold())
                    .foregroundStyle(theme.user)
                RelativeTimestampText(date: message.timestamp.date, style: .compact)
            }
            let text = message.body.plainText
            if text.contains("![") {
                MarkdownContentView(text, resolveMediaURL: resolveMediaURL, onOpenImage: onOpenImage)
            } else {
                Text(text)
                    .font(BuddiesTheme.postBodyFont)
                    .foregroundStyle(theme.textBright)
                    .textSelection(.enabled)
            }
        }
    }
}

private struct AssistantMessageGroupRow: View {
    @Environment(\.buddiesTheme) private var theme

    let group: ConversationTranscriptPresentation.AssistantGroup
    let messageKey: String
    let author: ConversationTranscriptPresentation.AuthorIdentity
    let voice: VoiceCoordinator
    let resolveMediaURL: (String) -> URL?
    let onOpenImage: (URL, String) -> Void

    @State private var showsActivity = false

    var body: some View {
        let prose = group.proseForSpeech
        let isSpeakingThis = voice.isSpeaking && voice.currentItem?.sourceId == messageKey

        VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.sm) {
            HStack(spacing: BuddiesTheme.Spacing.sm) {
                AvatarView(id: author.id, name: author.name, size: 22, shape: .squircle)

                Text(author.name)
                    .font(.subheadline.bold())
                    .foregroundStyle(theme.textBright)
                    .lineLimit(1)

                RelativeTimestampText(date: group.timestamp.date, style: .compact)

                if let reason = group.completionReason {
                    completionBadge(reason)
                }

                Spacer(minLength: 4)

                if !prose.isEmpty {
                    Button {
                        Haptics.impact(.light)
                        if isSpeakingThis {
                            voice.stopSpeaking()
                        } else {
                            voice.speak(text: prose, sourceId: messageKey, authorName: author.name)
                        }
                    } label: {
                        Image(systemName: isSpeakingThis ? "stop.circle.fill" : "speaker.wave.2")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(isSpeakingThis ? theme.danger : theme.textSecondary)
                            .frame(width: 36, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(isSpeakingThis ? "Stop reading aloud" : "Read aloud")
                }
            }

            if let summary = group.activitySummary {
                Button {
                    showsActivity.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: showsActivity ? "chevron.down" : "chevron.right")
                            .font(.caption2.bold())
                            .frame(width: 12)
                        Text(summary)
                            .font(.footnote)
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
                    ContentPartView(
                        part: part,
                        resolveMediaURL: resolveMediaURL,
                        onOpenImage: onOpenImage
                    )
                case let .toolCalls(tools):
                    if showsActivity {
                        ForEach(Array(tools.enumerated()), id: \.offset) { _, tool in
                            ToolCallRow(tool: tool)
                        }
                    }
                }
            }
        }
    }

    private func completionBadge(_ reason: CompletionReason) -> some View {
        let (label, color): (String, Color) = switch reason {
        case .success: ("Done", theme.success)
        case .error: ("Error", theme.danger)
        case .outOfTokens: ("Token limit", theme.warning)
        case .killed: ("Stopped", theme.warning)
        }
        return Text(label)
            .font(.system(size: 10, weight: .semibold, design: .rounded))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.14), in: Capsule())
            .overlay {
                Capsule().strokeBorder(color.opacity(0.30), lineWidth: 1)
            }
    }
}

// MARK: - Content parts

private struct ContentPartView: View {
    @Environment(\.buddiesTheme) private var theme
    let part: ContentPart
    let resolveMediaURL: (String) -> URL?
    let onOpenImage: (URL, String) -> Void

    var body: some View {
        switch part {
        case let .text(text):
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                MarkdownContentView(text, resolveMediaURL: resolveMediaURL, onOpenImage: onOpenImage)
            }
        case let .tool(name, input, displayText, status):
            ToolCallRow(tool: .init(name: name, input: input, displayText: displayText, status: status))
        case let .question(question):
            AskUserQuestionCard(question: question)
        case let .expedition(id):
            ExpeditionReceiptChip(id: id)
        case let .buddyBuilderResult(event):
            BuddyBuilderReceiptCard(event: event)
        case let .buddyWorkerThread(thread):
            BuddyWorkerThreadChip(thread: thread)
        case let .swarmLaunch(command):
            SwarmLaunchChip(command: command)
        case let .unknown(kind):
            HStack(spacing: 5) {
                Image(systemName: "questionmark.square.dashed")
                    .font(.caption2)
                Text("Part: \(kind)")
                    .font(.caption2.monospaced())
            }
            .foregroundStyle(theme.textMuted)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(theme.codeBackground, in: Capsule())
            .overlay {
                Capsule().strokeBorder(theme.borderSubtle, lineWidth: 1)
            }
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
                Text(tool.name)
                    .font(.caption.monospaced())
                    .foregroundStyle(theme.textSecondary)
                if let text = tool.displayText, !text.isEmpty {
                    Text(text)
                        .font(.footnote)
                }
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
                    Text(payload)
                        .font(.caption.monospaced())
                }
            }
            .textSelection(.enabled)
            .foregroundStyle(theme.textPrimary)
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            HStack {
                Text(tool.title)
                    .foregroundStyle(theme.textEmphasis)
                Spacer()
                if let status = tool.status, !status.isEmpty {
                    Text(status)
                        .foregroundStyle(tool.failed ? theme.danger : theme.textSecondary)
                }
            }
            .font(.footnote)
            .frame(minHeight: 32)
            .contentShape(Rectangle())
        }
        .tint(theme.textSecondary)
        .padding(.leading, BuddiesTheme.Spacing.lg)
    }

    private static func prettyJSON(_ value: JSONValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value),
              let string = String(data: data, encoding: .utf8) else {
            return String(describing: value)
        }
        return string
    }
}

private struct AskUserQuestionCard: View {
    @Environment(\.buddiesTheme) private var theme
    let question: AskUserQuestion

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous)
        VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.sm) {
            HStack(spacing: 6) {
                Image(systemName: "questionmark.bubble.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(theme.aiBright)
                Text(question.questions.count == 1 ? "QUESTION" : "QUESTIONS (\(question.questions.count))")
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(theme.aiBright)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(theme.aiSoft, in: RoundedRectangle(cornerRadius: 6, style: .continuous))

            ForEach(Array(question.questions.enumerated()), id: \.offset) { _, item in
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        if let header = item.header, !header.isEmpty {
                            Text(header.uppercased())
                                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                .foregroundStyle(theme.ai)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(theme.aiSoft.opacity(0.65), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                        }
                        if item.multiSelect == true {
                            Text("Multi-select")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(theme.textMuted)
                        }
                    }

                    Text(item.question)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(theme.textEmphasis)
                        .textSelection(.enabled)

                    if !item.options.isEmpty {
                        VStack(alignment: .leading, spacing: 5) {
                            ForEach(Array(item.options.enumerated()), id: \.offset) { _, option in
                                let optShape = RoundedRectangle(cornerRadius: BuddiesTheme.Radius.sm, style: .continuous)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(option.label)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(theme.textEmphasis)
                                    if let desc = option.description, !desc.isEmpty {
                                        Text(desc)
                                            .font(.caption2)
                                            .foregroundStyle(theme.textMuted)
                                    }
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(theme.elevSurface2, in: optShape)
                                .overlay {
                                    optShape.strokeBorder(theme.borderSubtle, lineWidth: 1)
                                }
                            }
                        }
                    }
                }
            }
        }
        .padding(BuddiesTheme.Spacing.md)
        .background(theme.aiSoft.opacity(theme.isLight ? 0.36 : 0.24), in: shape)
        .buddiesElevation(
            .level1,
            cornerRadius: BuddiesTheme.Radius.md,
            borderColor: theme.ai.opacity(0.32),
            specularTop: true
        )
    }
}

private struct ExpeditionReceiptChip: View {
    @Environment(\.buddiesTheme) private var theme
    let id: String
    @State private var copied = false

    var body: some View {
        let tint = copied ? theme.success : theme.primary
        Button {
            ClipboardHelper.copy(id)
            Haptics.notification(.success)
            copied = true
            Task {
                try? await Task.sleep(for: .seconds(1.4))
                copied = false
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: copied ? "checkmark" : "map.fill")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(tint)
                Text("Expedition")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(theme.textEmphasis)
                Text(id)
                    .font(.caption2.monospaced())
                    .foregroundStyle(theme.textSecondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(copied ? theme.successSoft : theme.primarySoft, in: Capsule())
            .overlay {
                Capsule().strokeBorder(tint.opacity(0.32), lineWidth: 1)
            }
            .shadow(
                color: Color.black.opacity(theme.keyShadowOpacity * 0.35),
                radius: 2,
                x: 0,
                y: 1
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Copy expedition ID \(id)")
    }
}

private struct BuddyBuilderReceiptCard: View {
    @Environment(\.buddiesTheme) private var theme
    let event: BuddyBuilderEvent

    var body: some View {
        let (kicker, kickerColor, icon, title, subtitle): (String, Color, String, String, String?) = switch event {
        case let .created(result):
            ("CREATED", theme.success, "person.badge.plus", result.buddy.name, result.buddy.role)
        case let .updated(result, revision):
            ("UPDATED · R\(revision)", theme.ai, "person.crop.circle.badge.checkmark", result.buddy.name, result.buddy.role)
        case let .workCreated(result, project):
            ("WORK", theme.primary, "briefcase.fill", project.title, result.buddy.name)
        case let .unknown(action):
            ("BUILDER", theme.meta, "sparkles", action, nil)
        }

        return HStack(spacing: BuddiesTheme.Spacing.sm) {
            Image(systemName: icon)
                .font(.caption.weight(.semibold))
                .foregroundStyle(kickerColor)
                .frame(width: 28, height: 28)
                .background(
                    kickerColor.opacity(0.16),
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                )

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(kicker)
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(kickerColor)
                    Text(title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(theme.textEmphasis)
                        .lineLimit(1)
                }
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundStyle(theme.textSecondary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .buddiesElevation(
            .level1,
            cornerRadius: BuddiesTheme.Radius.sm,
            borderColor: kickerColor.opacity(0.28),
            specularTop: true
        )
    }
}

private struct BuddyWorkerThreadChip: View {
    @Environment(\.buddiesTheme) private var theme
    let thread: BuddyWorkerThread

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "arrow.branch")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(theme.primary)
            Text(thread.label)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(theme.textEmphasis)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(theme.elevSurface1, in: Capsule())
        .overlay {
            Capsule().strokeBorder(theme.borderSubtle, lineWidth: 1)
        }
        .shadow(
            color: Color.black.opacity(theme.keyShadowOpacity * 0.35),
            radius: 2,
            x: 0,
            y: 1
        )
    }
}

private struct SwarmLaunchChip: View {
    @Environment(\.buddiesTheme) private var theme
    let command: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "square.grid.2x2.fill")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(theme.meta)
            Text(command)
                .font(.caption2.monospaced())
                .foregroundStyle(theme.textPrimary)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(theme.elevSurface1, in: Capsule())
        .overlay {
            Capsule().strokeBorder(theme.meta.opacity(0.30), lineWidth: 1)
        }
        .shadow(
            color: Color.black.opacity(theme.keyShadowOpacity * 0.35),
            radius: 2,
            x: 0,
            y: 1
        )
    }
}

// MARK: - Live response

struct LiveStreamingBubble: View {
    @Environment(\.buddiesTheme) private var theme
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.sm) {
            Label("Writing…", systemImage: "pencil")
                .font(.caption.weight(.medium))
                .foregroundStyle(theme.aiBright)
            MarkdownContentView(text)
        }
    }
}

struct ThinkingIndicatorRow: View {
    @Environment(\.buddiesTheme) private var theme
    let runState: RunState

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var phase = false

    var body: some View {
        HStack(spacing: BuddiesTheme.Spacing.sm) {
            HStack(spacing: 4) {
                ForEach(0..<3, id: \.self) { index in
                    Circle()
                        .fill(index == 1 ? theme.primaryBright : theme.aiBright)
                        .frame(width: 6, height: 6)
                        .scaleEffect(reduceMotion ? 1.0 : (phase ? 1.15 : 0.65))
                        .opacity(reduceMotion ? 0.85 : (phase ? 1.0 : 0.35))
                        .animation(
                            reduceMotion
                                ? .none
                                : .easeInOut(duration: 0.62)
                                    .repeatForever(autoreverses: true)
                                    .delay(Double(index) * 0.16),
                            value: phase
                        )
                }
            }
            .padding(.horizontal, 2)

            Text(runState == .streaming ? "Streaming response…" : "Working…")
                .font(.caption.weight(.medium))
                .foregroundStyle(theme.textSecondary)

            Spacer()
        }
        .onAppear {
            guard !reduceMotion else { return }
            phase = true
        }
    }
}

// MARK: - Usage & Sub-agents Strips

private struct TurnUsageBar: View {
    @Environment(\.buddiesTheme) private var theme
    let turn: TurnObservation
    let provider: String?

    var body: some View {
        HStack(spacing: BuddiesTheme.Spacing.sm) {
            if let model = turn.observedModel, !model.isEmpty {
                HStack(spacing: 4.5) {
                    Image(systemName: "cpu")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(theme.primary)
                    Text(model)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(theme.textEmphasis)
                        .lineLimit(1)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(theme.elevSurface2, in: Capsule())
                .overlay {
                    Capsule().strokeBorder(theme.borderSubtle, lineWidth: 1)
                }
            }

            Spacer(minLength: 4)

            if let usage = turn.usage {
                let ctxColor = contextTint(usage)
                HStack(spacing: 5) {
                    Text(contextLabel(usage))
                        .foregroundStyle(ctxColor)
                        .monospacedDigit()
                        .lineLimit(1)
                    Text("·")
                        .foregroundStyle(theme.textMuted)
                    Text("out \(formatTokens(usage.outputTokens))")
                        .foregroundStyle(theme.textSecondary)
                        .monospacedDigit()
                        .lineLimit(1)
                }
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(theme.codeBackground, in: Capsule())
                .overlay {
                    Capsule().strokeBorder(theme.borderSubtle, lineWidth: 1)
                }
            }
        }
    }

    private func contextTint(_ usage: ProviderTurnUsage) -> Color {
        guard provider != "gemini", let window = usage.contextWindow, window > 0 else {
            return theme.textSecondary
        }
        let ratio = Double(usage.contextTokens) / Double(window)
        if ratio >= 0.90 { return theme.danger }
        if ratio >= 0.75 { return theme.warning }
        return theme.textSecondary
    }

    private func contextLabel(_ usage: ProviderTurnUsage) -> String {
        // agy totals all requests in the turn, including repeated cache reads (5.9M in one DM).
        if provider == "gemini" { return "total in \(formatTokens(usage.contextTokens))" }
        if let window = usage.contextWindow, window > 0 {
            let pct = Int(round((Double(usage.contextTokens) / Double(window)) * 100))
            return "ctx \(formatTokens(usage.contextTokens))/\(formatTokens(window)) (\(pct)%)"
        }
        return "ctx \(formatTokens(usage.contextTokens))"
    }

    private func formatTokens(_ count: Int) -> String {
        if count >= 1_000_000 {
            let value = Double(count) / 1_000_000.0
            return count % 1_000_000 == 0 ? "\(count / 1_000_000)M" : String(format: "%.1fM", value)
        }
        if count >= 1_000 {
            let value = Double(count) / 1_000.0
            return count % 1_000 == 0 ? "\(count / 1_000)k" : String(format: "%.1fk", value)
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
                        Circle()
                            .fill(tint)
                            .frame(width: 6.5, height: 6.5)
                        Text(agent.description)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(theme.textEmphasis)
                            .lineLimit(1)
                            .frame(maxWidth: 160)
                        if agent.toolUses > 0 {
                            Text("\(agent.toolUses) tools")
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .foregroundStyle(theme.textMuted)
                                .monospacedDigit()
                        }
                    }
                    .padding(.horizontal, 8.5)
                    .padding(.vertical, 4)
                    .background(theme.elevSurface2, in: Capsule())
                    .overlay {
                        Capsule()
                            .strokeBorder(
                                agent.status == .running || agent.status == .error
                                    ? tint.opacity(0.35)
                                    : theme.borderSubtle,
                                lineWidth: 1
                            )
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

// MARK: - Queued Messages Strip

private struct QueuedMessagesStrip: View {
    @Environment(\.buddiesTheme) private var theme
    let messages: [QueuedMessage]
    let onPromote: (String) -> Void
    let onCancel: (String) -> Void
    let onClearAll: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    HStack(spacing: 5) {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(theme.queueBright)
                        Text("QUEUED (\(messages.count))")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(theme.queueBright)
                    }

                    Spacer()

                    if messages.count > 1 {
                        Button("Clear all", action: onClearAll)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(theme.danger)
                            .buttonStyle(.plain)
                    }
                }

                ForEach(messages) { item in
                    let itemShape = RoundedRectangle(cornerRadius: BuddiesTheme.Radius.sm, style: .continuous)
                    HStack(spacing: BuddiesTheme.Spacing.sm) {
                        Text(item.content)
                            .font(.caption)
                            .foregroundStyle(theme.textPrimary)
                            .lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        if item.status == .sending {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(theme.queueBright)
                        } else {
                            Button {
                                onPromote(item.id)
                            } label: {
                                Image(systemName: "arrow.up.circle.fill")
                                    .font(.body)
                                    .foregroundStyle(theme.primary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Promote queued message")

                            Button {
                                onCancel(item.id)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.body)
                                    .foregroundStyle(theme.textMuted)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Cancel queued message")
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6.5)
                    .background(theme.elevSurface1, in: itemShape)
                    .overlay {
                        itemShape.strokeBorder(theme.borderSubtle, lineWidth: 1)
                    }
                }
            }
            .frame(maxWidth: 820)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, BuddiesTheme.Spacing.md)
            .padding(.vertical, BuddiesTheme.Spacing.sm)
        }
        .background {
            ZStack {
                theme.paneBase
                theme.queueSoft.opacity(theme.isLight ? 0.55 : 0.45)
            }
        }
        .overlay(alignment: .top) {
            Rectangle()
                .fill(theme.queue.opacity(0.32))
                .frame(height: 1)
        }
    }
}

// MARK: - Model / Provider Config Sheet

private struct ConversationConfigSheet: View {
    @Environment(\.buddiesTheme) private var theme
    let conversationId: String
    let connection: AppConnectionStore
    let onNewChat: (String) -> Void

    @Environment(\.dismiss) private var dismiss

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

    private var store: ConversationsStore {
        connection.conversationsStore
    }

    private var currentState: ConversationConfigState? {
        store.details[conversationId]?.config
    }

    private var providers: [CatalogProvider] {
        connection.providerCatalog?.providers ?? []
    }

    // Reset dependent choices only for a user edit. Hydrating a non-Claude DM used to clear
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
        if !selectedModelId.isEmpty {
            return provider.models.first(where: { $0.id == selectedModelId })
        }
        return provider.models.first(where: { $0.id == provider.defaultModelId })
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

                if let currentState, case let .unavailable(_, configError, _) = currentState.resolution {
                    Section {
                        InlineErrorCard(message: configError.message)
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
                            ForEach(provider.models) { model in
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
                    if case .buddy(_, _, .foreground) = (store.rowById[conversationId] ?? store.details[conversationId]?.row)?.kind {
                        Text("Changing the model or provider in a direct message starts a new chat. Go back to see this one.")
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
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .buddiesPane(.raised)
            .navigationTitle("Model Settings")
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
                        save()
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
                loadInitialSelection()
            }
            .interactiveDismissDisabled(isSaving)
        }
        .environment(\.buddiesTheme, theme)
        .preferredColorScheme(theme.colorScheme)
        .tint(theme.primary)
        .presentationBackground(theme.paneRaised)
    }

    private func loadInitialSelection() {
        guard let config = currentState?.config else { return }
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

    private func save() {
        isSaving = true
        errorMessage = nil

        let trimmedProvider = selectedProviderId.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedModel = selectedModelId.trimmingCharacters(in: .whitespacesAndNewlines)
        let modelSelection: ModelSelection
        if let current = currentState?.config, current.provider == trimmedProvider,
           case .explicit(let saved, _) = current.model, saved == trimmedModel {
            modelSelection = current.model
        } else {
            modelSelection = trimmedModel.isEmpty ? .default : .explicit(modelId: trimmedModel)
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

        let newConfig = ConversationConfig(
            provider: trimmedProvider,
            model: modelSelection,
            reasoning: reasoningSelection
        )

        Task {
            do {
                let target = try await store.applyConfig(newConfig, to: conversationId)
                if target != conversationId { onNewChat(target) }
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
