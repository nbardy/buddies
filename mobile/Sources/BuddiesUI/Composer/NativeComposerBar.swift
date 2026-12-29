import BuddiesCore
import BuddiesVoice
import BuddiesWire
import ImageIO
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Context-specific mode controlling placeholder copy, `@mention` availability,
/// and Send / Queue / Stop / Interrupt controls.
public enum ComposerMode: Sendable, Equatable {
    case channel(channelName: String)
    case thread
    case conversation(isRunning: Bool, queueCount: Int)
}

/// Desktop-unified Material 3 elevated composer bar (`--elev-surface-2` at rest,
/// lifting to `--elev-surface-3` on focus, top specular edge, crisp hairline,
/// `@mention` autocomplete with a reply-model chip per mentioned Buddy, live Parakeet dictation,
/// and attachments).
public struct NativeComposerBar: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.displayScale) private var displayScale

    @Binding public var text: String
    public let mode: ComposerMode
    public let buddies: [Buddy]
    public let voice: VoiceCoordinator
    @Binding public var attachments: [MediaAttachmentUpload]
    public let isSending: Bool
    public let onSend: () -> Void
    public let onInterruptAndSend: (() -> Void)?
    public let onStop: (() -> Void)?
    public let onAttachmentError: (String) -> Void
    /// The owner's reply-model picks by Buddy id; the parent sends them with
    /// `MentionReplyChoice.mentionConfigs(for:picks:)` and clears them with the draft.
    @Binding public var mentionPicks: [String: ConversationConfig]
    public let catalog: ProviderCatalog?
    /// The thread's seats; a top-level channel post has none (`.loaded([])`).
    public let seats: ThreadSeatsState
    /// Reads the seats: called once the draft mentions someone while they are `.idle`, and as
    /// a failed chip's retry.
    public let loadSeats: (() -> Void)?

    @State private var loadingAttachments = false

    @State private var isFocused: Bool = false
    @State private var choosingFor: Buddy?

    public init(
        text: Binding<String>,
        mode: ComposerMode,
        buddies: [Buddy] = [],
        voice: VoiceCoordinator,
        attachments: Binding<[MediaAttachmentUpload]>,
        isSending: Bool = false,
        onSend: @escaping () -> Void,
        onInterruptAndSend: (() -> Void)? = nil,
        onStop: (() -> Void)? = nil,
        onAttachmentError: @escaping (String) -> Void,
        mentionPicks: Binding<[String: ConversationConfig]> = .constant([:]),
        catalog: ProviderCatalog? = nil,
        seats: ThreadSeatsState = .loaded([]),
        loadSeats: (() -> Void)? = nil
    ) {
        self._text = text
        self.mode = mode
        self.buddies = buddies
        self.voice = voice
        self._attachments = attachments
        self.isSending = isSending
        self.onSend = onSend
        self.onInterruptAndSend = onInterruptAndSend
        self.onStop = onStop
        self.onAttachmentError = onAttachmentError
        self._mentionPicks = mentionPicks
        self.catalog = catalog
        self.seats = seats
        self.loadSeats = loadSeats
    }

    private var mentioned: [Buddy] {
        allowsMentions ? MentionParser.mentionedBuddies(in: text, among: buddies) : []
    }

    private var needsSeats: Bool {
        seats == .idle && !mentioned.isEmpty
    }

    private var activeMention: (query: String, range: Range<String.Index>)? {
        guard allowsMentions, !buddies.isEmpty else { return nil }
        return MentionParser.activeMentionQuery(in: text)
    }

    private var allowsMentions: Bool {
        switch mode {
        case .channel, .thread: true
        case .conversation: false
        }
    }

    private var hasDraftContent: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty
    }

    private var isConversationRunning: Bool {
        if case .conversation(let isRunning, _) = mode {
            return isRunning
        }
        return false
    }

    private var queueCount: Int {
        if case .conversation(_, let count) = mode {
            return count
        }
        return 0
    }

    private var placeholderText: String {
        switch mode {
        case .channel(let channelName):
            channelName.isEmpty ? "Message channel…" : "Message #\(channelName)"
        case .thread:
            "Reply in thread…"
        case .conversation(let isRunning, _):
            isRunning ? "Queue follow-up…" : "Message…"
        }
    }

    private var containerBackground: Color {
        switch mode {
        case .thread: theme.paneRaised
        case .channel, .conversation: theme.paneCenter
        }
    }

    public var body: some View {
        VStack(spacing: 0) {
            // 1. Mention autocomplete tray (desktop .channel-composer-picker)
            if let activeMention {
                MentionAutocompleteBar(
                    query: activeMention.query,
                    buddies: buddies,
                    onSelect: { buddy in
                        text = MentionParser.insertMention(buddy: buddy, into: text)
                    }
                )
                .padding(.horizontal, 12)
                .padding(.top, 8)
            }

            // 2. Parakeet live voice dictation bar
            VoiceInputBar(voice: voice) { dictated in
                appendDictatedText(dictated)
            }

            // 3. Staged attachments strip
            if !attachments.isEmpty {
                attachmentStrip
                    .padding(.top, 8)
            }

            // Optional subtle queue badge
            if queueCount > 0 {
                HStack(spacing: 5) {
                    Image(systemName: "clock")
                        .font(.caption2)
                    Text("\(queueCount) queued")
                        .font(.caption2.weight(.medium))
                    Spacer()
                }
                .foregroundStyle(theme.queue)
                .padding(.horizontal, 16)
                .padding(.top, 6)
            }

            // 4. Desktop-unified elevated composer surface (level 2 -> level 3 on focus)
            composerCard
                .padding(.horizontal, 12)
                .padding(.top, 8)
                .padding(.bottom, 10)
        }
        .frame(maxWidth: 820)
        .frame(maxWidth: .infinity)
        .background(containerBackground)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(theme.borderSubtle.opacity(0.75))
                .frame(height: 1 / max(displayScale, 1))
                .allowsHitTesting(false)
        }
        .animation(.spring(response: 0.26, dampingFraction: 0.86), value: activeMention?.query)
        .animation(.spring(response: 0.26, dampingFraction: 0.86), value: voice.dictationState)
        .animation(.easeInOut(duration: 0.18), value: attachments.count)
        .animation(.easeOut(duration: 0.18), value: isFocused)
        .animation(.easeOut(duration: 0.16), value: hasDraftContent)
        .onChange(of: needsSeats, initial: true) { _, needed in
            if needed { loadSeats?() }
        }
        .sheet(item: $choosingFor) { buddy in
            let choice = choice(for: buddy)
            ModelConfigSheet(
                title: "\(buddy.name)’s reply",
                initial: choice.config ?? ConversationConfig(provider: catalog?.providers.first?.id ?? "claude"),
                providers: catalog?.providers ?? [],
                onReset: resetAction(for: buddy, choice: choice),
                onApply: { config in mentionPicks[buddy.id] = config }
            )
        }
    }

    private func resetAction(for buddy: Buddy, choice: MentionReplyChoice) -> (() -> Void)? {
        guard choice.isChosen else { return nil }
        return { mentionPicks[buddy.id] = nil }
    }

    private func choice(for buddy: Buddy) -> MentionReplyChoice {
        MentionReplyChoice.resolve(buddy: buddy, picks: mentionPicks, seats: seats, catalog: catalog)
    }

    // Desktop `.channel-composer-mentions`: each mentioned Buddy's reply model, tap to change it.
    private var mentionChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(mentioned) { buddy in
                    let choice = choice(for: buddy)
                    MentionReplyChip(buddy: buddy, label: choice.label(catalog: catalog), isChosen: choice.isChosen) {
                        Haptics.selection()
                        if case .failed = choice { loadSeats?() } else { choosingFor = buddy }
                    }
                    .disabled(choice == .loading)
                }
            }
            .padding(.horizontal, 2)
        }
        .frame(height: 36)
        .transition(.opacity)
    }

    private var attachmentStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: 8) {
                ForEach(attachments) { attachment in
                    AttachmentChip(attachment: attachment) {
                        Haptics.impact(.light)
                        attachments.removeAll { $0.id == attachment.id }
                    }
                }
            }
            .padding(.horizontal, 14)
        }
        .frame(height: 60)
        .transition(.opacity.combined(with: .move(edge: .bottom)))
    }

    private var composerCard: some View {
        let isElevated = isFocused || voice.dictationState == .listening

        return VStack(spacing: 0) {
            ExpandingTextView(
                text: $text,
                placeholder: placeholderText,
                minHeight: 38,
                maxHeight: 152,
                isFocused: $isFocused,
                onSubmit: handleSubmit
            )
            .padding(.horizontal, 14)
            .padding(.top, 6)

            HStack(spacing: 4) {
                AttachmentPicker(attachments: $attachments, loading: $loadingAttachments, onError: onAttachmentError)
                    .disabled(loadingAttachments || isSending)

                if allowsMentions && !buddies.isEmpty {
                    Button {
                        Haptics.selection()
                        if text.isEmpty || text.last?.isWhitespace == true {
                            text += "@"
                        } else {
                            text += " @"
                        }
                        isFocused = true
                    } label: {
                        HStack(spacing: 5) {
                            Text("@")
                                .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                                .frame(width: 20, height: 20)
                                .background(theme.rawTextBright.withAlpha(0.08).color, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                                        .strokeBorder(theme.borderSubtle, lineWidth: 0.75)
                                )
                            // The chips need the row's width once someone is mentioned.
                            if mentioned.isEmpty {
                                Text("Mention")
                                    .font(.system(size: 12.5, weight: .medium))
                            }
                        }
                        .foregroundStyle(theme.textSecondary)
                        .padding(.horizontal, 6)
                        .frame(minHeight: 36)
                        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(ComposerPressStyle())
                    .accessibilityLabel("Mention a Buddy")
                }

                if mentioned.isEmpty {
                    Spacer(minLength: 4)
                } else {
                    mentionChips
                }

                micButton
                trailingActionButtons
            }
            .padding(.horizontal, 8)
            .padding(.bottom, 4)
        }
        .buddiesElevation(
            isElevated ? .level3 : .level2,
            cornerRadius: 12,
            showBorder: true,
            borderColor: composerBorderColor,
            specularTop: true
        )
    }

    private var micButton: some View {
        Button {
            handleMicTap()
        } label: {
            ZStack(alignment: .topTrailing) {
                Group {
                    switch voice.dictationState {
                    case .preparing, .finalizing:
                        ProgressView()
                            .controlSize(.small)
                            .tint(theme.primary)
                    case .listening:
                        Image(systemName: "waveform")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(theme.danger)
                    case .idle, .error:
                        Image(systemName: "mic")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(theme.textSecondary)
                    }
                }
                .frame(width: 30, height: 30)
                .background(
                    voice.dictationState == .listening ? theme.dangerSoft : theme.rawTextBright.withAlpha(0.06).color,
                    in: Circle()
                )

                if voice.dictationState == .listening {
                    Circle()
                        .fill(theme.danger)
                        .frame(width: 7, height: 7)
                        .offset(x: -1, y: 1)
                }
            }
            .frame(width: 36, height: 36)
            .contentShape(Circle())
        }
        .buttonStyle(ComposerPressStyle())
        .disabled(voice.dictationState == .preparing || voice.dictationState == .finalizing)
        .accessibilityLabel(micAccessibilityLabel)
    }

    @ViewBuilder
    private var trailingActionButtons: some View {
        if isConversationRunning {
            if hasDraftContent {
                if let onInterruptAndSend {
                    Button {
                        Haptics.impact(.medium)
                        onInterruptAndSend()
                    } label: {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(theme.warning)
                            .frame(width: 30, height: 30)
                            .background(theme.warningSoft, in: Circle())
                            .frame(width: 36, height: 36)
                            .contentShape(Circle())
                    }
                    .buttonStyle(ComposerPressStyle())
                    .disabled(isSending || loadingAttachments)
                    .accessibilityLabel("Interrupt and send immediately")
                }

                sendButton(accessibilityLabel: "Queue message")
            }

            if let onStop {
                Button {
                    Haptics.impact(.medium)
                    onStop()
                } label: {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 30, height: 30)
                        .background(theme.danger, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .frame(width: 36, height: 36)
                        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(ComposerPressStyle())
                .accessibilityLabel("Stop running turn")
            }
        } else {
            sendButton(accessibilityLabel: "Send message")
        }
    }

    private func sendButton(accessibilityLabel: String) -> some View {
        Button {
            handleSubmit()
        } label: {
            Group {
                if isSending {
                    ProgressView()
                        .controlSize(.small)
                        .tint(theme.textOnAccent)
                } else {
                    Text("Send")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(hasDraftContent ? theme.textOnAccent : theme.textSecondary.opacity(0.7))
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 30)
            .background(
                hasDraftContent ? theme.primary : theme.rawTextBright.withAlpha(0.08).color,
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .frame(minHeight: 36)
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(ComposerPressStyle())
        .disabled(!hasDraftContent || isSending || loadingAttachments)
        .padding(.leading, 2)
        .padding(.trailing, 2)
        .accessibilityLabel(accessibilityLabel)
    }

    private func handleSubmit() {
        guard hasDraftContent, !isSending, !loadingAttachments else { return }
        Haptics.impact(.light)
        onSend()
    }

    private func handleMicTap() {
        Haptics.impact(.light)
        Task {
            switch voice.dictationState {
            case .listening:
                let finalText = await voice.stopDictation()
                appendDictatedText(finalText)
            case .idle, .error:
                await voice.startDictation()
            case .preparing, .finalizing:
                break
            }
        }
    }

    private func appendDictatedText(_ dictated: String) {
        let trimmed = dictated.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if text.isEmpty {
            text = trimmed
        } else if let last = text.last, last.isWhitespace {
            text += trimmed
        } else {
            text += " \(trimmed)"
        }
    }

    private var micAccessibilityLabel: String {
        switch voice.dictationState {
        case .listening: "Stop dictation and insert"
        case .preparing: "Preparing dictation"
        case .finalizing: "Finalizing dictation"
        case .idle, .error: "Start voice dictation"
        }
    }

    private var composerBorderColor: Color {
        if voice.dictationState == .listening {
            return theme.danger.opacity(0.6)
        }
        if isFocused {
            return theme.primary.opacity(0.6)
        }
        return theme.borderSubtle
    }
}

private struct MentionReplyChip: View {
    @Environment(\.buddiesTheme) private var theme
    let buddy: Buddy
    let label: String
    let isChosen: Bool
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 5) {
                AvatarView(buddy: buddy, size: 16, shape: .circle)
                Text(buddy.name)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(theme.textPrimary)
                    .lineLimit(1)
                    .frame(maxWidth: 110, alignment: .leading)
                Text(label)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(isChosen ? theme.primary : theme.textSecondary)
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(theme.textSecondary.opacity(0.8))
            }
            .padding(.horizontal, 8)
            .frame(height: 28)
            .background(isChosen ? theme.primarySoft : theme.rawTextBright.withAlpha(0.06).color, in: Capsule())
            .overlay(Capsule().strokeBorder(isChosen ? theme.primary.opacity(0.5) : theme.borderSubtle, lineWidth: 0.75))
            .contentShape(Capsule())
        }
        .buttonStyle(ComposerPressStyle())
        .accessibilityLabel("\(buddy.name) replies on \(label)")
        .accessibilityHint("Choose the model for this reply")
    }
}

private struct ComposerPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.94 : 1.0)
            .opacity(configuration.isPressed ? 0.78 : 1.0)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

