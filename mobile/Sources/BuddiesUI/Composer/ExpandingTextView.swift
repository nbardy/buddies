import SwiftUI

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

    public init(
        text: Binding<String>,
        placeholder: String,
        minHeight: CGFloat = 38,
        maxHeight: CGFloat = 160,
        isFocused: Binding<Bool>,
        onSubmit: (() -> Void)? = nil
    ) {
        self._text = text
        self.placeholder = placeholder
        self.minHeight = minHeight
        self.maxHeight = maxHeight
        self._isFocused = isFocused
        self.onSubmit = onSubmit
    }

    public var body: some View {
        #if os(iOS)
        iOSExpandingTextView(
            text: $text,
            placeholder: placeholder,
            minHeight: minHeight,
            maxHeight: maxHeight,
            textColor: UIColor(theme.textPrimary),
            placeholderColor: UIColor(theme.textMuted),
            tintColor: UIColor(theme.primary),
            isFocused: $isFocused,
            onSubmit: onSubmit
        )
        #elseif os(macOS)
        ZStack(alignment: .topLeading) {
            if text.isEmpty {
                Text(placeholder)
                    .font(.body)
                    .foregroundStyle(theme.textMuted)
                    .padding(.top, 8)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            macOSExpandingTextView(
                text: $text,
                minHeight: minHeight,
                maxHeight: maxHeight,
                textColor: NSColor(theme.textPrimary),
                isFocused: $isFocused,
                onSubmit: onSubmit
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

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> AutoSizingUITextView {
        let textView = AutoSizingUITextView()
        textView.delegate = context.coordinator
        textView.configure(placeholder: placeholder, minHeight: minHeight, maxHeight: maxHeight)
        textView.applyThemeColors(text: textColor, placeholder: placeholderColor, tint: tintColor)
        textView.text = text
        textView.updatePlaceholderVisibility()
        textView.onSubmitCommand = { [weak coordinator = context.coordinator] in
            coordinator?.handleSubmitCommand()
        }
        return textView
    }

    func updateUIView(_ uiView: AutoSizingUITextView, context: Context) {
        context.coordinator.parent = self
        uiView.minHeight = minHeight
        uiView.maxHeight = maxHeight
        uiView.setPlaceholder(placeholder)
        uiView.applyThemeColors(text: textColor, placeholder: placeholderColor, tint: tintColor)

        // Sync external text changes while leaving active IME composition untouched.
        if uiView.markedTextRange == nil && uiView.text != text {
            let oldText = uiView.text ?? ""
            let oldSelection = uiView.selectedRange
            context.coordinator.isApplyingExternalUpdate = true
            uiView.text = text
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
                guard let uiView, uiView.window != nil, !uiView.isFirstResponder else { return }
                uiView.becomeFirstResponder()
            }
        } else if !isFocused && uiView.isFirstResponder {
            Task { @MainActor [weak uiView] in
                guard let uiView, uiView.isFirstResponder else { return }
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
    }
}

final class AutoSizingUITextView: UITextView {
    var minHeight: CGFloat = 38
    var maxHeight: CGFloat = 160
    var onSubmitCommand: (() -> Void)?

    private let placeholderLabel = UILabel()
    private var lastReportedWidth: CGFloat = 0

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
        font = UIFont.preferredFont(forTextStyle: .body)
        adjustsFontForContentSizeCategory = true
        textColor = .label
        tintColor = .tintColor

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
        placeholderLabel.font = font
        placeholderLabel.textColor = .placeholderText
        placeholderLabel.numberOfLines = 1
        placeholderLabel.lineBreakMode = .byTruncatingTail
        placeholderLabel.isUserInteractionEnabled = false
        placeholderLabel.isAccessibilityElement = false
        placeholderLabel.adjustsFontForContentSizeCategory = true
        placeholderLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(placeholderLabel)

        NSLayoutConstraint.activate([
            placeholderLabel.topAnchor.constraint(equalTo: topAnchor, constant: textContainerInset.top),
            placeholderLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: textContainerInset.left),
            placeholderLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -textContainerInset.right),
        ])
    }

    func setPlaceholder(_ placeholder: String) {
        if placeholderLabel.text != placeholder {
            placeholderLabel.text = placeholder
        }
    }

    func applyThemeColors(text: UIColor, placeholder: UIColor, tint: UIColor) {
        textColor = text
        placeholderLabel.textColor = placeholder
        tintColor = tint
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
    @Binding var isFocused: Bool
    let onSubmit: (() -> Void)?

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
        textView.textColor = textColor
        textView.insertionPointColor = textColor
        textView.string = text
        textView.onReturnSubmit = { [weak coordinator = context.coordinator] in
            coordinator?.handleReturnSubmit() ?? false
        }

        scrollView.documentView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scrollView.documentView as? ComposerNSTextView else { return }
        textView.textColor = textColor
        textView.insertionPointColor = textColor

        if !textView.hasMarkedText() && textView.string != text {
            let oldText = textView.string
            let oldSelection = textView.selectedRange()
            context.coordinator.isApplyingExternalUpdate = true
            textView.string = text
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
    }
}

final class ComposerNSTextView: NSTextView {
    var onReturnSubmit: (() -> Bool)?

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

        font = NSFont.preferredFont(forTextStyle: .body)
        textColor = .labelColor
        insertionPointColor = .labelColor

        textContainerInset = NSSize(width: 0, height: 8)
        textContainer?.lineFragmentPadding = 0
        textContainer?.widthTracksTextView = true
        textContainer?.containerSize = NSSize(width: 280, height: CGFloat.greatestFiniteMagnitude)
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
