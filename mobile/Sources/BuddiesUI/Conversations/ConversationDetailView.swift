import BuddiesCore
import BuddiesVoice
import BuddiesWire
import SwiftUI

/// Full conversation transcript view with live streaming text, collapsible tool cards,
/// AskUserQuestion cards, expedition receipts, Kokoro read-aloud, sub-agent strip,
/// token usage pill, queue controls, model config sheet, and pinned composer bar.
public struct ConversationDetailView: View {
    @Environment(\.buddiesTheme) private var theme

    public let conversationId: String
    private let connection: AppConnectionStore
    private let voice: VoiceCoordinator

    @Environment(\.dismiss) private var dismiss

    @State private var composerText: String = ""
    @State private var isSending: Bool = false
    @State private var isPresentingConfig: Bool = false
    @State private var isConfirmingDelete: Bool = false
    @State private var actionError: String?
    @State private var isLoadingInitial: Bool = false

    public init(
        conversationId: String,
        connection: AppConnectionStore,
        voice: VoiceCoordinator
    ) {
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

    private var displayTitle: String {
        if let label = row?.label.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
            return label
        }
        if let row, case let .buddy(buddyId, _, _) = row.kind, let buddy = connection.buddy(for: buddyId) {
            return buddy.name
        }
        return "Conversation"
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
                    LazyVStack(alignment: .leading, spacing: BuddiesTheme.Spacing.md) {
                        if let errorMessage = actionError {
                            InlineErrorCard(
                                message: errorMessage,
                                retryTitle: "Dismiss",
                                onRetry: { actionError = nil }
                            )
                        }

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
                            ForEach(Array(messages.enumerated()), id: \.offset) { index, message in
                                ConversationMessageRow(
                                    message: message,
                                    messageKey: "\(conversationId):\(index)",
                                    authorLabel: displayTitle,
                                    voice: voice
                                )
                                .id("msg-\(index)")
                            }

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
                        HStack(spacing: 4) {
                            Image(systemName: "slider.horizontal.3")
                                .font(.caption.weight(.semibold))
                            Text(activeModelChipLabel)
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                                .frame(maxWidth: 110)
                        }
                        .foregroundStyle(BuddiesTheme.accent)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(BuddiesTheme.accentSoft, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Configure provider and model")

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
                    }
                    .accessibilityLabel("Conversation actions")
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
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
                    isSending: isSending,
                    onSend: sendDraft,
                    onInterruptAndSend: interruptAndSendDraft,
                    onStop: stopRunningTurn
                )
            }
        }
        .sheet(isPresented: $isPresentingConfig) {
            ConversationConfigSheet(
                conversationId: conversationId,
                connection: connection
            )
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
            VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.xs) {
                if hasUsage, let latestTurn {
                    TurnUsageBar(turn: latestTurn)
                }

                if !subAgents.isEmpty {
                    SubAgentsStrip(subAgents: subAgents)
                }
            }
            .padding(.horizontal, BuddiesTheme.Spacing.lg)
            .padding(.vertical, BuddiesTheme.Spacing.sm)
            .background(theme.paneRaised)
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(theme.borderSubtle)
                    .frame(height: 1)
            }
        }
    }

    // MARK: - Actions

    private func sendDraft() {
        let trimmed = composerText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isSending else { return }
        isSending = true
        actionError = nil

        Task {
            do {
                try await store.sendMessage(conversationId: conversationId, content: trimmed)
                composerText = ""
                isSending = false
                Haptics.notification(.success)
            } catch {
                isSending = false
                actionError = error.localizedDescription
                Haptics.notification(.error)
            }
        }
    }

    private func interruptAndSendDraft() {
        let trimmed = composerText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isSending else { return }
        isSending = true
        actionError = nil

        Task {
            do {
                try await store.interruptAndSend(conversationId: conversationId, content: trimmed)
                composerText = ""
                isSending = false
                Haptics.notification(.success)
            } catch {
                isSending = false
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

// MARK: - Message Row

private struct ConversationMessageRow: View {
    @Environment(\.buddiesTheme) private var theme

    let message: ConversationMessage
    let messageKey: String
    let authorLabel: String
    let voice: VoiceCoordinator

    var body: some View {
        switch message.role {
        case .user:
            userRow
        case .assistant:
            assistantRow
        case .system:
            systemRow
        }
    }

    private var userRow: some View {
        HStack {
            Spacer(minLength: 36)
            VStack(alignment: .trailing, spacing: 4) {
                Text(message.body.plainText)
                    .font(BuddiesTheme.postBodyFont)
                    .foregroundStyle(theme.textBright)
                    .textSelection(.enabled)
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
                    .shadow(
                        color: Color.black.opacity(theme.ambientShadowOpacity * 0.6),
                        radius: 4,
                        x: 0,
                        y: 1.5
                    )

                RelativeTimestampText(date: message.timestamp.date, style: .compact)
                    .padding(.trailing, 4)
            }
        }
    }

    private var assistantRow: some View {
        let prose = message.body.plainText.trimmingCharacters(in: .whitespacesAndNewlines)
        let isSpeakingThis = voice.isSpeaking && voice.currentItem?.sourceId == messageKey

        return VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.sm) {
            HStack(spacing: BuddiesTheme.Spacing.sm) {
                AvatarView(id: authorLabel, name: authorLabel, size: 22)

                Text(authorLabel)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(theme.textBright)
                    .lineLimit(1)

                if let reason = message.completionReason, reason != .success {
                    completionBadge(reason)
                }

                Spacer(minLength: 4)

                RelativeTimestampText(date: message.timestamp.date, style: .compact)

                if !prose.isEmpty {
                    Button {
                        Haptics.impact(.light)
                        if isSpeakingThis {
                            voice.stopSpeaking()
                        } else {
                            voice.speak(text: prose, sourceId: messageKey, authorName: authorLabel)
                        }
                    } label: {
                        Image(systemName: isSpeakingThis ? "stop.circle.fill" : "speaker.wave.2")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(isSpeakingThis ? theme.danger : theme.textSecondary)
                            .frame(width: 28, height: 24)
                            .background(
                                isSpeakingThis ? theme.dangerSoft : theme.rawTextBright.withAlpha(0.07).color,
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(isSpeakingThis ? "Stop reading aloud" : "Read aloud")
                }
            }

            assistantBodyContent
        }
        .padding(14)
        .buddiesElevation(.level1, cornerRadius: 12)
    }

    @ViewBuilder
    private var assistantBodyContent: some View {
        switch message.body {
        case let .text(text):
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                MarkdownContentView(text)
            }
        case let .parts(parts):
            VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.sm) {
                ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
                    ContentPartView(part: part)
                }
            }
        }
    }

    private var systemRow: some View {
        HStack(spacing: 6) {
            Image(systemName: "info.circle")
                .font(.caption2)
                .foregroundStyle(BuddiesTheme.textTertiary)
            Text(message.body.plainText)
                .font(.caption)
                .foregroundStyle(BuddiesTheme.textSecondary)
                .textSelection(.enabled)
        }
        .padding(.horizontal, BuddiesTheme.Spacing.md)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(BuddiesTheme.codeBackground, in: RoundedRectangle(cornerRadius: BuddiesTheme.Radius.sm, style: .continuous))
    }

    private func completionBadge(_ reason: CompletionReason) -> some View {
        let (label, color): (String, Color) = switch reason {
        case .success: ("Done", BuddiesTheme.success)
        case .error: ("Error", BuddiesTheme.danger)
        case .outOfTokens: ("Token limit", BuddiesTheme.warning)
        case .killed: ("Stopped", BuddiesTheme.warning)
        }
        return Text(label)
            .font(.system(size: 10, weight: .semibold, design: .rounded))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.14), in: Capsule())
    }
}