private struct AttachmentChip: View {
    @Environment(\.buddiesTheme) private var theme
    let attachment: MediaAttachmentUpload
    let onRemove: () -> Void

    var body: some View {
        ZStack(alignment: .topTrailing) {
            if attachment.isImage, let thumbnail = Self.decodedImage(from: attachment.data) {
                thumbnail
                    .resizable()
                    .scaledToFill()
                    .frame(width: 52, height: 52)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(theme.borderDefault, lineWidth: 1)
                    )
            } else {
                HStack(spacing: 6) {
                    Image(systemName: attachment.isImage ? "photo" : "doc.fill")
                        .font(.subheadline)
                        .foregroundStyle(theme.textSecondary)
                    Text(attachment.filename)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(theme.textPrimary)
                        .lineLimit(1)
                        .frame(maxWidth: 120, alignment: .leading)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 12)
                .buddiesElevation(.level2, cornerRadius: 10)
            }

            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 16))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, Color.black.opacity(0.72))
                    .frame(width: 28, height: 28)
                    .contentShape(Circle())
            }
            .buttonStyle(ComposerPressStyle())
            .offset(x: 9, y: -9)
            .accessibilityLabel("Remove \(attachment.filename)")
        }
        .padding(.top, 4)
        .padding(.trailing, 4)
    }

    private static func decodedImage(from data: Data) -> Image? {
        #if os(iOS)
        UIImage(data: data).map(Image.init(uiImage:))
        #elseif os(macOS)
        NSImage(data: data).map(Image.init(nsImage:))
        #else
        nil
        #endif
    }
}

