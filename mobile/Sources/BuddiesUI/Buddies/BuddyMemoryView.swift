import BuddiesCore
import BuddiesVoice
import BuddiesWire
import SwiftUI

/// Displays and edits a Buddy's Soul, Working (2k cap), Long-term (4k cap), and shared docs
/// with revision history, Refine memory upkeep, and 3-way HTTP 409 conflict resolution.
public struct BuddyMemoryView: View {
    @Environment(\.buddiesTheme) private var theme
    let store: BuddyDetailStore
    let focusedKind: DocKind?

    @State private var editingDoc: BuddyMemoryDoc?
    @State private var historyDoc: BuddyMemoryDoc?

    public init(store: BuddyDetailStore, focusedKind: DocKind? = nil) {
        self.store = store
        self.focusedKind = focusedKind
    }

    private var visibleKinds: [DocKind] {
        if let focusedKind { return [focusedKind] }
        return [.soul, .working, .longTerm]
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.md) {
            if focusedKind == nil {
                upkeepCard
            }

            if store.isLoadingMemory && store.docsByKind.isEmpty {
                ProgressView("Loading memory…")
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, BuddiesTheme.Spacing.lg)
            } else {
                ForEach(visibleKinds, id: \.wireKey) { kind in
                    let doc = store.docsByKind[kind] ?? .empty(kind: kind)
                    docCard(doc)
                }

                if focusedKind == nil {
                    sharedDocsSection
                }
            }
        }
        .task {
            if let focusedKind {
                await store.loadDoc(kind: focusedKind)
            } else {
                await store.loadMemory()
            }
        }
        .sheet(item: $editingDoc) { doc in
            NavigationStack {
                BuddyDocEditorSheet(store: store, initialDoc: doc)
                    .environment(\.buddiesTheme, theme)
                    .preferredColorScheme(theme.colorScheme)
                    .tint(theme.primary)
            }
        }
        .sheet(item: $historyDoc) { doc in
            NavigationStack {
                BuddyDocHistorySheet(store: store, doc: doc)
                    .environment(\.buddiesTheme, theme)
                    .preferredColorScheme(theme.colorScheme)
                    .tint(theme.primary)
            }
        }
    }

    private var upkeepCard: some View {
        let lastReview = store.memoryReviews?.reviews.first
        let refusedReason = store.memoryReviews?.refineRefused
        let refineDisabled = store.isPerformingAction || (store.memoryReviews != nil && refusedReason != nil)

        return VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.sm) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Memory upkeep")
                        .font(BuddiesTheme.headlineFont)
                        .foregroundStyle(theme.textBright)
                    if let lastReview {
                        Text(lastReview.summaryLine)
                            .font(.caption)
                            .foregroundStyle(theme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text("No memory review yet.")
                            .font(.caption)
                            .foregroundStyle(theme.textMuted)
                    }
                }
                Spacer(minLength: BuddiesTheme.Spacing.sm)
                Button {
                    Task { _ = await store.refineMemory() }
                } label: {
                    Label("Refine memory", systemImage: "sparkles")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(refineDisabled)
            }

            if let refusedReason, !refusedReason.isEmpty {
                Text("Refine unavailable: \(refusedReason)")
                    .font(.caption2)
                    .foregroundStyle(theme.warning)
            }

            if let lastRefine = store.memoryReviews?.reviews.first(where: { $0.mode == "refine" && $0.status == "complete" }) {
                DisclosureGroup("Last refine details") {
                    VStack(alignment: .leading, spacing: 6) {
                        refineBucket("Evicted from working", items: lastRefine.evicted)
                        refineBucket("Promoted to long-term", items: lastRefine.promoted)
                        refineBucket("Discarded", items: lastRefine.discarded)
                    }
                    .padding(.top, 4)
                }
                .font(.caption)
                .foregroundStyle(theme.textSecondary)
            }
        }
        .padding(BuddiesTheme.Spacing.md)
        .background(theme.elevSurface1, in: RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous)
                .strokeBorder(theme.borderSubtle, lineWidth: 1)
        }
    }

    @ViewBuilder
    private func refineBucket(_ title: String, items: [String]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(title) (\(items.count))")
                .font(.caption.weight(.semibold))
                .foregroundStyle(theme.textPrimary)
            if items.isEmpty {
                Text("None")
                    .font(.caption2)
                    .foregroundStyle(theme.textMuted)
            } else {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    Text("• \(item)")
                        .font(.caption2)
                        .foregroundStyle(theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func docCard(_ doc: BuddyMemoryDoc) -> some View {
        let capRatio = doc.maxChars > 0 ? min(1.0, Double(doc.charCount) / Double(doc.maxChars)) : 0
        let countColor: Color = doc.isOverCap ? theme.danger : (capRatio > 0.8 ? theme.warning : theme.textMuted)

        return VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.sm) {
            HStack(alignment: .top, spacing: BuddiesTheme.Spacing.sm) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(doc.title)
                        .font(BuddiesTheme.headlineFont)
                        .foregroundStyle(theme.textBright)
                    Text(doc.kind.hint)
                        .font(.caption)
                        .foregroundStyle(theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: BuddiesTheme.Spacing.sm)
                Text("Rev \(doc.revision)")
                    .font(.caption2.monospaced().weight(.semibold))
                    .foregroundStyle(theme.textSecondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(theme.elevSurface2, in: Capsule())
            }

            // Character counter & capacity bar for capped docs
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("\(doc.charCount.formatted()) / \(doc.maxChars.formatted()) chars")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(countColor)
                    Spacer()
                    if let updatedAt = doc.updatedAt {
                        RelativeTimestampText(isoString: updatedAt, style: .relative)
                    } else {
                        Text("Not written yet")
                            .font(.caption2)
                            .foregroundStyle(theme.textMuted)
                    }
                }
                if doc.kind == .working || doc.kind == .longTerm {
                    ProgressView(value: capRatio)
                        .tint(doc.isOverCap ? theme.danger : (capRatio > 0.8 ? theme.warning : theme.primary))
                }
            }

            Divider()
                .overlay(theme.borderSubtle)

            if doc.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text("Nothing written yet.")
                    .font(.subheadline)
                    .foregroundStyle(theme.textMuted)
                    .padding(.vertical, 4)
            } else {
                MarkdownContentView(doc.content, collapsible: true)
            }

            HStack(spacing: BuddiesTheme.Spacing.sm) {
                Button {
                    editingDoc = doc
                } label: {
                    Label("Edit", systemImage: "pencil")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                if !doc.id.isEmpty {
                    Button {
                        historyDoc = doc
                    } label: {
                        Label("History", systemImage: "clock.arrow.circlepath")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                Spacer()
            }
        }
        .padding(BuddiesTheme.Spacing.md)
        .background(theme.elevSurface1, in: RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous)
                .strokeBorder(theme.borderSubtle, lineWidth: 1)
        }
    }

    private var sharedDocsSection: some View {
        VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.sm) {
            Text("Shared docs")
                .font(BuddiesTheme.sectionLabelFont)
                .textCase(.uppercase)
                .foregroundStyle(theme.textMuted)
                .padding(.top, BuddiesTheme.Spacing.xs)

            if store.sharedDocs.isEmpty {
                Text("No shared docs linked to this Buddy yet.")
                    .font(.subheadline)
                    .foregroundStyle(theme.textMuted)
                    .padding(BuddiesTheme.Spacing.md)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(theme.elevSurface1, in: RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous))
            } else {
                ForEach(store.sharedDocs) { doc in
                    docCard(doc)
                }
            }
        }
    }
}

