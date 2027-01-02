import BuddiesCore
import SwiftUI
import UniformTypeIdentifiers

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Native auto-sizing multi-line text input that grows smoothly from `minHeight`
/// up to `maxHeight`, enables internal scrolling only beyond `maxHeight`, and
/// preserves the caret/selection across external updates (such as Parakeet
/// dictation or `@mention` token insertion).
public struct ExpandingTextView: View {
    @Environment(\.buddiesTheme) private var theme

    @Binding public var text: String
    public let placeholder: String
    public let minHeight: CGFloat
    public let maxHeight: CGFloat
    @Binding public var isFocused: Bool
    public let onSubmit: (() -> Void)?
    public let onPasteAttachments: (([MediaAttachmentUpload]) -> Void)?

    public init(
        text: Binding<String>,
        placeholder: String,
        minHeight: CGFloat = 38,
        maxHeight: CGFloat = 160,
        isFocused: Binding<Bool>,
        onSubmit: (() -> Void)? = nil,
        onPasteAttachments: (([MediaAttachmentUpload]) -> Void)? = nil
    ) {
        self._text = text
        self.placeholder = placeholder
        self.minHeight = minHeight
        self.maxHeight = maxHeight
        self._isFocused = isFocused
        self.onSubmit = onSubmit
        self.onPasteAttachments = onPasteAttachments
    }

    public var body: some View {
        #if os(iOS)
        iOSExpandingTextView(
            text: $text,
            placeholder: placeholder,
            minHeight: minHeight,
            maxHeight: maxHeight,
            textColor: UIColor(theme.textPrimary),
            // Desktop ChannelComposer.css uses 62% primary ink for legible placeholders on elevated surfaces.
            placeholderColor: UIColor(theme.textPrimary.opacity(0.62)),
            tintColor: UIColor(theme.primary),
            isFocused: $isFocused,
            onSubmit: onSubmit,
            onPasteAttachments: onPasteAttachments
        )
        #elseif os(macOS)
        ZStack(alignment: .topLeading) {
            if text.isEmpty {
                Text(placeholder)
                    .font(.system(size: 15.5, weight: .regular))
                    .lineSpacing(3.5)
                    .foregroundStyle(theme.textPrimary.opacity(0.62))
                    .padding(.top, 8)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            macOSExpandingTextView(
                text: $text,
                minHeight: minHeight,
                maxHeight: maxHeight,
                textColor: NSColor(theme.textPrimary),
                tintColor: NSColor(theme.primary),
                isFocused: $isFocused,
                onSubmit: onSubmit,
                onPasteAttachments: onPasteAttachments
            )
        }
        #else
        TextField(placeholder, text: $text, axis: .vertical)
            .lineLimit(1...8)
        #endif
    }
}

// MARK: - Shared Caret Preservation

private enum CaretPreservation {
    /// Computes an updated UTF-16 selection range when `oldText` is replaced externally
    /// by `newText` (e.g., appended dictation or an inserted `@mention` token).
    static func adjustedSelection(
        oldText: String,
        newText: String,
        oldSelection: NSRange
    ) -> NSRange {
        let oldNS = oldText as NSString
        let newNS = newText as NSString
        let oldLen = oldNS.length
        let newLen = newNS.length

        if newLen == 0 {
            return NSRange(location: 0, length: 0)
        }

        // Common UTF-16 prefix length.
        let minLen = min(oldLen, newLen)
        var prefix = 0
        while prefix < minLen && oldNS.character(at: prefix) == newNS.character(at: prefix) {
            prefix += 1
        }

        // Common UTF-16 suffix length (without overlapping prefix).
        var suffix = 0
        while suffix < (minLen - prefix)
            && oldNS.character(at: oldLen - 1 - suffix) == newNS.character(at: newLen - 1 - suffix)
        {
            suffix += 1
        }

        let oldSelStart = max(0, min(oldSelection.location, oldLen))
        let oldSelEnd = max(oldSelStart, min(oldSelection.location + oldSelection.length, oldLen))
        let oldEditEnd = oldLen - suffix
        let newEditEnd = newLen - suffix

        let targetLocation: Int
        if oldSelEnd <= prefix && !(oldSelStart == oldLen && oldSelEnd == oldLen) {
            // Caret was strictly before the edited span — leave it anchored.
            targetLocation = oldSelStart
            let targetLength = min(oldSelection.length, max(0, newLen - targetLocation))
            return clampAvoidSplitSurrogate(
                NSRange(location: targetLocation, length: targetLength),
                in: newNS
            )
        } else if oldSelStart >= oldEditEnd {
            // Caret was at or after the end of the edited span — shift by delta.
            let delta = newLen - oldLen
            targetLocation = max(0, min(oldSelStart + delta, newLen))
            let targetLength = min(oldSelection.length, max(0, newLen - targetLocation))
            return clampAvoidSplitSurrogate(
                NSRange(location: targetLocation, length: targetLength),
                in: newNS
            )
        } else {
            // Caret overlapped the replaced span (e.g. `@Le` -> `[@Lead](buddy:id) `).
            targetLocation = max(0, min(newEditEnd, newLen))
            return clampAvoidSplitSurrogate(
                NSRange(location: targetLocation, length: 0),
                in: newNS
            )
        }
    }

