import BuddiesCore
import BuddiesVoice
import BuddiesWire
import SwiftUI

// Pattern: one-definition (docs/patterns.md#one-definition)
// The same keyed draft backs a chat and the active generation in a Buddy DM.
// A late upload failure must never put a photo into another chat.
struct ConversationDraft {
    var text = ""
    var attachments: [MediaAttachmentUpload] = []
    var sending: String?

    mutating func restore(_ submitted: Self) {
        text = [submitted.text, text].filter { !$0.isEmpty }.joined(separator: "\n")
        attachments.insert(contentsOf: submitted.attachments, at: 0)
    }
}

struct ConversationComposer: View {
    let id: String
    let store: ConversationsStore
    let voice: VoiceCoordinator
    @Binding var drafts: [String: ConversationDraft]
    @Binding var error: String?
    @Binding var editing: Bool

    private var draft: Binding<ConversationDraft> {
        Binding(get: { drafts[id] ?? ConversationDraft() }, set: { drafts[id] = $0 })
    }

    var body: some View {
        VStack(spacing: 0) {
            // The lazy transcript can clip a newly inserted error when a long draft
            // returns. Keep the two-line explanation with the draft at every text size.
            ComposerErrorBanner(message: $error)
                .frame(maxWidth: 820)
            input.layoutPriority(1)
        }
    }

    private var input: some View {
        let busy = drafts[id]?.sending != nil || store.uploading.contains(id)
        return NativeComposerBar(
            text: draft.text,
            mode: .conversation(isRunning: store.hasActiveTurn(conversationId: id) || busy),
            voice: voice,
            attachments: draft.attachments,
            isSending: busy,
            onSend: { send(interrupt: false) },
            onInterruptAndSend: { send(interrupt: true) },
            onStop: {
                Task {
                    do {
                        try await store.stopConversation(id: id)
                        Haptics.impact(.medium)
                    } catch {
                        self.error = error.localizedDescription
                        Haptics.notification(.error)
                    }
                }
            },
            onAttachmentError: { error = $0 },
            draftKey: ConversationsStore.draftKey(for: id),
            onEditingChange: { editing = $0 }
        )
    }

    private func send(interrupt: Bool) {
        let submitted = draft.wrappedValue
        let body = submitted.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard submitted.sending == nil, !body.isEmpty || !submitted.attachments.isEmpty else { return }
        let key = ConversationsStore.draftKey(for: id)
        error = nil
        drafts[id] = ConversationDraft(sending: body.isEmpty ? "Sending attachments…" : body)
        ComposerDraftStore.shared.clear(for: key)
        Task {
            defer { drafts[id]?.sending = nil }
            do {
                try await store.sendMessage(
                    conversationId: id, content: body, attachments: submitted.attachments, interrupt: interrupt
                )
                Haptics.notification(.success)
            } catch {
                var restored = draft.wrappedValue
                restored.restore(submitted)
                drafts[id] = restored
                ComposerDraftStore.shared.save(ComposerDraft(text: restored.text), for: key)
                self.error = "Couldn’t send. \(error.localizedDescription)"
                Haptics.notification(.error)
            }
        }
    }
}

// Three queued previews plus their repeated count took 195 pt above the iPhone
// keyboard. One line in the scrollable transcript keeps the input inset bounded.
// Guard: queueSummary and the keyboard gallery in docs/mobile-native.md.
struct ConversationQueue: View {
    @Environment(\.buddiesTheme) private var theme
    let id: String
    let connection: AppConnectionStore
    let sending: String?
    @State private var showingQueue = false
    @State private var reading: String?
    @State private var lightboxItem: ImageLightboxItem?
    @State private var actionError: String?

    struct Summary: Equatable {
        let current: String?
        let pending: [QueuedMessage]

        init(_ messages: [QueuedMessage], sending: String?) {
            current = messages.first { $0.status == .sending }?.content ?? sending
            pending = messages.filter { $0.status == .pending }
        }

        var label: String? {
            if !pending.isEmpty { return "\(pending.count) queued" }
            return current == nil ? nil : "Sending…"
        }
    }

    private var store: ConversationsStore { connection.conversationsStore }
    private var summary: Summary { Summary(store.details[id]?.queue ?? [], sending: sending) }