// MARK: - Content Parts (Tool Cards, Questions, Expeditions, Receipts)

private struct ContentPartView: View {
    let part: ContentPart

    var body: some View {
        switch part {
        case let .text(text):
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                MarkdownContentView(text)
            }
        case let .tool(name, input, displayText, status):
            ToolCallDisclosureCard(
                name: name,
                input: input,
                displayText: displayText,
                status: status
            )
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
            .foregroundStyle(BuddiesTheme.textTertiary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(BuddiesTheme.codeBackground, in: Capsule())
        }
    }
}

private struct ToolCallDisclosureCard: View {
    let name: String
    let input: JSONValue?
    let displayText: String?
    let status: String?

    @State private var isExpanded = false

    private var statusColor: Color {
        switch status?.lowercased() {
        case "completed", "complete", "done", "succeeded", "success":
            return BuddiesTheme.success
        case "error", "failed":
            return BuddiesTheme.danger
        case "running", "pending", "in_progress":
            return BuddiesTheme.warning
        default:
            return BuddiesTheme.textSecondary
        }
    }

    private var formattedInput: String? {
        guard let input, !input.isNull else { return nil }
        return Self.prettyJSON(input)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: BuddiesTheme.Radius.sm, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "wrench.and.screwdriver")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(BuddiesTheme.accent)