    private static func clampAvoidSplitSurrogate(_ range: NSRange, in text: NSString) -> NSRange {
        let len = text.length
        guard len > 0 else { return NSRange(location: 0, length: 0) }
        var loc = max(0, min(range.location, len))
        if loc > 0 && loc < len {
            let char = text.character(at: loc)
            if (0xDC00...0xDFFF).contains(char) {
                loc += 1
            }
        }
        var end = max(loc, min(range.location + range.length, len))
        if end > 0 && end < len {
            let char = text.character(at: end)
            if (0xDC00...0xDFFF).contains(char) {
                end += 1
            }
        }
        return NSRange(location: loc, length: max(0, end - loc))
    }
}

// MARK: - iOS (UIKit UITextView)

#if os(iOS)
private struct iOSExpandingTextView: UIViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let minHeight: CGFloat
    let maxHeight: CGFloat
    let textColor: UIColor
    let placeholderColor: UIColor
    let tintColor: UIColor
    @Binding var isFocused: Bool
    let onSubmit: (() -> Void)?
    let onPasteAttachments: (([MediaAttachmentUpload]) -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> AutoSizingUITextView {
        let textView = AutoSizingUITextView()
        textView.delegate = context.coordinator
        textView.configure(placeholder: placeholder, minHeight: minHeight, maxHeight: maxHeight)
        textView.applyThemeColors(text: textColor, placeholder: placeholderColor, tint: tintColor)
        textView.text = text
        textView.selectedRange = NSRange(location: text.utf16.count, length: 0)
        textView.updatePlaceholderVisibility()
        textView.onSubmitCommand = { [weak coordinator = context.coordinator] in
            coordinator?.handleSubmitCommand()
        }
        textView.onPasteAttachments = { [weak coordinator = context.coordinator] attachments in
            coordinator?.handlePasteAttachments(attachments)
        }
        return textView
    }

    func updateUIView(_ uiView: AutoSizingUITextView, context: Context) {
        context.coordinator.parent = self
        uiView.minHeight = minHeight
        if uiView.maxHeight != maxHeight {
            uiView.maxHeight = maxHeight
            uiView.invalidateIntrinsicContentSize()
        }
        uiView.setPlaceholder(placeholder)
        uiView.applyThemeColors(text: textColor, placeholder: placeholderColor, tint: tintColor)

        // Sync external text changes while leaving active IME composition untouched.
        if uiView.markedTextRange == nil && uiView.text != text {
            let oldText = uiView.text ?? ""
            let oldSelection = uiView.selectedRange
            context.coordinator.isApplyingExternalUpdate = true
            uiView.setExternalText(text)
            let newSelection = CaretPreservation.adjustedSelection(
                oldText: oldText,
                newText: text,
                oldSelection: oldSelection
            )
            uiView.selectedRange = newSelection
            context.coordinator.isApplyingExternalUpdate = false
            uiView.updatePlaceholderVisibility()
            uiView.syncScrollState(forWidth: uiView.bounds.width)
            uiView.invalidateIntrinsicContentSize()
            if uiView.isScrollEnabled {
                uiView.scrollRangeToVisible(newSelection)
            }
        } else {
            uiView.updatePlaceholderVisibility()
        }

        // Sync focus state asynchronously to avoid re-entrant SwiftUI layout mutations.
        if isFocused && !uiView.isFirstResponder && uiView.window != nil {
            Task { @MainActor [weak uiView] in
                guard isFocused, let uiView, uiView.window != nil, !uiView.isFirstResponder else { return }
                uiView.becomeFirstResponder()
            }
        } else if !isFocused && uiView.isFirstResponder {
            Task { @MainActor [weak uiView] in
                guard !isFocused, let uiView, uiView.isFirstResponder else { return }
                uiView.resignFirstResponder()
            }
        }
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        uiView: AutoSizingUITextView,
        context: Context
    ) -> CGSize? {
        let fallbackWidth = uiView.bounds.width > 0 ? uiView.bounds.width : 280
        let targetWidth: CGFloat
        if let proposedWidth = proposal.width, proposedWidth.isFinite, proposedWidth > 0 {
            targetWidth = proposedWidth
        } else {
            targetWidth = fallbackWidth
        }

        let contentHeight = uiView.measuredContentHeight(forWidth: targetWidth)
        let clampedHeight = min(max(contentHeight, minHeight), maxHeight)
        let shouldScroll = contentHeight > maxHeight + 0.5

        if uiView.isScrollEnabled != shouldScroll {
            Task { @MainActor [weak uiView] in
                guard let uiView else { return }
                if uiView.isScrollEnabled != shouldScroll {
                    uiView.isScrollEnabled = shouldScroll
                    if shouldScroll {
                        uiView.scrollRangeToVisible(uiView.selectedRange)
                    } else {
                        uiView.setContentOffset(.zero, animated: false)
                    }
                }
            }
        }

        return CGSize(width: targetWidth, height: clampedHeight)
    }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: iOSExpandingTextView
        var isApplyingExternalUpdate = false

        init(_ parent: iOSExpandingTextView) {
            self.parent = parent
        }

        func textViewDidChange(_ textView: UITextView) {
            guard !isApplyingExternalUpdate else { return }
            guard let autoView = textView as? AutoSizingUITextView else { return }

            let updated = autoView.text ?? ""
            if parent.text != updated {
                parent.text = updated
            }
            autoView.updatePlaceholderVisibility()
            autoView.syncScrollState(forWidth: autoView.bounds.width)
            autoView.invalidateIntrinsicContentSize()
            if autoView.isScrollEnabled {
                autoView.scrollRangeToVisible(autoView.selectedRange)
            }
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            if !parent.isFocused {
                parent.isFocused = true
            }
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            if parent.isFocused {
                parent.isFocused = false
            }
        }

        func handleSubmitCommand() {
            parent.onSubmit?()
        }

        func handlePasteAttachments(_ attachments: [MediaAttachmentUpload]) {
            parent.onPasteAttachments?(attachments)
        }
    }
}

