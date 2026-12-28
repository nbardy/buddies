import BuddiesVoice
import BuddiesWire
import SwiftUI

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Staged file or image attachment held by the composer before upload.
public struct ComposerAttachment: Sendable, Identifiable, Equatable {
    public let id: UUID
    public let filename: String
    public let mimeType: String
    public let data: Data
    public let isImage: Bool

    public init(
        id: UUID = UUID(),
        filename: String,
        mimeType: String,
        data: Data,
        isImage: Bool
    ) {
        self.id = id
        self.filename = filename
        self.mimeType = mimeType
        self.data = data
        self.isImage = isImage
    }
}

/// Context-specific mode controlling placeholder copy, `@mention` availability,
/// and Send / Queue / Stop / Interrupt controls.
public enum ComposerMode: Sendable, Equatable {
    case channel(channelName: String)
    case thread
    case conversation(isRunning: Bool, queueCount: Int)
}

/// Native SwiftUI composer bar combining `@mention` autocomplete, live Parakeet
/// CoreML dictation, attachment chips, and an expanding native text input.
public struct NativeComposerBar: View {
    @Binding public var text: String
    public let mode: ComposerMode
    public let buddies: [Buddy]
    public let voice: VoiceCoordinator
    @Binding public var attachments: [ComposerAttachment]
    public let isSending: Bool
    public let onSend: () -> Void
    public let onInterruptAndSend: (() -> Void)?
    public let onStop: (() -> Void)?
    public let onPickAttachment: (() -> Void)?

    @State private var isFocused: Bool = false

    public init(
        text: Binding<String>,
        mode: ComposerMode,
        buddies: [Buddy] = [],
        voice: VoiceCoordinator,
        attachments: Binding<[ComposerAttachment]> = .constant([]),
        isSending: Bool = false,
        onSend: @escaping () -> Void,
        onInterruptAndSend: (() -> Void)? = nil,
        onStop: (() -> Void)? = nil,
        onPickAttachment: (() -> Void)? = nil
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
        self.onPickAttachment = onPickAttachment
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

    public var body: some View {
        VStack(spacing: 0) {
            Divider()
                .opacity(0.65)

            VStack(spacing: 0) {
                // 1. Mention autocomplete bar
                if let activeMention {
                    MentionAutocompleteBar(
                        query: activeMention.query,
                        buddies: buddies,
                        onSelect: { buddy in
                            text = MentionParser.insertMention(buddy: buddy, into: text)
                        }
                    )
                    .padding(.top, 4)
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
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 18)
                    .padding(.top, 6)
                }

                // 4. Rounded composer capsule row
                composerRow
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
            }
            .animation(.spring(response: 0.28, dampingFraction: 0.86), value: activeMention?.query)
            .animation(.spring(response: 0.28, dampingFraction: 0.86), value: voice.dictationState)
            .animation(.easeInOut(duration: 0.2), value: attachments.count)
        }
        .background(.bar)
    }