// MARK: - Edit Sheet + 3-Way 409 Conflict Resolver

private struct BuddyDocEditorSheet: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.dismiss) private var dismiss

    let store: BuddyDetailStore
    let initialDoc: BuddyMemoryDoc

    @State private var draftContent: String
    @State private var baseContent: String
    @State private var baseRevision: Int
    @State private var reason: String = ""
    @State private var localNotice: String?

    init(store: BuddyDetailStore, initialDoc: BuddyMemoryDoc) {
        self.store = store
        self.initialDoc = initialDoc
        _draftContent = State(initialValue: initialDoc.content)
        _baseContent = State(initialValue: initialDoc.content)
        _baseRevision = State(initialValue: initialDoc.revision)
    }

    private var charCount: Int { draftContent.count }
    private var maxChars: Int { initialDoc.maxChars }
    private var isOverCap: Bool { charCount > maxChars }

    var body: some View {
        Group {
            if let conflict = store.activeConflict {
                BuddyDocConflictResolverView(
                    docTitle: initialDoc.title,
                    maxChars: maxChars,
                    conflict: conflict,
                    onKeepMine: {
                        // Rebase my exact draft onto the server revision and let the user save again.
                        baseRevision = conflict.serverRevision ?? baseRevision
                        baseContent = conflict.serverContent ?? baseContent
                        store.clearConflict()
                        localNotice = "Draft rebased to revision \(baseRevision). Tap Save to keep your version."
                    },
                    onAcceptServer: {
                        let serverText = conflict.serverContent ?? ""
                        draftContent = serverText
                        baseContent = serverText
                        baseRevision = conflict.serverRevision ?? baseRevision
                        store.clearConflict()
                        localNotice = "Loaded server revision \(baseRevision)."
                    },
                    onContinueMerged: { merged in
                        draftContent = merged
                        baseContent = conflict.serverContent ?? baseContent
                        baseRevision = conflict.serverRevision ?? baseRevision
                        store.clearConflict()
                        localNotice = "Merged draft ready at revision \(baseRevision). Review and tap Save."
                    },
                    onBack: {
                        store.clearConflict()
                        localNotice = "Your original draft is preserved."
                    }
                )
            } else {
                editorForm
            }
        }
        .navigationTitle("Edit \(initialDoc.title)")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") {
                    store.clearConflict()
                    dismiss()
                }
            }
            if store.activeConflict == nil {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        Task {
                            let ok = await store.saveDoc(
                                doc: initialDoc,
                                newContent: draftContent,
                                baseRevision: baseRevision,
                                baseContent: baseContent,
                                reason: reason
                            )
                            if ok {
                                dismiss()
                            }
                        }
                    }
                    .disabled(store.isPerformingAction || isOverCap)
                }
            }
        }
        .onDisappear {
            store.clearConflict()
        }
    }

    private var editorForm: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.md) {
                Text(initialDoc.kind.hint)
                    .font(.caption)
                    .foregroundStyle(theme.textSecondary)

                if let localNotice {
                    Text(localNotice)
                        .font(.caption)
                        .foregroundStyle(theme.primary)
                        .padding(BuddiesTheme.Spacing.sm)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(theme.primarySoft, in: RoundedRectangle(cornerRadius: BuddiesTheme.Radius.sm, style: .continuous))
                }

                if let err = store.errorMessage {
                    InlineErrorCard(message: err)
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Content (rev \(baseRevision))")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(theme.textSecondary)
                        Spacer()
                        Text("\(charCount.formatted()) / \(maxChars.formatted())")
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(isOverCap ? theme.danger : theme.textMuted)
                    }

                    TextEditor(text: $draftContent)
                        .font(BuddiesTheme.monoFont)
                        .frame(minHeight: 280)
                        .padding(6)
                        .background(theme.elevSurface1, in: RoundedRectangle(cornerRadius: BuddiesTheme.Radius.sm, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: BuddiesTheme.Radius.sm, style: .continuous)
                                .strokeBorder(isOverCap ? theme.danger : theme.borderDefault, lineWidth: 1)
                        }

                    if isOverCap {
                        Text("Content exceeds the \(maxChars.formatted()) character cap for \(initialDoc.title).")
                            .font(.caption)
                            .foregroundStyle(theme.danger)
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Change reason")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(theme.textSecondary)
                    TextField("Why are you updating this doc?", text: $reason)
                        .textFieldStyle(.roundedBorder)
                }
            }
            .padding(BuddiesTheme.Spacing.md)
        }
        .background(theme.paneCenter)
    }
}