final class AutoSizingUITextView: UITextView {
    var minHeight: CGFloat = 38
    var maxHeight: CGFloat = 160
    var onSubmitCommand: (() -> Void)?
    var onPasteAttachments: (([MediaAttachmentUpload]) -> Void)?

    private let placeholderLabel = UILabel()
    private var lastReportedWidth: CGFloat = 0
    private var appliedTextColor: UIColor?
    private var appliedPlaceholderColor: UIColor?
    private var appliedTintColor: UIColor?
    private var composerFont: UIFont = UIFontMetrics(forTextStyle: .body).scaledFont(
        for: UIFont.systemFont(ofSize: 15.5, weight: .regular)
    )
    private lazy var composerParagraphStyle: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 3.5
        style.lineBreakMode = .byWordWrapping
        return style
    }()

    override var keyCommands: [UIKeyCommand]? {
        var commands = super.keyCommands ?? []
        if onSubmitCommand != nil {
            let submit = UIKeyCommand(
                input: "\r",
                modifierFlags: .command,
                action: #selector(handleSubmitKeyCommand)
            )
            submit.wantsPriorityOverSystemBehavior = true
            commands.append(submit)
        }
        return commands
    }

    override var font: UIFont? {
        didSet {
            placeholderLabel.font = font
        }
    }

    func configure(placeholder: String, minHeight: CGFloat, maxHeight: CGFloat) {
        self.minHeight = minHeight
        self.maxHeight = maxHeight

        backgroundColor = .clear
        font = composerFont
        adjustsFontForContentSizeCategory = true
        textColor = .label
        tintColor = .tintColor
        typingAttributes = currentTypingAttributes(textColor: .label)

        textContainerInset = UIEdgeInsets(top: 8, left: 0, bottom: 8, right: 0)
        textContainer.lineFragmentPadding = 0
        textContainer.widthTracksTextView = true

        isScrollEnabled = false
        alwaysBounceVertical = false
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = true
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        autocorrectionType = .yes
        spellCheckingType = .yes
        autocapitalizationType = .sentences
        smartDashesType = .default
        smartQuotesType = .default
        returnKeyType = .default

        placeholderLabel.text = placeholder
        placeholderLabel.font = composerFont
        placeholderLabel.textColor = .placeholderText
        placeholderLabel.numberOfLines = 0
        placeholderLabel.lineBreakMode = .byWordWrapping
        placeholderLabel.isUserInteractionEnabled = false
        placeholderLabel.isAccessibilityElement = false
        placeholderLabel.adjustsFontForContentSizeCategory = true
        placeholderLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(placeholderLabel)

        NSLayoutConstraint.activate([
            placeholderLabel.topAnchor.constraint(equalTo: topAnchor, constant: textContainerInset.top),
            placeholderLabel.leadingAnchor.constraint(equalTo: frameLayoutGuide.leadingAnchor, constant: textContainerInset.left),
            placeholderLabel.trailingAnchor.constraint(lessThanOrEqualTo: frameLayoutGuide.trailingAnchor, constant: -textContainerInset.right),
        ])
    }

    func setPlaceholder(_ placeholder: String) {
        if placeholderLabel.text != placeholder {
            placeholderLabel.text = placeholder
        }
    }

    func setExternalText(_ newText: String) {
        let color = appliedTextColor ?? textColor ?? .label
        attributedText = NSAttributedString(
            string: newText,
            attributes: currentTypingAttributes(textColor: color)
        )
        typingAttributes = currentTypingAttributes(textColor: color)
    }

    func applyThemeColors(text: UIColor, placeholder: UIColor, tint: UIColor) {
        if !Self.colorsEqual(appliedTintColor, tint, in: traitCollection) {
            tintColor = tint
            appliedTintColor = tint
        }

        if !Self.colorsEqual(appliedPlaceholderColor, placeholder, in: traitCollection) {
            placeholderLabel.textColor = placeholder
            appliedPlaceholderColor = placeholder
        }

        guard !Self.colorsEqual(appliedTextColor, text, in: traitCollection) else {
            return
        }

        // Never mutate textStorage attributes during active IME composition;
        // leave appliedTextColor unset so the next updateUIView retries once committed.
        guard markedTextRange == nil else { return }

        let savedSelection = selectedRange
        let savedOffset = contentOffset
        typingAttributes = currentTypingAttributes(textColor: text)

        if textStorage.length > 0 {
            textStorage.beginEditing()
            textStorage.addAttributes(
                [
                    .foregroundColor: text,
                    .font: font ?? composerFont,
                    .paragraphStyle: composerParagraphStyle,
                ],
                range: NSRange(location: 0, length: textStorage.length)
            )
            textStorage.endEditing()
        } else {
            textColor = text
        }

        if selectedRange != savedSelection {
            let maxLen = textStorage.length
            let safeLoc = max(0, min(savedSelection.location, maxLen))
            let safeLen = max(0, min(savedSelection.length, maxLen - safeLoc))
            selectedRange = NSRange(location: safeLoc, length: safeLen)
        }
        if contentOffset != savedOffset {
            setContentOffset(savedOffset, animated: false)
        }
        appliedTextColor = text
    }

    private func currentTypingAttributes(textColor: UIColor) -> [NSAttributedString.Key: Any] {
        [
            .font: font ?? composerFont,
            .foregroundColor: textColor,
            .paragraphStyle: composerParagraphStyle,
        ]
    }

    private static func colorsEqual(_ lhs: UIColor?, _ rhs: UIColor?, in traits: UITraitCollection) -> Bool {
        guard let lhs, let rhs else { return lhs == nil && rhs == nil }
        let c1 = lhs.resolvedColor(with: traits)
        let c2 = rhs.resolvedColor(with: traits)
        var r1: CGFloat = 0, g1: CGFloat = 0, b1: CGFloat = 0, a1: CGFloat = 0
        var r2: CGFloat = 0, g2: CGFloat = 0, b2: CGFloat = 0, a2: CGFloat = 0
        guard c1.getRed(&r1, green: &g1, blue: &b1, alpha: &a1),
              c2.getRed(&r2, green: &g2, blue: &b2, alpha: &a2) else {
            return c1 == c2
        }
        let eps: CGFloat = 0.002
        return abs(r1 - r2) < eps && abs(g1 - g2) < eps && abs(b1 - b2) < eps && abs(a1 - a2) < eps
    }

    func updatePlaceholderVisibility() {
        let shouldHide = !(text?.isEmpty ?? true) || markedTextRange != nil
        if placeholderLabel.isHidden != shouldHide {
            placeholderLabel.isHidden = shouldHide
        }
    }

    func measuredContentHeight(forWidth width: CGFloat) -> CGFloat {
        let horizontalInset = textContainerInset.left + textContainerInset.right + textContainer.lineFragmentPadding * 2
        let contentWidth = max(1, width - horizontalInset)
        if abs(textContainer.size.width - contentWidth) > 0.5 {
            textContainer.size = CGSize(width: contentWidth, height: .greatestFiniteMagnitude)
        }
        let fitted = sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        return ceil(fitted)
    }

    func syncScrollState(forWidth width: CGFloat) {
        guard width > 0 else { return }
        let contentHeight = measuredContentHeight(forWidth: width)
        let shouldScroll = contentHeight > maxHeight + 0.5
        if isScrollEnabled != shouldScroll {
            isScrollEnabled = shouldScroll
            if !shouldScroll {
                setContentOffset(.zero, animated: false)
            }
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if abs(bounds.width - lastReportedWidth) > 0.5 {
            lastReportedWidth = bounds.width
            syncScrollState(forWidth: bounds.width)
            invalidateIntrinsicContentSize()
        }
    }

    override var intrinsicContentSize: CGSize {
        let width = bounds.width > 0 ? bounds.width : 280
        let height = min(max(measuredContentHeight(forWidth: width), minHeight), maxHeight)
        return CGSize(width: UIView.noIntrinsicMetric, height: height)
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)), onPasteAttachments != nil, Self.pasteboardHasAttachableContent(.general) {
            return true
        }
        return super.canPerformAction(action, withSender: sender)
    }

    override func paste(_ sender: Any?) {
        guard let onPasteAttachments, Self.pasteboardHasAttachableContent(.general) else {
            super.paste(sender)
            return
        }
        let pasteboard = UIPasteboard.general
        let providers = pasteboard.itemProviders
        let fallbackImages = pasteboard.images ?? []
        Task { @MainActor in
            let loaded = await Self.loadPasteboardAttachments(providers: providers, fallbackImages: fallbackImages)
            if !loaded.isEmpty {
                onPasteAttachments(loaded)
            } else {
                // Pass nil instead of capturing non-Sendable `sender` under Swift 6 strict concurrency.
                super.paste(nil)
            }
        }
    }

    private static func pasteboardHasAttachableContent(_ pasteboard: UIPasteboard) -> Bool {
        if pasteboard.hasImages { return true }
        let attachableTypes: [UTType] = [.image, .movie, .pdf, .fileURL]
        return pasteboard.itemProviders.contains { provider in
            attachableTypes.contains { provider.hasItemConformingToTypeIdentifier($0.identifier) }
        }
    }

    private static func loadPasteboardAttachments(
        providers: [NSItemProvider],
        fallbackImages: [UIImage]
    ) async -> [MediaAttachmentUpload] {
        var attachments: [MediaAttachmentUpload] = []
        let candidateTypes: [UTType] = [.fileURL, .image, .movie, .pdf]

        for (index, provider) in providers.enumerated() {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier),
               let url = await loadFileURL(from: provider),
               let fileAttachment = readAttachment(from: url)
            {
                attachments.append(fileAttachment)
                continue
            }
            guard let matchedType = candidateTypes.dropFirst().first(where: {
                provider.hasItemConformingToTypeIdentifier($0.identifier)
            }) else {
                continue
            }
            if let data = await loadData(from: provider, type: matchedType) {
                if matchedType.conforms(to: .image), let photo = MediaAttachmentUpload.photo(data) {
                    attachments.append(photo)
                    continue
                }
                let ext = matchedType.preferredFilenameExtension ?? (matchedType.conforms(to: .image) ? "png" : "bin")
                let mime = matchedType.preferredMIMEType ?? "application/octet-stream"
                let baseName = provider.suggestedName.flatMap { $0.isEmpty ? nil : $0 } ?? "pasted-\(index + 1)"
                let filename = baseName.hasSuffix(".\(ext)") ? baseName : "\(baseName).\(ext)"
                attachments.append(MediaAttachmentUpload(filename: filename, mimeType: mime, data: data))
            }
        }

        if attachments.isEmpty {
            for (index, image) in fallbackImages.enumerated() {
                if let png = image.pngData() {
                    attachments.append(
                        MediaAttachmentUpload(
                            filename: "pasted-image-\(index + 1).png",
                            mimeType: "image/png",
                            data: png
                        )
                    )
                } else if let jpg = image.jpegData(compressionQuality: 0.9) {
                    attachments.append(
                        MediaAttachmentUpload(
                            filename: "pasted-image-\(index + 1).jpg",
                            mimeType: "image/jpeg",
                            data: jpg
                        )
                    )
                }
            }
        }
        return attachments
    }

    private static func loadFileURL(from provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                if let url = item as? URL {
                    continuation.resume(returning: url)
                } else if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) {
                    continuation.resume(returning: url)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private static func loadData(from provider: NSItemProvider, type: UTType) async -> Data? {
        await withCheckedContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: type.identifier) { data, _ in
                continuation.resume(returning: data)
            }
        }
    }

    private static func readAttachment(from url: URL) -> MediaAttachmentUpload? {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else { return nil }
        let filename = url.lastPathComponent.isEmpty ? "attachment" : url.lastPathComponent
        let utType = UTType(filenameExtension: url.pathExtension)
        let mimeType = utType?.preferredMIMEType ?? "application/octet-stream"
        return MediaAttachmentUpload(filename: filename, mimeType: mimeType, data: data)
    }

    @objc private func handleSubmitKeyCommand() {
        onSubmitCommand?()
    }
}
#endif