                    Text(name)
                        .font(.caption.weight(.semibold).monospaced())
                        .foregroundStyle(BuddiesTheme.textPrimary)
                        .lineLimit(1)

                    if let status, !status.isEmpty {
                        Text(status)
                            .font(.system(size: 10, weight: .semibold, design: .rounded))
                            .foregroundStyle(statusColor)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(statusColor.opacity(0.14), in: Capsule())
                    }

                    Spacer(minLength: 4)

                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(BuddiesTheme.textTertiary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if let displayText, !displayText.isEmpty, !isExpanded {
                Text(displayText)
                    .font(.caption2)
                    .foregroundStyle(BuddiesTheme.textSecondary)
                    .lineLimit(1)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 7)
            }

            if isExpanded {
                Divider()
                    .opacity(0.6)

                VStack(alignment: .leading, spacing: 6) {
                    if let displayText, !displayText.isEmpty {
                        Text(displayText)
                            .font(.caption)
                            .foregroundStyle(BuddiesTheme.textSecondary)
                            .textSelection(.enabled)
                    }

                    if let formattedInput {
                        ScrollView(.horizontal, showsIndicators: true) {
                            Text(formattedInput)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(BuddiesTheme.textPrimary)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(8)
                        .background(BuddiesTheme.surface, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    } else {
                        Text("No input payload")
                            .font(.caption2)
                            .foregroundStyle(BuddiesTheme.textTertiary)
                    }
                }
                .padding(10)
            }
        }
        .background(BuddiesTheme.codeBackground, in: shape)
        .overlay {
            shape.strokeBorder(BuddiesTheme.hairline, lineWidth: 1)
        }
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
    let question: AskUserQuestion

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous)
        VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.sm) {
            HStack(spacing: 6) {
                Image(systemName: "questionmark.bubble.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(BuddiesTheme.accent)
                Text(question.questions.count == 1 ? "Question" : "Questions (\(question.questions.count))")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(BuddiesTheme.accent)
            }

            ForEach(Array(question.questions.enumerated()), id: \.offset) { _, item in
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        if let header = item.header, !header.isEmpty {
                            Text(header)
                                .font(.system(size: 10, weight: .semibold, design: .rounded))
                                .foregroundStyle(BuddiesTheme.textSecondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(BuddiesTheme.codeBackground, in: Capsule())
                        }
                        if item.multiSelect == true {
                            Text("Multi-select")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(BuddiesTheme.textTertiary)
                        }
                    }

                    Text(item.question)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(BuddiesTheme.textPrimary)
                        .textSelection(.enabled)

                    if !item.options.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(item.options.enumerated()), id: \.offset) { _, option in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(option.label)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(BuddiesTheme.textPrimary)
                                    if let desc = option.description, !desc.isEmpty {
                                        Text(desc)
                                            .font(.caption2)
                                            .foregroundStyle(BuddiesTheme.textSecondary)
                                    }
                                }
                                .padding(.horizontal, 9)
                                .padding(.vertical, 6)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(
                                    BuddiesTheme.surface,
                                    in: RoundedRectangle(cornerRadius: BuddiesTheme.Radius.sm, style: .continuous)
                                )
                            }
                        }
                    }
                }
            }
        }
        .padding(BuddiesTheme.Spacing.md)
        .background(BuddiesTheme.accentSoft.opacity(0.6), in: shape)
        .overlay {
            shape.strokeBorder(BuddiesTheme.accent.opacity(0.28), lineWidth: 1)
        }
    }
}