private struct BuddyDocConflictResolverView: View {
    @Environment(\.buddiesTheme) private var theme

    let docTitle: String
    let maxChars: Int
    let conflict: BuddyDocConflict
    let onKeepMine: () -> Void
    let onAcceptServer: () -> Void
    let onContinueMerged: (String) -> Void
    let onBack: () -> Void

    @State private var blocks: [BuddyDocMergeBlock]
    @State private var resolutions: [Int: [String]] = [:]
    @State private var manualText: [Int: String] = [:]

    init(
        docTitle: String,
        maxChars: Int,
        conflict: BuddyDocConflict,
        onKeepMine: @escaping () -> Void,
        onAcceptServer: @escaping () -> Void,
        onContinueMerged: @escaping (String) -> Void,
        onBack: @escaping () -> Void
    ) {
        self.docTitle = docTitle
        self.maxChars = maxChars
        self.conflict = conflict
        self.onKeepMine = onKeepMine
        self.onAcceptServer = onAcceptServer
        self.onContinueMerged = onContinueMerged
        self.onBack = onBack
        _blocks = State(
            initialValue: BuddyDocThreeWayMerge.merge(
                original: conflict.baseContent ?? "",
                mine: conflict.myContent ?? "",
                server: conflict.serverContent ?? ""
            )
        )
    }