// MARK: - macOS (AppKit NSScrollView + NSTextView)

#if os(macOS)
private struct macOSExpandingTextView: NSViewRepresentable {
    @Binding var text: String
    let minHeight: CGFloat
    let maxHeight: CGFloat
    let textColor: NSColor
    let tintColor: NSColor
    @Binding var isFocused: Bool
    let onSubmit: (() -> Void)?
    let onPasteAttachments: (([MediaAttachmentUpload]) -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.scrollerStyle = .overlay

        let textView = ComposerNSTextView()
        textView.delegate = context.coordinator
        textView.configure()
        textView.applyThemeColors(text: textColor, tint: tintColor)
        textView.setExternalText(text)
        textView.onReturnSubmit = { [weak coordinator = context.coordinator] in
            coordinator?.handleReturnSubmit() ?? false
        }
        textView.onPasteAttachments = { [weak coordinator = context.coordinator] attachments in
            coordinator?.handlePasteAttachments(attachments)
        }

        scrollView.documentView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scrollView.documentView as? ComposerNSTextView else { return }
        textView.applyThemeColors(text: textColor, tint: tintColor)

        if !textView.hasMarkedText() && textView.string != text {
            let oldText = textView.string
            let oldSelection = textView.selectedRange()
            context.coordinator.isApplyingExternalUpdate = true
            textView.setExternalText(text)
            let newSelection = CaretPreservation.adjustedSelection(
                oldText: oldText,
                newText: text,
                oldSelection: oldSelection
            )
            textView.setSelectedRange(newSelection)
            context.coordinator.isApplyingExternalUpdate = false
            textView.scrollRangeToVisible(newSelection)
        }

        if let window = textView.window {
            let isCurrentlyFirst = window.firstResponder === textView
            if isFocused && !isCurrentlyFirst {
                Task { @MainActor [weak textView, weak window] in
                    guard let textView, let window, window.firstResponder !== textView else { return }
                    window.makeFirstResponder(textView)
                }
            } else if !isFocused && isCurrentlyFirst {
                Task { @MainActor [weak textView, weak window] in
                    guard let textView, let window, window.firstResponder === textView else { return }
                    window.makeFirstResponder(nil)
                }
            }
        }
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView scrollView: NSScrollView,
        context: Context
    ) -> CGSize? {
        guard let textView = scrollView.documentView as? ComposerNSTextView else {
            return CGSize(width: proposal.width ?? 280, height: minHeight)
        }

        let fallbackWidth = scrollView.bounds.width > 0 ? scrollView.bounds.width : 280
        let targetWidth: CGFloat
        if let proposedWidth = proposal.width, proposedWidth.isFinite, proposedWidth > 0 {
            targetWidth = proposedWidth
        } else {
            targetWidth = fallbackWidth
        }

        let contentHeight = textView.measuredContentHeight(forWidth: targetWidth)
        let clampedHeight = min(max(contentHeight, minHeight), maxHeight)
        let shouldScroll = contentHeight > maxHeight + 0.5

        if scrollView.hasVerticalScroller != shouldScroll {
            Task { @MainActor [weak scrollView] in
                guard let scrollView else { return }
                if scrollView.hasVerticalScroller != shouldScroll {
                    scrollView.hasVerticalScroller = shouldScroll
                }
            }
        }

        return CGSize(width: targetWidth, height: clampedHeight)
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: macOSExpandingTextView
        var isApplyingExternalUpdate = false

        init(_ parent: macOSExpandingTextView) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard !isApplyingExternalUpdate else { return }
            guard let textView = notification.object as? NSTextView else { return }
            let updated = textView.string
            if parent.text != updated {
                parent.text = updated
            }
        }