// MARK: - Shared photo and file picker

// Pattern: one-definition (docs/patterns.md#one-definition)
// A separate opt-in button left conversation composers without attachments. All three modes own it.
private struct AttachmentPicker: View {
    @Environment(\.buddiesTheme) private var theme
    @Binding var attachments: [MediaAttachmentUpload]
    @Binding var loading: Bool
    let onError: (String) -> Void
    @State private var showAttachmentMenu = false
    @State private var showPhotoPicker = false
    @State private var showFileImporter = false
    @State private var selectedPhotoItems: [PhotosPickerItem] = []

    var body: some View {
        Button {
            Haptics.impact(.light)
            showAttachmentMenu = true
        } label: {
            Group {
                if loading {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "plus")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(theme.textSecondary)
                }
            }
            .frame(width: 28, height: 28)
            .background(theme.rawTextBright.withAlpha(0.08).color, in: Circle())
            .frame(width: 44, height: 36)
            .contentShape(Rectangle())
        }
        .buttonStyle(ComposerPressStyle())
        .accessibilityLabel("Attach photo or file")
        .confirmationDialog(
            "Add Attachment",
            isPresented: $showAttachmentMenu,
            titleVisibility: .visible
        ) {
            Button("Photo Library") {
                showPhotoPicker = true
            }
            Button("Choose File") {
                showFileImporter = true
            }
            Button("Cancel", role: .cancel) {}
        }
        .photosPicker(
            isPresented: $showPhotoPicker,
            selection: $selectedPhotoItems,
            maxSelectionCount: 10,
            matching: .images,
            preferredItemEncoding: .compatible
        )
        .onChange(of: selectedPhotoItems) { _, newItems in
            guard !newItems.isEmpty else { return }
            selectedPhotoItems = []
            loading = true
            Task {
                defer { loading = false }
                await loadPhotoItems(newItems)
            }
        }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case .success(let urls):
                loading = true
                Task {
                    defer { loading = false }
                    await loadFileURLs(urls)
                }
            case .failure(let error):
                onError(error.localizedDescription)
            }
        }
    }

    @MainActor
    private func loadPhotoItems(_ items: [PhotosPickerItem]) async {
        for item in items {
            do {
                guard let data = try await item.loadTransferable(type: Data.self) else {
                    onError("Couldn’t load the selected photo.")
                    continue
                }
                // Compatible export can change HEIC to JPEG. Label the bytes that were actually loaded.
                guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                      let identifier = CGImageSourceGetType(source),
                      let type = UTType(identifier as String),
                      let ext = type.preferredFilenameExtension, let mimeType = type.preferredMIMEType else {
                    onError("Couldn’t identify the selected photo.")
                    continue
                }
                attachments.append(MediaAttachmentUpload(filename: "Photo-\(UUID().uuidString).\(ext)", mimeType: mimeType, data: data))
            } catch {
                onError("Failed to load photo: \(error.localizedDescription)")
            }
        }
    }

    @MainActor
    private func loadFileURLs(_ urls: [URL]) async {
        for url in urls {
            do {
                let attachment = try await Task.detached(priority: .userInitiated) {
                    try Self.readFileAttachment(from: url)
                }.value
                attachments.append(attachment)
            } catch {
                onError("Failed to attach \(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
    }

    private nonisolated static func readFileAttachment(from url: URL) throws -> MediaAttachmentUpload {
        let didAccess = url.startAccessingSecurityScopedResource()
        defer {
            if didAccess {
                url.stopAccessingSecurityScopedResource()
            }
        }

        let data = try Data(contentsOf: url)
        let filename = url.lastPathComponent.isEmpty ? "attachment" : url.lastPathComponent
        let utType = UTType(filenameExtension: url.pathExtension)
        let mimeType = utType?.preferredMIMEType ?? "application/octet-stream"
        return MediaAttachmentUpload(filename: filename, mimeType: mimeType, data: data)
    }
}