    private var conflictBlocks: [(id: Int, original: [String], mine: [String], server: [String])] {
        blocks.compactMap { block in
            if case let .conflict(id, orig, mine, server) = block {
                return (id, orig, mine, server)
            }
            return nil
        }
    }

    private var mergedPreview: String? {
        BuddyDocThreeWayMerge.resolve(blocks: blocks, resolutions: resolutions)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.md) {
                VStack(alignment: .leading, spacing: 6) {
                    Label("Revision conflict (HTTP 409)", systemImage: "exclamationmark.triangle.fill")
                        .font(BuddiesTheme.headlineFont)
                        .foregroundStyle(theme.warning)
                    Text("Your draft started at rev \(conflict.baseRevision ?? 0); saved \(docTitle) is rev \(conflict.serverRevision ?? 0). Your draft is preserved.")
                        .font(.subheadline)
                        .foregroundStyle(theme.textSecondary)
                }
                .padding(BuddiesTheme.Spacing.md)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(theme.warningSoft, in: RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous))

                // Quick 1-tap resolution choices
                HStack(spacing: BuddiesTheme.Spacing.sm) {
                    Button("Keep mine") { onKeepMine() }
                        .buttonStyle(.bordered)
                    Button("Accept server") { onAcceptServer() }
                        .buttonStyle(.bordered)
                    Button("Back") { onBack() }
                        .buttonStyle(.bordered)
                }
                .controlSize(.small)

                if conflictBlocks.isEmpty {
                    Text("All changes merged cleanly with zero overlapping lines.")
                        .font(.caption)
                        .foregroundStyle(theme.success)
                }

                ForEach(Array(conflictBlocks.enumerated()), id: \.element.id) { index, hunk in
                    conflictHunkCard(index: index, hunk: hunk)
                }

                if let mergedPreview {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Combined preview")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(theme.textSecondary)
                            Spacer()
                            Text("\(mergedPreview.count.formatted()) / \(maxChars.formatted()) chars")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(mergedPreview.count > maxChars ? theme.danger : theme.textMuted)
                        }
                        Text(mergedPreview)
                            .font(BuddiesTheme.monoFont)
                            .foregroundStyle(theme.textPrimary)
                            .padding(BuddiesTheme.Spacing.sm)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(theme.elevSurface1, in: RoundedRectangle(cornerRadius: BuddiesTheme.Radius.sm, style: .continuous))