private struct ExpeditionReceiptChip: View {
    let id: String
    @State private var copied = false

    var body: some View {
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
                    .foregroundStyle(copied ? BuddiesTheme.success : BuddiesTheme.accent)
                Text("Expedition")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(BuddiesTheme.textPrimary)
                Text(id)
                    .font(.caption2.monospaced())
                    .foregroundStyle(BuddiesTheme.textSecondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(BuddiesTheme.accentSoft, in: Capsule())
            .overlay {
                Capsule().strokeBorder(BuddiesTheme.accent.opacity(0.24), lineWidth: 1)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Copy expedition ID \(id)")
    }
}

private struct BuddyBuilderReceiptCard: View {
    let event: BuddyBuilderEvent

    var body: some View {
        let (title, subtitle): (String, String?) = switch event {
        case let .created(result):
            ("Created Buddy: \(result.buddy.name)", result.buddy.role)
        case let .updated(result, revision):
            ("Updated Buddy: \(result.buddy.name) (r\(revision))", result.buddy.role)
        case let .workCreated(result, project):
            ("Created Work: \(project.title)", result.buddy.name)
        case let .unknown(action):
            ("Buddy Builder: \(action)", nil)
        }

        return HStack(spacing: BuddiesTheme.Spacing.sm) {
            Image(systemName: "person.badge.plus")
                .font(.caption.weight(.semibold))
                .foregroundStyle(BuddiesTheme.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(BuddiesTheme.textPrimary)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundStyle(BuddiesTheme.textSecondary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(BuddiesTheme.codeBackground, in: RoundedRectangle(cornerRadius: BuddiesTheme.Radius.sm, style: .continuous))
    }
}

private struct BuddyWorkerThreadChip: View {
    let thread: BuddyWorkerThread

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "arrow.branch")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(BuddiesTheme.accent)
            Text(thread.label)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(BuddiesTheme.textPrimary)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(BuddiesTheme.codeBackground, in: Capsule())
    }
}

private struct SwarmLaunchChip: View {
    let command: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "square.grid.2x2.fill")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(BuddiesTheme.accent)
            Text(command)
                .font(.caption2.monospaced())
                .foregroundStyle(BuddiesTheme.textPrimary)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(BuddiesTheme.codeBackground, in: Capsule())
    }
}

// MARK: - Live Streaming Bubble & Thinking Indicator

private struct LiveStreamingBubble: View {
    let text: String

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var cursorVisible = true

    var body: some View {
        VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.sm) {
            HStack(spacing: 6) {
                Circle()
                    .fill(BuddiesTheme.success)
                    .frame(width: 7, height: 7)
                    .opacity(reduceMotion ? 1.0 : (cursorVisible ? 1.0 : 0.35))

                Text("Streaming…")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(BuddiesTheme.success)

                Spacer()
            }

            MarkdownContentView(text)

            HStack(spacing: 0) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(BuddiesTheme.accent)
                    .frame(width: 7, height: 14)
                    .opacity(reduceMotion ? 0.85 : (cursorVisible ? 0.95 : 0.2))
                Spacer()
            }
        }
        .padding(BuddiesTheme.Spacing.md)
        .buddiesSurface(cornerRadius: BuddiesTheme.Radius.md)
        .overlay {
            RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous)
                .strokeBorder(BuddiesTheme.success.opacity(0.32), lineWidth: 1)
        }
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 0.65).repeatForever(autoreverses: true)) {
                cursorVisible.toggle()
            }
        }
    }
}

