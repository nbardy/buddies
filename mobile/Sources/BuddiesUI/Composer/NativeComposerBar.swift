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

/// Why a channel or thread composer is disabled (matches web `ChannelCompose` / `GroupDmNotice`).
public enum ComposerReadOnlyReason: Sendable, Equatable {
    case archived
    case groupDM

    public var notice: String? {
        switch self {
        case .groupDM:
            "This group conversation is read-only. A direct message is one-to-one: continue in a public channel, or message each Buddy separately."
        case .archived:
            nil
        }
    }

    public static func forChannel(_ channel: Channel) -> ComposerReadOnlyReason? {
        if case .direct(let members) = channel.kind, members.count > 2 {
            return .groupDM
        }
        if channel.archivedAt != nil {
            return .archived
        }
        return nil
    }
}

/// Context-specific mode controlling placeholder copy, `@mention` availability,
/// and Send / Queue / Stop / Interrupt controls.
public enum ComposerMode: Sendable, Equatable {
    case channel(channelName: String)
    case thread
    case conversation(isRunning: Bool)
    case workspaceHome(channelName: String)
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
    /// Reads the seats: called once the draft mentions someone or is typing `@` while `.idle`,
    /// and as a failed chip's retry.
    public let loadSeats: (() -> Void)?
    /// Device-local draft persistence key (e.g. `ComposerDraftStore.channelDraftId(...)`).
    public let draftKey: String?
    /// When set, hides the composer and shows any read-only notice (e.g. legacy group DMs).
    public let readOnly: ComposerReadOnlyReason?
    /// Optional channel selector shown in `.workspaceHome` mode when multiple public channels exist.
    public let targetChannels: [Channel]
    public let selectedTargetChannelId: String?
    public let onSelectTargetChannel: ((String) -> Void)?
    /// Suppresses the docked bar background, top hairline, and outer horizontal margin so the
    /// unified composer can sit inline inside a card (e.g. Threads inbox reply card, Buddy DM card).
    public let isEmbedded: Bool
    /// Renders edge-to-edge as the flush bottom half of an enclosing card (zero double-nested border
    /// or inner drop shadow; clipped cleanly by the parent card's rounded corners).
    public let isFlushInCard: Bool
    /// Controls whether the photo/file attachment picker is shown (default `true`).
    public let allowsAttachments: Bool
    /// Focuses the text editor when the composer mounts (e.g. tapping Reply on a thread card).
    public let autoFocus: Bool
    /// Optional inline dismiss handler (renders a compact leading `×` button in the action row
    /// instead of a separate `Close reply` strip underneath the composer).
    public let onDismiss: (() -> Void)?

    @State private var loadingAttachments = false

