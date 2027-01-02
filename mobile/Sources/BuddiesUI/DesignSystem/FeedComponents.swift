import BuddiesCore
import BuddiesWire
import SwiftUI

// MARK: - Cross-Platform Toolbar Placement

extension ToolbarItemPlacement {
    static var buddiesTrailing: ToolbarItemPlacement {
        #if os(iOS)
        .topBarTrailing
        #else
        .automatic
        #endif
    }

    static var buddiesLeading: ToolbarItemPlacement {
        #if os(iOS)
        .topBarLeading
        #else
        .navigation
        #endif
    }
}

// MARK: - Safe Hairline Divider

/// Horizontal rule safe inside `.overlay(alignment: .bottom)` on iOS 26.
/// Fix-guard: SwiftUI's `Divider()` inside `.overlay` inherits the enclosing horizontal axis
/// on iOS 26 and draws vertically through the row center.
struct HairlineDivider: View {
    @Environment(\.buddiesTheme) private var theme
    var color: Color? = nil
    var thickness: CGFloat = 0.5

    var body: some View {
        Rectangle()
            .fill(color ?? theme.borderSubtle)
            .frame(height: thickness)
    }
}

// MARK: - Compact Status Pill

/// Reusable compact status pill (capsule or rounded-rect) used across post headers,
/// conversation badges, task chips, and workspace tiles.
struct StatusPill: View {
    enum ShapeStyle {
        case capsule
        case rounded(CGFloat)
    }

    let text: String
    let tint: Color
    var background: Color? = nil
    var borderOpacity: Double = 0
    var monospaced: Bool = false
    var shape: ShapeStyle = .capsule

    var body: some View {
        let bg = background ?? tint.opacity(0.14)
        let label = Text(text)
            .font(
                monospaced
                    ? .system(size: 10, weight: .semibold, design: .monospaced)
                    : .system(size: 10.5, weight: .semibold)
            )
            .foregroundStyle(tint)
            .padding(.horizontal, 6.5)
            .padding(.vertical, 2)

        switch shape {
        case .capsule:
            label
                .background(bg, in: Capsule())
                .overlay {
                    if borderOpacity > 0 {
                        Capsule().strokeBorder(tint.opacity(borderOpacity), lineWidth: 1)
                    }
                }
        case .rounded(let radius):
            let rect = RoundedRectangle(cornerRadius: radius, style: .continuous)
            label
                .background(bg, in: rect)
                .overlay {
                    if borderOpacity > 0 {
                        rect.strokeBorder(tint.opacity(borderOpacity), lineWidth: 1)
                    }
                }
        }
    }
}

// MARK: - Animated Typing Dots (Matches desktop ui-typing-dots)

/// Three pulsing dots matching `client/src/ui/TypingDots.tsx` and `.ui-typing-dots`
/// (`1.2s` ease-in-out cycle, `0 / 0.15 / 0.30s` phase offsets, respects Reduce Motion).
struct TypingDotsView: View {
    enum Size {
        case sm
        case md
        case lg

        var dotDiameter: CGFloat {
            switch self {
            case .sm: 4.5
            case .md: 6
            case .lg: 8
            }
        }

        var gap: CGFloat {
            switch self {
            case .sm: 3.5
            case .md: 5
            case .lg: 6
            }
        }
    }

    @Environment(\.buddiesTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let size: Size
    let tint: Color?

    init(size: Size = .sm, tint: Color? = nil) {
        self.size = size
        self.tint = tint
    }

    private var resolvedColor: Color {
        tint ?? theme.primary
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: reduceMotion)) { context in
            let now = context.date.timeIntervalSinceReferenceDate
            HStack(spacing: size.gap) {
                ForEach(0..<3, id: \.self) { index in
                    let state = dotState(time: now, index: index)
                    Circle()
                        .fill(resolvedColor)
                        .frame(width: size.dotDiameter, height: size.dotDiameter)
                        .opacity(state.opacity)
                        .scaleEffect(state.scale)
                }
            }
        }
        .accessibilityHidden(true)
    }

    private func dotState(time: TimeInterval, index: Int) -> (opacity: Double, scale: CGFloat) {
        if reduceMotion {
            return (0.6, 1.0)
        }
        let period = 1.2
        let delay = Double(index) * 0.15
        let phase = (time - delay).truncatingRemainder(dividingBy: period)
        let normalized = (phase < 0 ? phase + period : phase) / period

        let pulse: Double
        if normalized < 0.3 {
            pulse = smoothStep(normalized / 0.3)
        } else if normalized < 0.6 {
            pulse = 1.0 - smoothStep((normalized - 0.3) / 0.3)
        } else {
            pulse = 0.0
        }

        return (0.25 + 0.75 * pulse, CGFloat(0.8 + 0.2 * pulse))
    }

    private func smoothStep(_ t: Double) -> Double {
        let clamped = min(max(t, 0.0), 1.0)
        return clamped * clamped * (3.0 - 2.0 * clamped)
    }
}