        func textDidBeginEditing(_ notification: Notification) {
            if !parent.isFocused {
                parent.isFocused = true
            }
        }

        func textDidEndEditing(_ notification: Notification) {
            if parent.isFocused {
                parent.isFocused = false
            }
        }

        func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                let shiftHeld = NSApp.currentEvent?.modifierFlags.contains(.shift) ?? false
                if !shiftHeld, let onSubmit = parent.onSubmit {
                    onSubmit()
                    return true
                }
            }
            return false
        }

        func handleReturnSubmit() -> Bool {
            guard let onSubmit = parent.onSubmit else { return false }
            onSubmit()
            return true
        }

        func handlePasteAttachments(_ attachments: [MediaAttachmentUpload]) {
            parent.onPasteAttachments?(attachments)
        }
    }
}

final class ComposerNSTextView: NSTextView {
    var onReturnSubmit: (() -> Bool)?
    var onPasteAttachments: (([MediaAttachmentUpload]) -> Void)?

    override func paste(_ sender: Any?) {
        guard let onPasteAttachments else {
            super.paste(sender)
            return
        }
        let pb = NSPasteboard.general
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty
        {
            let loaded = urls.compactMap(Self.readAttachment(from:))
            if !loaded.isEmpty {
                onPasteAttachments(loaded)
                return
            }
        }
        // Only intercept raw image paste when no plain text accompanies it (e.g. spreadsheets copy both).
        if pb.string(forType: .string) == nil,
           let image = NSImage(pasteboard: pb),
           let tiff = image.tiffRepresentation,
           let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:])
        {
            onPasteAttachments([
                MediaAttachmentUpload(
                    filename: "pasted-image.png",
                    mimeType: "image/png",
                    data: png
                ),
            ])
            return
        }
        super.paste(sender)
    }

    private static func readAttachment(from url: URL) -> MediaAttachmentUpload? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let filename = url.lastPathComponent.isEmpty ? "attachment" : url.lastPathComponent
        let utType = UTType(filenameExtension: url.pathExtension)
        let mimeType = utType?.preferredMIMEType ?? "application/octet-stream"
        return MediaAttachmentUpload(filename: filename, mimeType: mimeType, data: data)
    }

    private var appliedTextColor: NSColor?
    private var appliedTintColor: NSColor?
    private let composerFont = NSFont.systemFont(ofSize: 15.5, weight: .regular)
    private lazy var composerParagraphStyle: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 3.5
        style.lineBreakMode = .byWordWrapping
        return style
    }()

    func configure() {
        drawsBackground = false
        isRichText = false
        importsGraphics = false
        isEditable = true
        isSelectable = true
        allowsUndo = true
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticSpellingCorrectionEnabled = true
        isContinuousSpellCheckingEnabled = true
        isVerticallyResizable = true
        isHorizontallyResizable = false
        autoresizingMask = [.width]

        font = composerFont
        textColor = .labelColor
        insertionPointColor = .controlAccentColor
        defaultParagraphStyle = composerParagraphStyle
        typingAttributes = currentTypingAttributes(textColor: .labelColor)

        textContainerInset = NSSize(width: 0, height: 8)
        textContainer?.lineFragmentPadding = 0
        textContainer?.widthTracksTextView = true
        textContainer?.containerSize = NSSize(width: 280, height: CGFloat.greatestFiniteMagnitude)
    }

    func setExternalText(_ newText: String) {
        let color = appliedTextColor ?? textColor ?? .labelColor
        string = newText
        if let textStorage, textStorage.length > 0 {
            textStorage.addAttributes(
                currentTypingAttributes(textColor: color),
                range: NSRange(location: 0, length: textStorage.length)
            )
        }
        typingAttributes = currentTypingAttributes(textColor: color)
    }

    func applyThemeColors(text: NSColor, tint: NSColor) {
        if !Self.colorsEqual(appliedTintColor, tint) {
            insertionPointColor = tint
            appliedTintColor = tint
        }

        guard !Self.colorsEqual(appliedTextColor, text), !hasMarkedText() else { return }

        let savedSelection = selectedRange()
        typingAttributes = currentTypingAttributes(textColor: text)
        if let textStorage, textStorage.length > 0 {
            textStorage.beginEditing()
            textStorage.addAttributes(
                currentTypingAttributes(textColor: text),
                range: NSRange(location: 0, length: textStorage.length)
            )
            textStorage.endEditing()
        } else {
            textColor = text
        }
        if selectedRange() != savedSelection {
            setSelectedRange(savedSelection)
        }
        appliedTextColor = text
    }

    private func currentTypingAttributes(textColor: NSColor) -> [NSAttributedString.Key: Any] {
        [
            .font: font ?? composerFont,
            .foregroundColor: textColor,
            .paragraphStyle: composerParagraphStyle,
        ]
    }

    private static func colorsEqual(_ lhs: NSColor?, _ rhs: NSColor?) -> Bool {
        guard let lhs, let rhs else { return lhs == nil && rhs == nil }
        guard let c1 = lhs.usingColorSpace(.sRGB),
              let c2 = rhs.usingColorSpace(.sRGB) else {
            return lhs == rhs
        }
        let eps: CGFloat = 0.002
        return abs(c1.redComponent - c2.redComponent) < eps
            && abs(c1.greenComponent - c2.greenComponent) < eps
            && abs(c1.blueComponent - c2.blueComponent) < eps
            && abs(c1.alphaComponent - c2.alphaComponent) < eps
    }

    func measuredContentHeight(forWidth width: CGFloat) -> CGFloat {
        guard let textContainer, let layoutManager else {
            return 38
        }
        let horizontalInset = textContainerInset.width * 2 + textContainer.lineFragmentPadding * 2
        let contentWidth = max(1, width - horizontalInset)
        if abs(textContainer.containerSize.width - contentWidth) > 0.5 {
            textContainer.containerSize = NSSize(width: contentWidth, height: .greatestFiniteMagnitude)
        }
        layoutManager.ensureLayout(for: textContainer)
        let used = layoutManager.usedRect(for: textContainer)
        let lineHeight = layoutManager.defaultLineHeight(for: font ?? .preferredFont(forTextStyle: .body))
        return ceil(max(used.height, lineHeight) + textContainerInset.height * 2)
    }
}
#endif