private struct ThinkingIndicatorRow: View {
    let runState: RunState

    var body: some View {
        HStack(spacing: BuddiesTheme.Spacing.sm) {
            ProgressView()
                .controlSize(.small)
                .tint(BuddiesTheme.accent)
            Text(runState == .streaming ? "Streaming response…" : "Working…")
                .font(.caption.weight(.medium))
                .foregroundStyle(BuddiesTheme.textSecondary)
            Spacer()
        }
        .padding(.horizontal, BuddiesTheme.Spacing.md)
        .padding(.vertical, 10)
        .buddiesSurface(cornerRadius: BuddiesTheme.Radius.md)
    }
}

// MARK: - Usage & Sub-agents Strips

private struct TurnUsageBar: View {
    let turn: TurnObservation

    var body: some View {
        HStack(spacing: BuddiesTheme.Spacing.sm) {
            if let model = turn.observedModel, !model.isEmpty {
                HStack(spacing: 4) {
                    Image(systemName: "cpu")
                        .font(.system(size: 10, weight: .semibold))
                    Text(model)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .lineLimit(1)
                }
                .foregroundStyle(BuddiesTheme.textPrimary)
            }

            Spacer(minLength: 4)

            if let usage = turn.usage {
                HStack(spacing: 8) {
                    Text(contextLabel(usage))
                        .monospacedDigit()
                    Text("out \(formatTokens(usage.outputTokens))")
                        .monospacedDigit()
                }
                .font(.system(size: 11, weight: .medium, design: .rounded))
                .foregroundStyle(BuddiesTheme.textSecondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(BuddiesTheme.codeBackground, in: Capsule())
            }
        }
    }

    private func contextLabel(_ usage: ProviderTurnUsage) -> String {
        if let window = usage.contextWindow, window > 0 {
            let pct = Int(round((Double(usage.contextTokens) / Double(window)) * 100))
            return "ctx \(formatTokens(usage.contextTokens))/\(formatTokens(window)) (\(pct)%)"
        }
        return "ctx \(formatTokens(usage.contextTokens))"
    }

    private func formatTokens(_ count: Int) -> String {
        if count >= 1_000_000 {
            return String(format: "%.1fM", Double(count) / 1_000_000.0)
        }
        if count >= 1_000 {
            return String(format: "%.1fk", Double(count) / 1_000.0)
        }
        return "\(count)"
    }
}

private struct SubAgentsStrip: View {
    let subAgents: [SubAgent]

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(subAgents) { agent in
                    HStack(spacing: 5) {
                        Circle()
                            .fill(color(for: agent.status))
                            .frame(width: 7, height: 7)
                        Text(agent.description)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(BuddiesTheme.textPrimary)
                            .lineLimit(1)
                            .frame(maxWidth: 160)
                        if agent.toolUses > 0 {
                            Text("\(agent.toolUses) tools")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(BuddiesTheme.textTertiary)
                                .monospacedDigit()
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(BuddiesTheme.codeBackground, in: Capsule())
                }
            }
        }
    }

    private func color(for status: SubAgentStatus) -> Color {
        switch status {
        case .pending: BuddiesTheme.warning
        case .running: BuddiesTheme.accent
        case .completed: BuddiesTheme.success
        case .error: BuddiesTheme.danger
        }
    }
}

// MARK: - Queued Messages Strip