// MARK: - Feed Chrome Primitives

/// Shared "Load older ..." pagination pill for channel feeds, threads, and task discussions.
struct LoadOlderButton: View {
    @Environment(\.buddiesTheme) private var theme

    let title: String
    let isLoading: Bool
    let action: () -> Void

    var body: some View {
        HStack {
            Spacer()
            Button(action: action) {
                HStack(spacing: 6) {
                    if isLoading {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "arrow.up.circle")
                            .font(.caption.weight(.semibold))
                    }
                    Text(isLoading ? "Loading…" : title)
                        .font(.caption.weight(.semibold))
                }
                .foregroundStyle(theme.primary)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .frame(minHeight: 36)
                .background(theme.primarySoft, in: Capsule())
                .overlay {
                    Capsule().strokeBorder(theme.borderSubtle, lineWidth: 1)
                }
            }
            .buttonStyle(.plain)
            .disabled(isLoading)
            Spacer()
        }
        .padding(.vertical, BuddiesTheme.Spacing.sm)
    }
}

// Pattern: one-definition (docs/patterns.md#one-definition)
// Every streamed token used to drag DMs away from older messages. Only scrolling
// changes follow mode. Growing Markdown, images and the composer resize around it.
enum FeedAnchor: Hashable { case bottom }

struct FeedScroll<Last: Equatable>: ViewModifier {
    @Environment(\.buddiesTheme) private var theme
    let proxy: ScrollViewProxy
    let latest: Last?
    let isOwner: Bool
    var countArrivals = false
    var linkedPostId: String? = nil

    @State private var following = true
    @State private var dragging = false
    @State private var unread = 0

    func body(content: Content) -> some View {
        content
            .defaultScrollAnchor(latest == nil || linkedPostId != nil ? nil : .bottom, for: .initialOffset)
            // A size-change anchor and a second scrollTo can overshoot by the height
            // of a restored draft. Follow one bottom position, including keyboard
            // insets, only when its height changes (chat upload failure gallery).
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                geometry.contentSize.height + geometry.contentInsets.bottom - geometry.containerSize.height
            } action: { _, bottom in
                guard following, !dragging, latest != nil, bottom > 0 else { return }
                proxy.scrollTo(FeedAnchor.bottom, anchor: .bottom)
            }
            .onScrollPhaseChange { old, phase, context in
                switch phase {
                case .interacting, .decelerating:
                    dragging = true
                case .idle:
                    guard dragging || old == .animating else { return }
                    dragging = false
                    let geo = context.geometry
                    let distance = geo.contentSize.height + geo.contentInsets.bottom - geo.contentOffset.y - geo.containerSize.height
                    following = distance < 120
                    if following { unread = 0 }
                case .tracking, .animating:
                    break
                }
            }
            // The linked post and newest row can arrive in the same refresh.
            // Only one scroll should win, or the feed reads past the link.
            .onChange(of: linkedPostId) { _, target in
                guard let target else { return }
                following = false
                withAnimation(.easeOut(duration: 0.22)) {
                    proxy.scrollTo(target, anchor: .center)
                }
            }
            .onChange(of: latest) { previous, current in
                guard current != nil, previous != nil || linkedPostId == nil else { return }
                if !dragging && (following || isOwner) {
                    jump(animated: previous != nil)
                } else if countArrivals {
                    unread += 1
                }
            }
            .overlay(alignment: .bottom) {
                if !following && !dragging {
                    Button {
                        Haptics.impact(.light)
                        jump(animated: true)
                    } label: {
                        Label(jumpLabel, systemImage: "arrow.down")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(theme.textOnAccent)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(theme.primary, in: Capsule())
                            .shadow(color: Color.black.opacity(theme.keyShadowOpacity), radius: 8, x: 0, y: 3)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.bottom, BuddiesTheme.Spacing.xs)
                }
            }
    }

    private var jumpLabel: String {
        switch unread {
        case 0: "Jump to latest"
        case 1: "1 new message"
        default: "\(unread) new messages"
        }
    }

    private func jump(animated: Bool) {
        following = true
        unread = 0
        withAnimation(animated ? .easeOut(duration: 0.22) : nil) {
            proxy.scrollTo(FeedAnchor.bottom, anchor: .bottom)
        }
    }
}