    private var attachmentStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: 8) {
                ForEach(attachments) { attachment in
                    AttachmentChip(attachment: attachment) {
                        #if os(iOS)
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        #endif
                        attachments.removeAll { $0.id == attachment.id }
                    }
                }
            }
            .padding(.horizontal, 12)
        }
        .frame(height: 60)
        .transition(.opacity.combined(with: .move(edge: .bottom)))
    }

    private var composerRow: some View {
        HStack(alignment: .bottom, spacing: 6) {
            if let onPickAttachment {
                Button {
                    #if os(iOS)
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    #endif
                    onPickAttachment()
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 32, height: 32)
                        .background(Self.subtleFill, in: Circle())
                }
                .buttonStyle(.plain)
                .padding(.bottom, 2)
                .accessibilityLabel("Attach file")
            }

            ExpandingTextView(
                text: $text,
                placeholder: placeholderText,
                minHeight: 36,
                maxHeight: 160,
                isFocused: $isFocused,
                onSubmit: handleSubmit
            )
            .padding(.leading, onPickAttachment == nil ? 8 : 2)
            .padding(.trailing, 2)

            HStack(alignment: .center, spacing: 4) {
                micButton
                trailingActionButtons
            }
            .padding(.bottom, 2)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(Self.cardFill, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(composerBorderColor, lineWidth: isFocused || voice.dictationState == .listening ? 1.1 : 0.75)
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
                    case .listening:
                        Image(systemName: "waveform")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.red)
                    case .idle, .error:
                        Image(systemName: "mic")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(width: 32, height: 32)
                .background(
                    voice.dictationState == .listening ? Color.red.opacity(0.14) : Color.clear,
                    in: Circle()
                )

                if voice.dictationState == .listening {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 7, height: 7)
                        .offset(x: -2, y: 2)
                }
            }
        }
        .buttonStyle(.plain)
        .disabled(voice.dictationState == .preparing || voice.dictationState == .finalizing)
        .accessibilityLabel(micAccessibilityLabel)
    }

    @ViewBuilder
    private var trailingActionButtons: some View {
        if isConversationRunning {
            if hasDraftContent {
                if let onInterruptAndSend {
                    Button {
                        #if os(iOS)
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        #endif
                        onInterruptAndSend()
                    } label: {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.orange)
                            .frame(width: 30, height: 30)
                            .background(Color.orange.opacity(0.15), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isSending)
                    .accessibilityLabel("Interrupt and send immediately")
                }

                Button {
                    handleSubmit()
                } label: {
                    Group {
                        if isSending {
                            ProgressView()
                                .controlSize(.small)
                                .tint(.white)
                        } else {
                            Image(systemName: "arrow.up")
                                .font(.system(size: 14, weight: .bold))
                                .foregroundStyle(.white)
                        }
                    }
                    .frame(width: 32, height: 32)
                    .background(Color.accentColor, in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(isSending)
                .accessibilityLabel("Queue message")
            }

            if let onStop {
                Button {
                    #if os(iOS)
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    #endif
                    onStop()
                } label: {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 32, height: 32)
                        .background(Color.red.opacity(0.9), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Stop running turn")
            }
        } else {
            Button {
                handleSubmit()
            } label: {
                Group {
                    if isSending {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                    } else {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(hasDraftContent ? Color.white : Color.secondary.opacity(0.7))
                    }
                }
                .frame(width: 32, height: 32)
                .background(
                    hasDraftContent ? Color.accentColor : Self.subtleFill,
                    in: Circle()
                )
            }
            .buttonStyle(.plain)
            .disabled(!hasDraftContent || isSending)
            .accessibilityLabel("Send message")
        }
    }

    private func handleSubmit() {
        guard hasDraftContent, !isSending else { return }
        #if os(iOS)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        #endif
        onSend()
    }

    private func handleMicTap() {
        #if os(iOS)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        #endif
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
            return Color.red.opacity(0.5)
        }
        if isFocused {
            return Color.accentColor.opacity(0.55)
        }
        return Self.borderColor
    }

    private static var cardFill: Color {
        #if os(iOS)
        Color(uiColor: .secondarySystemGroupedBackground)
        #elseif os(macOS)
        Color(nsColor: .controlBackgroundColor)
        #else
        Color.secondary.opacity(0.1)
        #endif
    }

    private static var subtleFill: Color {
        #if os(iOS)
        Color(uiColor: .tertiarySystemFill)
        #elseif os(macOS)
        Color(nsColor: .controlColor)
        #else
        Color.secondary.opacity(0.18)
        #endif
    }

    private static var borderColor: Color {
        #if os(iOS)
        Color(uiColor: .separator).opacity(0.45)
        #elseif os(macOS)
        Color(nsColor: .separatorColor).opacity(0.55)
        #else
        Color.secondary.opacity(0.3)
        #endif
    }
}

private struct AttachmentChip: View {
    let attachment: ComposerAttachment
    let onRemove: () -> Void

    var body: some View {
        ZStack(alignment: .topTrailing) {
            if attachment.isImage, let thumbnail = Self.decodedImage(from: attachment.data) {
                thumbnail
                    .resizable()
                    .scaledToFill()
                    .frame(width: 54, height: 54)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Self.chipBorder, lineWidth: 0.75)
                    )
            } else {
                HStack(spacing: 6) {
                    Image(systemName: attachment.isImage ? "photo" : "doc.fill")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Text(attachment.filename)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .frame(maxWidth: 120, alignment: .leading)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 12)
                .background(Self.chipFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Self.chipBorder, lineWidth: 0.75)
                )
            }

            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 16))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, Color.black.opacity(0.65))
            }
            .buttonStyle(.plain)
            .offset(x: 5, y: -5)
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

    private static var chipFill: Color {
        #if os(iOS)
        Color(uiColor: .secondarySystemGroupedBackground)
        #elseif os(macOS)
        Color(nsColor: .controlBackgroundColor)
        #else
        Color.secondary.opacity(0.12)
        #endif
    }

    private static var chipBorder: Color {
        #if os(iOS)
        Color(uiColor: .separator).opacity(0.45)
        #elseif os(macOS)
        Color(nsColor: .separatorColor).opacity(0.55)
        #else
        Color.secondary.opacity(0.3)
        #endif
    }
}