    @State private var isFocused = false
    private let onEditingChange: ((Bool) -> Void)?
    #if os(iOS)
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    #endif
    @State private var choosingFor: Buddy?
    @State private var loadedDraftKey: String?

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
        loadSeats: (() -> Void)? = nil,
        draftKey: String? = nil,
        readOnly: ComposerReadOnlyReason? = nil,
        targetChannels: [Channel] = [],
        selectedTargetChannelId: String? = nil,
        onSelectTargetChannel: ((String) -> Void)? = nil,
        isEmbedded: Bool = false,
        isFlushInCard: Bool = false,
        allowsAttachments: Bool = true,
        autoFocus: Bool = false,
        onDismiss: (() -> Void)? = nil,
        onEditingChange: ((Bool) -> Void)? = nil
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
        self.draftKey = draftKey
        self.readOnly = readOnly
        self.targetChannels = targetChannels
        self.selectedTargetChannelId = selectedTargetChannelId
        self.onSelectTargetChannel = onSelectTargetChannel
        self.isEmbedded = isEmbedded
        self.isFlushInCard = isFlushInCard
        self.allowsAttachments = allowsAttachments
        self.autoFocus = autoFocus
        self.onDismiss = onDismiss
        self.onEditingChange = onEditingChange
    }

    private var referenceResolution: ReferenceResolution? {
        guard allowsMentions else { return nil }
        return MentionParser.resolveReferences(in: text, buddies: buddies)
    }

    private var mentioned: [Buddy] {
        guard let resolution = referenceResolution else { return [] }
        let byId = Dictionary(buddies.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return resolution.mentioned.compactMap { byId[$0.id] }
    }

    private var foreignMentions: [String] {
        referenceResolution?.foreign ?? []
    }

    private var ambiguousNames: [String] {
        referenceResolution?.ambiguous ?? []
    }

    private var needsSeats: Bool {
        seats == .idle && (activeMention != nil || !mentioned.isEmpty)
    }

    private var activeMention: (query: String, range: Range<String.Index>)? {
        guard allowsMentions, !buddies.isEmpty else { return nil }
        return MentionParser.activeMentionQuery(in: text)
    }

    private var activeEmoji: EmojiTrigger? {
        guard activeMention == nil else { return nil }
        return EmojiCompletionEngine.activeQuery(in: text)
    }

    private var allowsMentions: Bool {
        switch mode {
        case .channel, .thread, .workspaceHome: true
        case .conversation: false
        }
    }

    private var isEmbeddedHero: Bool {
        if case .workspaceHome = mode { return true }
        return false
    }

    private var usesEmbeddedChrome: Bool {
        isEmbeddedHero || isEmbedded || isFlushInCard
    }

    private var hasDraftContent: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty
    }

    private var hasTargetChannel: Bool {
        if case let .workspaceHome(channelName) = mode {
            return !channelName.isEmpty
        }
        return true
    }

    private var canSend: Bool {
        hasDraftContent && hasTargetChannel && !isSending && !loadingAttachments && foreignMentions.isEmpty
    }

    private var isConversationRunning: Bool {
        if case .conversation(let isRunning) = mode {
            return isRunning
        }
        return false
    }

    // Keep the action row reachable with the software keyboard and a long draft.
    // In landscape the attachment menu also offers removal in place of the strip.
    private var compactEditing: Bool {
        #if os(iOS)
        isFocused && verticalSizeClass == .compact && !isEmbeddedHero
        #else
        false
        #endif
    }

    private var editorHeight: CGFloat {
        #if os(iOS)
        if isFocused && !isEmbeddedHero { return compactEditing ? 42 : 84 }
        #endif
        return 152
    }

    private var placeholderText: String {
        switch mode {
        case .channel(let channelName):
            channelName.isEmpty ? "Message channel…" : "Message #\(channelName)"
        case .thread:
            "Reply in thread…"
        case .conversation(let isRunning):
            isRunning ? "Queue follow-up…" : "Message…"
        case .workspaceHome:
            "Describe the work — @mention a Buddy to start it"
        }
    }

    private var containerBackground: Color {
        if isEmbedded || isFlushInCard { return .clear }
        return switch mode {
        case .thread: theme.paneRaised
        case .channel, .conversation: theme.paneCenter
        case .workspaceHome: .clear
        }
    }

    public var body: some View {
        if let readOnly {
            if let notice = readOnly.notice {
                Text(notice)
                    .font(.caption)
                    .foregroundStyle(theme.textSecondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 820)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .background(containerBackground)
                    .overlay(alignment: .top) {
                        Rectangle()
                            .fill(theme.borderSubtle.opacity(0.75))
                            .frame(height: 1 / max(displayScale, 1))
                            .allowsHitTesting(false)
                    }
            }
        } else {
            activeBody
        }
    }

    private var activeBody: some View {
        VStack(spacing: 0) {
            // 1. Mention autocomplete tray (desktop .channel-composer-picker)
            if voice.dictationState == .idle, let activeMention {
                MentionAutocompleteBar(
                    query: activeMention.query,
                    buddies: buddies,
                    onSelect: { buddy in
                        text = MentionParser.insertMention(buddy: buddy, into: text)
                    }
                )
                .padding(.horizontal, 12)
                .padding(.top, 8)
            } else if voice.dictationState == .idle, let activeEmoji {
                // 1b. Emoji shortcode autocomplete strip (desktop .channel-composer-picker for :query)
                EmojiAutocompleteBar(query: activeEmoji.query) { choice in
                    text = EmojiCompletionEngine.splice(
                        emoji: choice.emoji,
                        into: text,
                        replacing: activeEmoji
                    )
                }
                .padding(.horizontal, 12)
                .padding(.top, 8)
            }

            // 2. Staged attachments strip when dictating (when typing, thumbnails live inside
            //    composerCard aligned cleanly with the text inset — no floating orphan box).
            if voice.dictationState != .idle && !attachments.isEmpty && !compactEditing {
                attachmentStrip(horizontalPadding: usesEmbeddedChrome ? 14 : 16)
                    .padding(.top, 8)
                    .padding(.bottom, 4)
            }

            // Foreign mention error (blocks Send) or ambiguous name warning (informational)
            if let foreign = foreignMentions.first {
                inlineHint(
                    text: "\(foreign) is not a Buddy in this workspace; edit it to mention someone else",
                    icon: "exclamationmark.triangle.fill",
                    color: theme.danger
                )
            } else if let ambiguous = ambiguousNames.first {
                inlineHint(
                    text: "\(ambiguous) names more than one Buddy; pick one from the @ menu",
                    icon: "exclamationmark.circle",
                    color: theme.warning
                )
            }

            // 3. Desktop-unified elevated composer surface (level 2 -> level 3 on focus)
            composerCard
                .padding(.horizontal, usesEmbeddedChrome ? 0 : 12)
                .padding(.top, usesEmbeddedChrome ? 0 : 8)
                .padding(.bottom, usesEmbeddedChrome ? 0 : 10)
        }
        .frame(maxWidth: 820)
        .frame(maxWidth: .infinity)
        .background(containerBackground)
        .overlay(alignment: .top) {
            if !usesEmbeddedChrome {
                Rectangle()
                    .fill(theme.borderSubtle.opacity(0.75))
                    .frame(height: 1 / max(displayScale, 1))
                    .allowsHitTesting(false)
            }
        }
        .onAppear {
            if autoFocus && voice.dictationState == .idle {
                isFocused = true
            }
        }
        .animation(.spring(response: 0.26, dampingFraction: 0.86), value: activeMention?.query)
        .animation(.spring(response: 0.26, dampingFraction: 0.86), value: activeEmoji?.query)
        .animation(.easeInOut(duration: 0.18), value: attachments.count)
        .animation(.easeOut(duration: 0.18), value: isFocused)
        .animation(.easeOut(duration: 0.16), value: hasDraftContent)
        .onChange(of: voice.dictationState) { _, state in
            // Inserting dictated text remounts the editor. A stale focus request reopened
            // the keyboard over the controls even after the owner dismissed it.
            if state != .idle { isFocused = false }
        }
        .onChange(of: isFocused || voice.dictationState != .idle, initial: true) { _, editing in
            onEditingChange?(editing)
        }
        .onChange(of: draftKey, initial: true) { _, key in
            loadDraft(for: key)
        }
        .onChange(of: text) { _, _ in
            saveDraftIfLoaded()
        }
        .onChange(of: mentionPicks) { _, _ in
            saveDraftIfLoaded()
        }
        .onChange(of: needsSeats, initial: true) { _, needed in
            if needed { loadSeats?() }
        }
        .sheet(item: $choosingFor) { buddy in
            let choice = choice(for: buddy)
            let defaultProvider = catalog?.providers.first(where: { $0.supportsRequiredMcp })?.id
                ?? catalog?.providers.first?.id
                ?? "claude"
            ModelConfigSheet(
                title: "\(buddy.name)’s reply",
                initial: choice.config ?? ConversationConfig(provider: defaultProvider),
                providers: catalog?.providers ?? [],
                requiresMcpSupport: true,
                note: choice.isSeat
                    ? "Updates this thread’s current harness, model, and thinking level."
                    : "Applies to future replies in this thread.",
                resetTitle: "Reset",
                onReset: resetAction(for: buddy, choice: choice),
                onApply: { config in mentionPicks[buddy.id] = config }
            )
        }
    }

    private func inlineHint(text: String, icon: String, color: Color) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.caption2)
            Text(text)
                .font(.caption2.weight(.medium))
            Spacer(minLength: 0)
        }
        .foregroundStyle(color)
        .padding(.horizontal, 16)
        .padding(.top, 6)
    }

    private func loadDraft(for key: String?) {
        guard let key else {
            loadedDraftKey = nil
            return
        }
        // Only restore when switching keys so we never clobber live edits in the same composer.
        guard loadedDraftKey != key else { return }
        let saved = ComposerDraftStore.shared.load(for: key)
        text = saved.text
        mentionPicks = Dictionary(
            saved.mentionConfigs.map { ($0.buddyId, $0.config) },
            uniquingKeysWith: { _, last in last }
        )
        loadedDraftKey = key
    }

    private func saveDraftIfLoaded() {
        guard let key = draftKey, loadedDraftKey == key else { return }
        let configs = mentionPicks
            .sorted { $0.key < $1.key }
            .map { OwnerPostMentionConfig(buddyId: $0.key, config: $0.value) }
        ComposerDraftStore.shared.save(
            ComposerDraft(text: text, mentionConfigs: configs),
            for: key
        )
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
                    MentionReplyChip(
                        buddy: buddy,
                        label: choice.label(catalog: catalog),
                        choice: choice
                    ) {
                        Haptics.selection()
                        if case .failed = choice { loadSeats?() } else { choosingFor = buddy }
                    }
                    .disabled(!choice.isInteractive)
                }
            }
            .padding(.horizontal, 2)
        }
        .frame(height: 36)
        .transition(.opacity)
    }

    private func attachmentStrip(horizontalPadding: CGFloat = 14) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .center, spacing: 10) {
                ForEach(attachments) { attachment in
                    AttachmentChip(attachment: attachment) {
                        Haptics.impact(.light)
                        attachments.removeAll { $0.id == attachment.id }
                    }
                }
            }
            .padding(.horizontal, horizontalPadding)
            .padding(.top, 4)
            .padding(.bottom, 2)
        }
        .frame(height: 68)
        .transition(.opacity.combined(with: .move(edge: .bottom)))
    }

    private var composerCard: some View {
        let isDictating = voice.dictationState != .idle
        let isElevated = isFocused || isDictating
        let cardCornerRadius: CGFloat = isFlushInCard ? 0 : (isEmbeddedHero ? BuddiesTheme.Radius.lg : 12)

        return Group {
            if isDictating {
                VoiceDictationSurface(
                    voice: voice,
                    existingText: text,
                    minHeight: isEmbeddedHero ? 160 : 148,
                    cornerRadius: cardCornerRadius,
                    isFlushInCard: isFlushInCard,
                    canSendImmediately: hasTargetChannel && !isSending && !loadingAttachments && foreignMentions.isEmpty,
                    isSending: isSending,
                    queuesMessage: isConversationRunning,
                    onInsert: { dictated in
                        appendDictatedText(dictated)
                    },
                    onStopAndSend: { dictated in
                        stopDictationAndSend(dictated)
                    }
                )
            } else {
                let editorContent = VStack(spacing: 0) {
                    if !attachments.isEmpty && !compactEditing {
                        attachmentStrip(horizontalPadding: 14)
                            .padding(.top, 6)
                    }

                    ExpandingTextView(
                        text: $text,
                        placeholder: placeholderText,
                        minHeight: isEmbeddedHero ? 54 : 38,
                        maxHeight: editorHeight,
                        isFocused: $isFocused,
                        onSubmit: handleSubmit,
                        onPasteAttachments: { attachments.append(contentsOf: $0) }
                    )
                    .padding(.horizontal, 14)
                    .padding(.top, (!attachments.isEmpty && !compactEditing) ? 2 : (isEmbeddedHero ? 10 : 8))

                    HStack(spacing: 4) {
                        if let onDismiss {
                            Button {
                                Haptics.impact(.light)
                                onDismiss()
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(theme.textMuted)
                                    .frame(width: 28, height: 28)
                                    .background(theme.rawTextBright.withAlpha(0.06).color, in: Circle())
                                    .frame(width: 36, height: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(PressScaleButtonStyle())
                            .disabled(isSending)
                            .accessibilityLabel("Close reply")
                        }

                        if allowsAttachments {
                            AttachmentPicker(
                                attachments: $attachments, loading: $loadingAttachments,
                                compact: compactEditing, onError: onAttachmentError
                            )
                            .disabled(loadingAttachments || isSending)
                        }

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
                            .buttonStyle(PressScaleButtonStyle())
                            .accessibilityLabel("Mention a Buddy")
                        }

                        if case let .workspaceHome(channelName) = mode, !channelName.isEmpty, mentioned.isEmpty {
                            workspaceChannelSelector(currentName: channelName)
                        }

                        if mentioned.isEmpty {
                            Spacer(minLength: 4)
                        } else {
                            mentionChips
                        }

                        micButton
                        trailingActionButtons
                    }
                    .padding(.horizontal, isFlushInCard ? 10 : 8)
                    .padding(.bottom, isEmbeddedHero ? 8 : (isFlushInCard ? 6 : 4))
                }

                if isFlushInCard {
                    editorContent
                        .background(theme.elevSurface2.opacity(theme.isLight ? 0.55 : 0.42))
                } else {
                    editorContent
                        .buddiesElevation(
                            isElevated ? .level3 : .level2,
                            cornerRadius: cardCornerRadius,
                            showBorder: true,
                            borderColor: composerBorderColor,
                            specularTop: true
                        )
                }
            }
        }
    }

    @ViewBuilder
    private func workspaceChannelSelector(currentName: String) -> some View {
        if targetChannels.count > 1, let onSelectTargetChannel {
            Menu {
                ForEach(targetChannels) { channel in
                    let info = ChannelFeedHelpers.publicChannelInfo(channel)
                    Button {
                        Haptics.selection()
                        onSelectTargetChannel(channel.id)
                    } label: {
                        HStack {
                            Text("#\(info.name)")
                            if channel.id == selectedTargetChannelId {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                Text("· #\(currentName)")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(theme.textMuted)
                    .lineLimit(1)
            }
            #if os(macOS)
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            #endif
            .accessibilityLabel("Target channel #\(currentName)")
        } else {
            Text("· #\(currentName)")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(theme.textMuted)
                .lineLimit(1)
        }
    }

    private var micButton: some View {
        Button {
            Haptics.impact(.light)
            isFocused = false
            Task { await voice.startDictation() }
        } label: {
            Image(systemName: "mic")
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(theme.textSecondary)
                .frame(width: 30, height: 30)
                .background(theme.rawTextBright.withAlpha(0.06).color, in: Circle())
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(PressScaleButtonStyle())
        .accessibilityLabel("Start voice dictation")
    }

    @ViewBuilder
    private var trailingActionButtons: some View {
        if isConversationRunning {
            if hasDraftContent || isSending {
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
                            .frame(width: 44, height: 44)
                            .contentShape(Circle())
                    }
                    .buttonStyle(PressScaleButtonStyle())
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
                        .frame(width: 44, height: 44)
                        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(PressScaleButtonStyle())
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
                        .tint(theme.textPrimary)
                } else {
                    Text(isConversationRunning ? "Queue" : "Send")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(canSend ? theme.textOnAccent : theme.textSecondary.opacity(0.7))
                }
            }
            .frame(width: 68, height: 32)
            .background(
                canSend ? theme.primary : theme.rawTextBright.withAlpha(0.08).color,
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .frame(minHeight: 44)
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(PressScaleButtonStyle())
        .disabled(!canSend)
        .padding(.leading, 2)
        .padding(.trailing, 2)
        .accessibilityLabel(accessibilityLabel)
    }

    private func handleSubmit() {
        guard canSend else { return }
        Haptics.impact(.light)
        onSend()
    }

    private func appendDictatedText(_ dictated: String) {
        text = DictationDraftComposer.merge(existing: text, dictated: dictated)
    }

    private func stopDictationAndSend(_ dictated: String) {
        let merged = DictationDraftComposer.merge(existing: text, dictated: dictated)
        text = merged
        let mergedForeign = allowsMentions
            ? MentionParser.resolveReferences(in: merged, buddies: buddies).foreign
            : []
        if DictationDraftComposer.shouldAutoSend(
            mergedText: merged,
            hasAttachments: !attachments.isEmpty,
            hasForeignMentions: !mergedForeign.isEmpty,
            isSending: isSending || loadingAttachments,
            hasTarget: hasTargetChannel
        ) {
            onSend()
        }
    }

    private var composerBorderColor: Color {
        switch voice.dictationState {
        case .listening:
            return theme.primary.opacity(theme.isLight ? 0.52 : 0.48)
        case .error:
            return theme.warning.opacity(0.58)
        case .preparing, .finalizing:
            return theme.borderDefault
        case .idle:
            return isFocused ? theme.primary.opacity(0.6) : theme.borderSubtle
        }
    }
}

private struct MentionReplyChip: View {
    @Environment(\.buddiesTheme) private var theme
    let buddy: Buddy
    let label: String
    let choice: MentionReplyChoice
    let onTap: () -> Void

    private var labelColor: Color {
        if choice.isWarning { return theme.warning }
        if choice.isChosen { return theme.primary }
        if case .failed = choice { return theme.danger }
        if case .unreported = choice { return theme.textMuted }
        return theme.textSecondary
    }

    private var fillColor: Color {
        if choice.isWarning { return theme.warningSoft }
        if choice.isChosen { return theme.primarySoft }
        return theme.rawTextBright.withAlpha(0.06).color
    }

    private var strokeColor: Color {
        if choice.isWarning { return theme.warning.opacity(0.45) }
        if choice.isChosen { return theme.primary.opacity(0.5) }
        return theme.borderSubtle
    }

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 5) {
                AvatarView(buddy: buddy, size: 16, shape: .circle)
                Text(buddy.name)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(theme.textPrimary)
                    .lineLimit(1)
                    .frame(maxWidth: 110, alignment: .leading)
                if choice.isWarning {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(theme.warning)
                        .accessibilityHidden(true)
                }
                Text(label)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(labelColor)
                    .lineLimit(1)
                if choice.isInteractive {
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(theme.textSecondary.opacity(0.8))
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 28)
            .background(fillColor, in: Capsule())
            .overlay(Capsule().strokeBorder(strokeColor, lineWidth: 0.75))
            .contentShape(Capsule())
        }
        .buttonStyle(PressScaleButtonStyle())
        .accessibilityLabel("\(buddy.name) replies on \(label)")
        .accessibilityHint(choice.chipHint)
    }
}

private struct AttachmentChip: View {
    @Environment(\.buddiesTheme) private var theme
    let attachment: MediaAttachmentUpload
    let onRemove: () -> Void

    var body: some View {
        Group {
            if attachment.isImage, let thumbnail = Self.decodedImage(from: attachment.data) {
                thumbnail
                    .resizable()
                    .scaledToFill()
                    .frame(width: 54, height: 54)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(theme.borderDefault, lineWidth: 0.75)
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
                .frame(height: 54)
                .background(theme.elevSurface2, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(theme.borderDefault, lineWidth: 0.75)
                )
            }
        }
        .overlay(alignment: .topTrailing) {
            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 17))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, Color.black.opacity(0.78))
                    .frame(width: 26, height: 26)
                    .contentShape(Circle())
            }
            .buttonStyle(PressScaleButtonStyle())
            .offset(x: 6, y: -6)
            .accessibilityLabel("Remove \(attachment.filename)")
        }
        .padding(.top, 5)
        .padding(.trailing, 5)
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

extension MediaAttachmentUpload {
    /// Names and types image bytes by what they are. A picker's compatible export can turn HEIC
    /// into JPEG, and a pasteboard often offers only the abstract `public.image`.
    static func photo(_ data: Data) -> MediaAttachmentUpload? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let identifier = CGImageSourceGetType(source),
              let type = UTType(identifier as String)
        else { return nil }
        // A pasted or picked iPhone photo is HEIC, which Chrome cannot show, so the desktop
        // client rendered a broken image. Anything a browser cannot show is sent as JPEG.
        // Guard: MediaAttachmentPhotoTests.
        if webImageTypes.contains(type), let ext = type.preferredFilenameExtension, let mimeType = type.preferredMIMEType {
            return MediaAttachmentUpload(filename: "Photo-\(UUID().uuidString).\(ext)", mimeType: mimeType, data: data)
        }
        let jpeg = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(jpeg, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImageFromSource(
            destination, source, 0, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary
        )
        guard CGImageDestinationFinalize(destination) else { return nil }
        return MediaAttachmentUpload(filename: "Photo-\(UUID().uuidString).jpg", mimeType: "image/jpeg", data: jpeg as Data)
    }

    private static let webImageTypes: Set<UTType> = [.png, .jpeg, .gif, .webP]
}

// Pattern: one-definition (docs/patterns.md#one-definition)
// A separate opt-in button left conversation composers without attachments. All three modes own it.
private struct AttachmentPicker: View {
    @Environment(\.buddiesTheme) private var theme
    @Binding var attachments: [MediaAttachmentUpload]
    @Binding var loading: Bool
    let compact: Bool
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
                } else if compact && !attachments.isEmpty {
                    Label("\(attachments.count)", systemImage: "paperclip")
                        .font(.caption2.bold())
                } else {
                    Image(systemName: "plus")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(theme.textSecondary)
                }
            }
            .frame(width: 28, height: 28)
            .background(theme.rawTextBright.withAlpha(0.08).color, in: Circle())
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressScaleButtonStyle())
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
            if compact {
                ForEach(attachments) { attachment in
                    Button("Remove \(attachment.filename)", role: .destructive) {
                        attachments.removeAll { $0.id == attachment.id }
                    }
                }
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
                guard let photo = MediaAttachmentUpload.photo(data) else {
                    onError("Couldn’t identify the selected photo.")
                    continue
                }
                attachments.append(photo)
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