                        Button {
                            onContinueMerged(mergedPreview)
                        } label: {
                            Label("Use merged draft", systemImage: "checkmark.circle.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                } else {
                    Text("Resolve each overlapping change above to generate the merged draft.")
                        .font(.caption)
                        .foregroundStyle(theme.textMuted)
                }
            }
            .padding(BuddiesTheme.Spacing.md)
        }
        .background(theme.paneCenter)
    }

    private func conflictHunkCard(
        index: Int,
        hunk: (id: Int, original: [String], mine: [String], server: [String])
    ) -> some View {
        let mineText = hunk.mine.joined(separator: "\n")
        let serverText = hunk.server.joined(separator: "\n")
        let origText = hunk.original.joined(separator: "\n")
        let binding = Binding<String>(
            get: { manualText[hunk.id] ?? "" },
            set: { newValue in
                manualText[hunk.id] = newValue
                resolutions[hunk.id] = newValue.isEmpty ? [] : newValue.components(separatedBy: "\n")
            }
        )

        return VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.sm) {
            Text("Overlapping change \(index + 1)")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(theme.textBright)

            versionBox(label: "Your edit", text: mineText, tint: theme.primary) {
                resolutions[hunk.id] = hunk.mine
                manualText[hunk.id] = mineText
            }
            versionBox(label: "Server edit", text: serverText, tint: theme.success) {
                resolutions[hunk.id] = hunk.server
                manualText[hunk.id] = serverText
            }

            if !origText.isEmpty {
                DisclosureGroup("Original (rev \(conflict.baseRevision ?? 0))") {
                    Text(origText)
                        .font(BuddiesTheme.monoFont)
                        .foregroundStyle(theme.textMuted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .font(.caption)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Manual merge")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(theme.textSecondary)
                TextEditor(text: binding)
                    .font(BuddiesTheme.monoFont)
                    .frame(minHeight: 72)
                    .padding(4)
                    .background(theme.elevSurface2, in: RoundedRectangle(cornerRadius: BuddiesTheme.Radius.xs, style: .continuous))
            }
        }
        .padding(BuddiesTheme.Spacing.md)
        .background(theme.elevSurface1, in: RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous)
                .strokeBorder(theme.borderDefault, lineWidth: 1)
        }
    }

    private func versionBox(label: String, text: String, tint: Color, onUse: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(label)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(tint)
                Spacer()
                Button("Use") { onUse() }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
            }
            Text(text.isEmpty ? "(Removed)" : text)
                .font(BuddiesTheme.monoFont)
                .foregroundStyle(text.isEmpty ? theme.textMuted : theme.textPrimary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(6)
                .background(theme.elevSurface2, in: RoundedRectangle(cornerRadius: BuddiesTheme.Radius.xs, style: .continuous))
        }
    }
}

// MARK: - Revision History Sheet

private struct BuddyDocHistorySheet: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.dismiss) private var dismiss

    let store: BuddyDetailStore
    let doc: BuddyMemoryDoc

    private var revisions: [BuddyDocRevision] {
        (store.revisionsByDocId[doc.id] ?? []).sorted { $0.revision > $1.revision }
    }

    var body: some View {
        Group {
            if revisions.isEmpty {
                EmptyStateView(
                    icon: "clock.arrow.circlepath",
                    title: "No revisions yet",
                    message: "Saved edits to \(doc.title) will appear here."
                )
            } else {
                List(revisions) { rev in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Revision \(rev.revision)")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(theme.textBright)
                            Spacer()
                            RelativeTimestampText(isoString: rev.createdAt, style: .relative)
                        }
                        Text("\(rev.author) · \(rev.reason)")
                            .font(.caption)
                            .foregroundStyle(theme.textSecondary)
                        DisclosureGroup("Content") {
                            Text(rev.content)
                                .font(BuddiesTheme.monoFont)
                                .foregroundStyle(theme.textPrimary)
                                .textSelection(.enabled)
                                .padding(.top, 4)
                        }
                        .font(.caption)
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .navigationTitle("\(doc.title) History")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { dismiss() }
            }
        }
        .task {
            await store.loadDocRevisions(docId: doc.id)
        }
    }
}