    var body: some View {
        let queue = summary
        VStack(spacing: 0) {
            if let label = queue.label {
                Button { showingQueue = true } label: {
                    HStack(spacing: 6) {
                        Image(systemName: queue.pending.isEmpty ? "paperplane" : "clock")
                        Text(label)
                        Image(systemName: "chevron.up").imageScale(.small)
                    }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(queue.pending.isEmpty ? theme.textSecondary : theme.queueBright)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .padding(.horizontal, MessageRowMetrics.horizontalPadding)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Open message queue")
            }
        }
        // A message may start running while it is being read. Keep the sheet
        // alive independently of the button and read the selected text snapshot.
        .sheet(isPresented: $showingQueue, onDismiss: {
            reading = nil
            actionError = nil
        }) { queueSheet }
    }

    private var queueSheet: some View {
        let queue = summary
        return NavigationStack {
            List {
                if let actionError {
                    Text(actionError).foregroundStyle(theme.danger)
                }
                if queue.label == nil {
                    Text("The queue is empty.").foregroundStyle(theme.textSecondary)
                }
                if let current = queue.current {
                    Section("Current") { preview(current) }
                }
                if !queue.pending.isEmpty {
                    Section("Waiting") {
                        ForEach(queue.pending) { item in
                            HStack(spacing: 0) {
                                preview(item.content)
                                Button {
                                    run { try await store.promoteQueuedMessage(conversationId: id, messageId: item.id) }
                                } label: {
                                    Image(systemName: "arrow.up").frame(width: 44, height: 44)
                                }
                                .accessibilityLabel("Promote queued message")
                                Button(role: .destructive) {
                                    run { try await store.cancelQueuedMessage(conversationId: id, messageId: item.id) }
                                } label: {
                                    Image(systemName: "xmark").frame(width: 44, height: 44)
                                }
                                .accessibilityLabel("Cancel queued message")
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    Button("Clear all queued messages", role: .destructive) {
                        run { try await store.clearQueue(conversationId: id) }
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(theme.paneCenter)
            .navigationTitle("Message queue")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { SheetDoneButton() }
            .navigationDestination(item: $reading) { text in
                ScrollView {
                    MarkdownContentView(
                        text,
                        resolveMediaURL: { connection.mediaURL(for: $0) },
                        onOpenImage: { lightboxItem = ImageLightboxItem(url: $0, alt: $1) },
                        buddyNames: ChannelFeedHelpers.allBuddyNames(connection: connection)
                    )
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                }
                .background(theme.paneCenter)
                .navigationTitle("Message")
                .sheet(item: $lightboxItem) { ImageLightboxSheet(item: $0) }
            }
        }
        .tint(theme.primary)
        .preferredColorScheme(theme.colorScheme)
        .presentationDetents([.medium, .large])
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 320)
        #endif
    }

    private func preview(_ text: String) -> some View {
        Button { reading = text } label: {
            HStack(spacing: 8) {
                Text(ChannelFeedHelpers.plainSnippet(from: text))
                    .font(.subheadline)
                    .foregroundStyle(theme.textEmphasis)
                    .multilineTextAlignment(.leading)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(theme.textMuted)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Read full message")
    }

    private func run(_ action: @escaping () async throws -> Void) {
        actionError = nil
        Task {
            do {
                try await action()
                Haptics.impact(.light)
            } catch {
                actionError = error.localizedDescription
                Haptics.notification(.error)
            }
        }
    }
}

struct UnansweredReply: View {
    @Environment(\.buddiesTheme) private var theme
    let id: String
    let store: ConversationsStore
    @Binding var error: String?
    let onChangeModel: () -> Void
    @State private var retriedAttempt: String?

    private var messages: [ConversationMessage] { store.messagesByConversation[id] ?? [] }
    private var retryMessage: String? {
        guard store.historyErrors[id] == nil, let detail = store.details[id],
              let row = store.rowById[id] ?? detail.row, detail.queue.isEmpty,
              (store.streamingText[id] ?? "").isEmpty, !store.inFlightCommands.contains(id),
              !store.uploading.contains(id), retriedAttempt != detail.latestAttempt?.attemptId else { return nil }
        return ConversationTranscriptPresentation.retryMessage(row: row, attempt: detail.latestAttempt, messages: messages)
    }

    var body: some View {
        if let text = retryMessage {
            VStack(alignment: .leading, spacing: 4) {
                if messages.last?.role != .system {
                    Label(
                        store.details[id]?.latestAttempt?.state == .succeeded
                            ? "Gemini ended the turn without a reply."
                            : "The reply was interrupted.",
                        systemImage: "exclamationmark.circle"
                    )
                    .foregroundStyle(theme.danger)
                }
                MessageRetryActions {
                    Button { retry(text) } label: {
                        Label("Retry last message", systemImage: "arrow.clockwise").frame(minHeight: 44)
                    }
                    Button(action: onChangeModel) {
                        Text("Change model…").frame(minHeight: 44)
                    }
                }
            }
            .font(.subheadline)
            .padding(.leading, MessageRowMetrics.contentLeadingInset)
            .padding(.trailing, MessageRowMetrics.horizontalPadding)
        }
    }

    private func retry(_ text: String) {
        guard let attempt = store.details[id]?.latestAttempt, retryMessage == text else { return }
        retriedAttempt = attempt.attemptId
        error = nil
        Task {
            do {
                // Uploaded images are already in this message's Markdown. Leave any draft alone.
                try await store.sendMessage(conversationId: id, content: text)
                Haptics.notification(.success)
            } catch {
                retriedAttempt = nil
                self.error = error.localizedDescription
                Haptics.notification(.error)
            }
        }
    }
}