private struct QueuedMessagesStrip: View {
    let messages: [QueuedMessage]
    let onPromote: (String) -> Void
    let onCancel: (String) -> Void
    let onClearAll: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                HStack(spacing: 5) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(BuddiesTheme.warning)
                    Text("Queued (\(messages.count))")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(BuddiesTheme.textPrimary)
                }

                Spacer()

                if messages.count > 1 {
                    Button("Clear all", action: onClearAll)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(BuddiesTheme.danger)
                        .buttonStyle(.plain)
                }
            }

            ForEach(messages) { item in
                HStack(spacing: BuddiesTheme.Spacing.sm) {
                    Text(item.content)
                        .font(.caption)
                        .foregroundStyle(BuddiesTheme.textPrimary)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if item.status == .sending {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Button {
                            onPromote(item.id)
                        } label: {
                            Image(systemName: "arrow.up.circle.fill")
                                .font(.body)
                                .foregroundStyle(BuddiesTheme.accent)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Promote queued message")

                        Button {
                            onCancel(item.id)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.body)
                                .foregroundStyle(BuddiesTheme.textTertiary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Cancel queued message")
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    BuddiesTheme.surface,
                    in: RoundedRectangle(cornerRadius: BuddiesTheme.Radius.sm, style: .continuous)
                )
            }
        }
        .padding(.horizontal, BuddiesTheme.Spacing.md)
        .padding(.vertical, BuddiesTheme.Spacing.sm)
        .background(BuddiesTheme.warning.opacity(0.08))
        .overlay(alignment: .top) {
            Rectangle()
                .fill(BuddiesTheme.warning.opacity(0.28))
                .frame(height: 1)
        }
    }
}

// MARK: - Model / Provider Config Sheet

private struct ConversationConfigSheet: View {
    let conversationId: String
    let connection: AppConnectionStore

    @Environment(\.dismiss) private var dismiss

    @State private var selectedProviderId: String = "claude"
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
                    Section("Current Status") {
                        InlineErrorCard(message: configError.message)
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                    }
                }

                Section("Provider") {
                    if !providers.isEmpty {
                        Picker("Provider", selection: $selectedProviderId) {
                            ForEach(providers) { provider in
                                Text(provider.displayName).tag(provider.id)
                            }
                        }
                        .onChange(of: selectedProviderId) { _, _ in
                            selectedModelId = ""
                            reasoningMode = .default
                            selectedEffort = ""
                        }
                    } else {
                        TextField("Provider ID", text: $selectedProviderId)
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            #endif
                    }
                }

                Section("Model") {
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
                        .onChange(of: selectedModelId) { _, _ in
                            if !effortLevels.contains(selectedEffort) {
                                selectedEffort = effortLevels.first ?? ""
                            }
                        }
                    } else {
                        TextField("Model ID (blank for default)", text: $selectedModelId)
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            #endif
                    }
                }

                Section("Reasoning Effort") {
                    Picker("Mode", selection: $reasoningMode) {
                        ForEach(ReasoningModeChoice.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: reasoningMode) { _, newValue in
                        if newValue == .explicit && selectedEffort.isEmpty {
                            selectedEffort = effortLevels.first ?? ""
                        }
                    }

                    if reasoningMode == .explicit {
                        if !effortLevels.isEmpty {
                            Picker("Level", selection: $selectedEffort) {
                                ForEach(effortLevels, id: \.self) { level in
                                    Text(level).tag(level)
                                }
                            }
                        } else {
                            TextField("Effort value", text: $selectedEffort)
                                #if os(iOS)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                #endif
                        }
                    }
                }
            }
            .navigationTitle("Model Settings")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                    .disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        save()
                    } label: {
                        if isSaving {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Text("Apply")
                                .fontWeight(.semibold)
                        }
                    }
                    .disabled(isSaving || selectedProviderId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear {
                loadInitialSelection()
            }
        }
    }

    private func loadInitialSelection() {
        guard let config = currentState?.config else {
            if let provider = store.rowById[conversationId]?.provider, !provider.isEmpty {
                selectedProviderId = provider
            } else if let first = providers.first {
                selectedProviderId = first.id
            }
            return
        }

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
        let modelSelection: ModelSelection = trimmedModel.isEmpty
            ? .default
            : .explicit(modelId: trimmedModel)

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
                try await store.updateConfig(conversationId: conversationId, patch: .replace(config: newConfig))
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