/// Shared skeleton placeholder stack while feeds or transcripts hydrate.
struct FeedSkeletonView: View {
    let count: Int
    var showsAvatar: Bool = true

    var body: some View {
        VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.sm) {
            ForEach(0..<count, id: \.self) { idx in
                SkeletonRowView(showsAvatar: showsAvatar, lineCount: idx.isMultiple(of: 2) ? 3 : 2)
                    .padding(.horizontal, BuddiesTheme.Spacing.lg)
            }
        }
        .padding(.vertical, BuddiesTheme.Spacing.md)
    }
}

/// Keep the failure visible alongside a restored draft. At accessibility sizes a full
/// server error exceeded the remaining viewport and left the chat gallery blank.
struct ComposerErrorBanner: View {
    @Environment(\.buddiesTheme) private var theme
    @State private var showingDetails = false
    @Binding var message: String?
    var paneTier: BuddiesPaneTier = .center

    var body: some View {
        if let message {
            HStack(spacing: 4) {
                Button {
                    showingDetails = true
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.circle.fill")
                        Text(message)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: "info.circle")
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .accessibilityHint("Show full error")
                .alert("Message error", isPresented: $showingDetails) {
                    Button("OK", role: .cancel) {}
                } message: {
                    Text(message)
                }

                Button { self.message = nil } label: {
                    Image(systemName: "xmark").frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Dismiss error")
            }
            .buttonStyle(.plain)
            .font(.footnote)
            .foregroundStyle(theme.dangerBright)
            .padding(.leading, BuddiesTheme.Spacing.lg)
            .padding(.trailing, BuddiesTheme.Spacing.xs)
            .padding(.vertical, BuddiesTheme.Spacing.xs)
            .background(theme.paneColor(for: paneTier))
        }
    }
}

// MARK: - Shared Workspace Switcher & Buddy Web Sheets

/// Toolbar workspace switcher menu shared by Home and Channels.
struct WorkspaceSwitcherMenu: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.openDestination) private var openDestination

    let connection: AppConnectionStore
    var onSelect: ((String) -> Void)? = nil
    var onNewWorkspace: (() -> Void)? = nil

    private var activeWorkspace: WorkspaceRoster? {
        connection.selectedWorkspace
    }

    var body: some View {
        Menu {
            if connection.workspaces.isEmpty {
                Text("No workspaces available")
            } else {
                ForEach(connection.workspacesByRecency) { workspace in
                    Button {
                        guard workspace.id != activeWorkspace?.id else { return }
                        Haptics.selection()
                        if let onSelect {
                            onSelect(workspace.id)
                        } else {
                            connection.selectWorkspace(workspace.id)
                        }
                    } label: {
                        HStack {
                            Text(workspace.name)
                            if workspace.id == activeWorkspace?.id {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }

            if activeWorkspace != nil || onNewWorkspace != nil {
                Divider()
            }

            if let workspaceId = activeWorkspace?.id {
                Button {
                    Haptics.selection()
                    openDestination(.workspaceActivity(workspaceId: workspaceId))
                } label: {
                    Label("Workspace activity", systemImage: "waveform.path.ecg")
                }
            }

            if let onNewWorkspace {
                Button {
                    Haptics.selection()
                    onNewWorkspace()
                } label: {
                    Label("New workspace", systemImage: "plus")
                }
            }
        } label: {
            HStack(spacing: 8) {
                WorkspaceEmblemView(name: activeWorkspace?.name ?? "Buddies", size: 24)
                Text(activeWorkspace?.name ?? "Workspace")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(theme.textBright)
                    .lineLimit(1)
                Image(systemName: "arrow.up.arrow.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(theme.textMuted)
            }
        }
        .accessibilityLabel("Switch workspace")
    }
}

enum BuddyWebTab: String, Identifiable {
    case overview
    case memory
    case schedules

    var id: String { rawValue }

    var titleSuffix: String {
        switch self {
        case .overview: "Details"
        case .memory: "Memory"
        case .schedules: "Schedules"
        }
    }

    func path(for buddyId: String) -> String {
        let encoded = buddyId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? buddyId
        switch self {
        case .overview: return "/buddies/\(encoded)"
        case .memory: return "/buddies/\(encoded)/memory"
        case .schedules: return "/buddies/\(encoded)/schedules"
        }
    }
}

struct BuddyWebSheetItem: Identifiable {
    let id = UUID()
    let buddyName: String
    let tab: BuddyWebTab
    let url: URL

    @MainActor
    static func make(buddy: Buddy, tab: BuddyWebTab, connection: AppConnectionStore) -> BuddyWebSheetItem? {
        guard let url = connection.authenticatedWebURL(forPath: tab.path(for: buddy.id)) else {
            return nil
        }
        return BuddyWebSheetItem(buddyName: buddy.name, tab: tab, url: url)
    }
}

extension View {
    func buddyWebSheet(
        item: Binding<BuddyWebSheetItem?>,
        connection: AppConnectionStore
    ) -> some View {
        modifier(BuddyWebSheetModifier(item: item, connection: connection))
    }
}

private struct BuddyWebSheetModifier: ViewModifier {
    @Environment(\.buddiesTheme) private var theme
    @Binding var item: BuddyWebSheetItem?
    let connection: AppConnectionStore

    func body(content: Content) -> some View {
        content.sheet(item: $item) { sheet in
            WebFallbackSheet(
                title: "\(sheet.buddyName) · \(sheet.tab.titleSuffix)",
                url: sheet.url,
                authToken: connection.activeProfile?.token,
                sessionCookie: connection.activeProfile?.cookieHeader
            )
            .environment(\.buddiesTheme, theme)
            .preferredColorScheme(theme.colorScheme)
            .tint(theme.primary)
        }
    }
}

// MARK: - Shared Interaction Button Styles

/// Subtle hover/press background wash for interactive rows (rail rows, channel rows, icon buttons).
struct InteractiveRowButtonStyle: ButtonStyle {
    var cornerRadius: CGFloat = 0
    var horizontalInset: CGFloat = 0
    var hoverColor: Color? = nil
    var pressColor: Color? = nil

    func makeBody(configuration: Configuration) -> some View {
        BodyView(
            configuration: configuration,
            cornerRadius: cornerRadius,
            horizontalInset: horizontalInset,
            hoverColor: hoverColor,
            pressColor: pressColor
        )
    }

    private struct BodyView: View {
        @Environment(\.buddiesTheme) private var theme
        @State private var isHovered = false
        let configuration: ButtonStyle.Configuration
        let cornerRadius: CGFloat
        let horizontalInset: CGFloat
        let hoverColor: Color?
        let pressColor: Color?

        var body: some View {
            let press = pressColor ?? theme.rawTextBright.withAlpha(0.09).color
            let hover = hoverColor ?? theme.rawTextBright.withAlpha(0.05).color
            let fill: Color = configuration.isPressed ? press : (isHovered ? hover : .clear)

            configuration.label
                .background {
                    if cornerRadius > 0 {
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .fill(fill)
                            .padding(.horizontal, horizontalInset)
                    } else {
                        fill
                    }
                }
                .onHover { isHovered = $0 }
                .animation(.easeOut(duration: 0.13), value: configuration.isPressed)
                .animation(.easeOut(duration: 0.13), value: isHovered)
        }
    }
}

/// Crisp micro-scale feedback for compact composer and toolbar buttons.
struct PressScaleButtonStyle: ButtonStyle {
    var scale: CGFloat = 0.94
    var opacity: Double = 0.80

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? scale : 1.0)
            .opacity(configuration.isPressed ? opacity : 1.0)
            .animation(.easeOut(duration: 0.14), value: configuration.isPressed)
    }
}

// MARK: - Shared Post Submission

// Pattern: one-write-path (docs/patterns.md#one-write-path)
/// All post composers take the same snapshot. The outbox owns retries for channels and threads.
public struct PostSubmission {
    var text = ""
    var attachments: [MediaAttachmentUpload] = []
    var mentionPicks: [String: ConversationConfig] = [:]
    var isSending = false

    enum Delivery {
        case direct
        case outbox(kind: Binding<PostKind>, answering: Binding<Post?>)
    }

    @MainActor
    static func send(
        _ draft: Binding<Self>,
        using store: ChannelsStore,
        channelId: String,
        replyToId: String? = nil,
        buddies: [Buddy],
        draftKey: String? = nil,
        errorMessage: Binding<String?>,
        haptics: Bool = false,
        delivery: Delivery = .direct,
        onSent: @escaping @MainActor (Post) async -> Void
    ) {
        let submitted = draft.wrappedValue
        guard !submitted.isSending else { return }
        let prepared: Prepared
        switch prepare(
            rawText: submitted.text, hasAttachments: !submitted.attachments.isEmpty,
            buddies: buddies, mentionPicks: submitted.mentionPicks
        ) {
        case .empty: return
        case let .foreignMention(message):
            errorMessage.wrappedValue = message
            return
        case let .ready(ready): prepared = ready
        }

        errorMessage.wrappedValue = nil
        if haptics { Haptics.impact(.light) }
        switch delivery {
        case let .outbox(kind, answering):
            // Clear only the captured draft when it transfers to the outbox. A later
            // network acknowledgement must leave the next message alone.
            let postKind = kind.wrappedValue
            let answerId = answering.wrappedValue?.id
            draft.wrappedValue.acknowledge(submitted, draftKey: draftKey)
            kind.wrappedValue = .inform
            answering.wrappedValue = nil
            Task {
                let post: Post?
                if let replyToId {
                    post = await store.sendThreadReply(
                        channelId: channelId, rootId: replyToId, body: prepared.body, kind: postKind,
                        answers: answerId, attachments: submitted.attachments, mentionConfigs: prepared.mentionConfigs
                    )
                } else {
                    post = await store.sendChannelMessage(
                        channelId: channelId, body: prepared.body, kind: postKind,
                        answers: answerId, attachments: submitted.attachments, mentionConfigs: prepared.mentionConfigs
                    )
                }
                if let post { await onSent(post) }
            }
        case .direct:
            draft.wrappedValue.isSending = true
            Task {
                defer { draft.wrappedValue.isSending = false }
                do {
                    let post = try await store.sendPost(
                        channelId: channelId, body: prepared.body, replyToId: replyToId,
                        attachments: submitted.attachments, mentionConfigs: prepared.mentionConfigs
                    )
                    draft.wrappedValue.acknowledge(submitted, draftKey: draftKey)
                    if haptics { Haptics.notification(.success) }
                    await onSent(post)
                } catch {
                    errorMessage.wrappedValue = error.localizedDescription
                    if haptics { Haptics.notification(.error) }
                }
            }
        }
    }

    // Four composers erased edits made during uploads. Text and its mention choices
    // form a single draft. A new attachment always has a fresh ID. Guard: draftEditedDuringUpload.
    @MainActor
    mutating func acknowledge(_ submitted: Self, draftKey: String? = nil) {
        let sent = Set(submitted.attachments.map(\.id))
        attachments.removeAll { sent.contains($0.id) }
        guard text == submitted.text, mentionPicks == submitted.mentionPicks else { return }
        text = ""
        mentionPicks = [:]

        // The owner may already have reopened this feed and edited its saved draft.
        guard let draftKey else { return }
        let saved = ComposerDraftStore.shared.load(for: draftKey)
        if saved.text == submitted.text, saved.mentionConfigs.count == submitted.mentionPicks.count,
           saved.mentionConfigs.allSatisfy({ submitted.mentionPicks[$0.buddyId] == $0.config }) {
            ComposerDraftStore.shared.clear(for: draftKey)
        }
    }

    public struct Prepared: Equatable, Sendable {
        public let body: String
        public let mentionConfigs: [OwnerPostMentionConfig]
    }

    public enum PreparationResult: Equatable, Sendable {
        case empty
        case foreignMention(String)
        case ready(Prepared)
    }

    public static func prepare(
        rawText: String,
        hasAttachments: Bool,
        buddies: [Buddy],
        mentionPicks: [String: ConversationConfig]
    ) -> PreparationResult {
        let trimmedRaw = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRaw.isEmpty || hasAttachments else { return .empty }

        let resolution = MentionParser.resolveReferences(in: trimmedRaw, buddies: buddies)
        if let foreign = resolution.foreign.first {
            return .foreignMention(
                "\(foreign) is not a Buddy in this workspace; edit it to mention someone else"
            )
        }
        let body = resolution.body.trimmingCharacters(in: .whitespacesAndNewlines)
        let configs = MentionReplyChoice.mentionConfigs(for: body, picks: mentionPicks)
        return .ready(Prepared(body: body, mentionConfigs: configs))
    }
}

// MARK: - Fullscreen Image Lightbox Sheet (Matches desktop .channel-file-overlay)

struct ImageLightboxItem: Identifiable, Equatable {
    let id = UUID()
    let url: URL
    let alt: String
}

struct ImageLightboxSheet: View {
    let item: ImageLightboxItem

    @Environment(\.dismiss) private var dismiss
    @State private var scale: CGFloat = 1.0
    @State private var lastScale: CGFloat = 1.0
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero

    private var overlayBackdrop: Color {
        Color.black.opacity(0.92)
    }

    var body: some View {
        ZStack {
            overlayBackdrop
                .ignoresSafeArea()
                .onTapGesture {
                    if scale <= 1.02 {
                        dismiss()
                    }
                }

            AsyncImage(url: item.url) { phase in
                switch phase {
                case .empty:
                    ProgressView()
                        .tint(.white.opacity(0.85))
                        .controlSize(.large)
                case .success(let image):
                    image
                        .resizable()
                        .scaledToFit()
                        .overlay {
                            Rectangle()
                                .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
                                .allowsHitTesting(false)
                        }
                        .shadow(color: Color.black.opacity(0.55), radius: 24, x: 0, y: 8)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 64)
                        .scaleEffect(scale)
                        .offset(offset)
                        .gesture(zoomGesture)
                        .simultaneousGesture(panGesture, including: scale > 1.01 ? .all : .none)
                        .onTapGesture(count: 2) {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                                if scale > 1.05 {
                                    resetZoom()
                                } else {
                                    scale = 2.5
                                    lastScale = 2.5
                                }
                            }
                        }
                case .failure:
                    VStack(spacing: BuddiesTheme.Spacing.sm) {
                        Image(systemName: "photo.badge.exclamationmark")
                            .font(.largeTitle)
                            .foregroundStyle(.white.opacity(0.7))
                        Text("Unable to load image")
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.78))
                    }
                @unknown default:
                    EmptyView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .overlay(alignment: .top) {
            HStack {
                ShareLink(item: Self.sanitizedShareURL(item.url)) {
                    lightboxControlIcon("square.and.arrow.up", weight: .semibold)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Share image")

                Spacer(minLength: 0)

                Button {
                    dismiss()
                } label: {
                    lightboxControlIcon("xmark", weight: .bold)
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("Close image")
            }
            .padding(.horizontal, BuddiesTheme.Spacing.lg)
            .padding(.top, BuddiesTheme.Spacing.lg)
        }
        .safeAreaInset(edge: .bottom) {
            let caption = item.alt.trimmingCharacters(in: .whitespacesAndNewlines)
            if !caption.isEmpty {
                Text(caption)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.white.opacity(0.92))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, BuddiesTheme.Spacing.lg)
                    .padding(.vertical, BuddiesTheme.Spacing.sm)
                    .background(.ultraThinMaterial, in: Capsule())
                    .background(Color.black.opacity(0.45), in: Capsule())
                    .overlay {
                        Capsule()
                            .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
                    }
                    .environment(\.colorScheme, .dark)
                    .padding(.horizontal, BuddiesTheme.Spacing.lg)
                    .padding(.bottom, BuddiesTheme.Spacing.md)
            }
        }
        .preferredColorScheme(.dark)
        .presentationBackground(overlayBackdrop)
        #if os(macOS)
        .frame(minWidth: 640, minHeight: 480)
        #endif
    }

    private func lightboxControlIcon(_ systemName: String, weight: Font.Weight) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 14, weight: weight))
            .foregroundStyle(.white.opacity(0.9))
            .frame(width: 36, height: 36)
            .background(.ultraThinMaterial, in: Circle())
            .background(Color.white.opacity(0.08), in: Circle())
            .overlay {
                Circle()
                    .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
            }
            .shadow(color: Color.black.opacity(0.35), radius: 8, x: 0, y: 2)
            .environment(\.colorScheme, .dark)
            .contentShape(Circle())
    }

    private static func sanitizedShareURL(_ url: URL) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url
        }
        if let items = components.queryItems {
            let filtered = items.filter { $0.name.lowercased() != "token" }
            components.queryItems = filtered.isEmpty ? nil : filtered
        }
        return components.url ?? url
    }

    private var zoomGesture: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                let proposed = lastScale * value.magnification
                scale = min(max(proposed, 1.0), 5.0)
            }
            .onEnded { _ in
                lastScale = scale
                if scale <= 1.02 {
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                        resetZoom()
                    }
                }
            }
    }

    private var panGesture: some Gesture {
        DragGesture()
            .onChanged { value in
                offset = CGSize(
                    width: lastOffset.width + value.translation.width,
                    height: lastOffset.height + value.translation.height
                )
            }
            .onEnded { _ in
                lastOffset = offset
            }
    }

    private func resetZoom() {
        scale = 1.0
        lastScale = 1.0
        offset = .zero
        lastOffset = .zero
    }
}
