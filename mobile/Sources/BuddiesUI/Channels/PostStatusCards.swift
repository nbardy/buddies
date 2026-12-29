import BuddiesWire
import SwiftUI

/// Operational status card matching `client/src/components/buddies/ReplyStatus.tsx` and
/// `HarnessPicker.tsx` (`ReplyRetry`). Shows `"Couldn’t reply"` (or `"Retrying…"` while busy),
/// direct Retry with the thread seat config, and `"Retry with model…"` opening `ModelConfigSheet`.
struct ReplyStatusCard: View {
    @Environment(\.buddiesTheme) private var theme

    let heading: String
    let message: String
    let isPending: Bool
    let isRetryable: Bool
    let canRetryDirectly: Bool
    let canPickModel: Bool
    let onRetry: (() async throws -> Void)?
    let onPickModel: (() -> Void)?

    @State private var localState: LocalActionState = .idle

    private enum LocalActionState: Equatable {
        case idle
        case pending
        case failed(String)
    }

    private var isBusy: Bool {
        isPending || localState == .pending
    }

    private var displayedDetail: String {
        if case let .failed(errorMessage) = localState {
            return errorMessage
        }
        return message
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                if isBusy {
                    TypingDotsView(size: .sm, tint: theme.textMuted)
                }

                Text(isBusy ? "Retrying…" : heading)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(isBusy ? theme.textSecondary : theme.danger)

                Spacer(minLength: 4)

                if !isBusy && isRetryable {
                    if canRetryDirectly, let onRetry {
                        Button {
                            triggerDirectRetry(onRetry)
                        } label: {
                            Text("Retry")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(theme.danger)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 3.5)
                                .background(theme.dangerSoft, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }

                    if canPickModel, let onPickModel {
                        Button {
                            Haptics.impact(.light)
                            onPickModel()
                        } label: {
                            Text("Retry with model…")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(theme.primary)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 3.5)
                                .background(theme.primarySoft, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if !displayedDetail.isEmpty {
                Text(displayedDetail)
                    .font(.system(size: 13))
                    .foregroundStyle(isFailedLocalError ? theme.danger : theme.textSecondary)
                    .textSelection(.enabled)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .buddiesElevation(
            .level1,
            cornerRadius: BuddiesTheme.Radius.md,
            showBorder: true,
            borderColor: isBusy ? theme.borderSubtle : theme.danger.opacity(0.32)
        )
        .accessibilityElement(children: .contain)
    }

    private var isFailedLocalError: Bool {
        if case .failed = localState { return true }
        return false
    }

    private func triggerDirectRetry(_ action: @escaping () async throws -> Void) {
        Haptics.impact(.light)
        localState = .pending
        Task {
            do {
                try await action()
                localState = .idle
                Haptics.notification(.success)
            } catch {
                localState = .failed(error.localizedDescription)
                Haptics.notification(.error)
            }
        }
    }
}

/// Pill button and status sheet for posts that launched background workers
/// (`workerParentRunId` / `workerStatuses`), matching `client/src/components/buddies/WorkersStarted.tsx`.
struct WorkersStartedCard: View {
    @Environment(\.buddiesTheme) private var theme

    let parentRunId: String
    let label: String
    let statuses: [RunStatus]?

    @State private var isPresented = false

    private var summary: PostWorkers.Summary {
        PostWorkers.summary(label: label, statuses: statuses)
    }

    var body: some View {
        Button {
            Haptics.selection()
            isPresented = true
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(theme.aiBright)

                Text(summary.title)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(theme.textBright)
                    .lineLimit(1)

                if let breakdown = summary.breakdown {
                    Text(breakdown)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(theme.textSecondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(theme.textMuted)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .buddiesElevation(.level1, cornerRadius: BuddiesTheme.Radius.md, showBorder: true, borderColor: theme.borderSubtle)
            .contentShape(RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous))
        }
        .buttonStyle(.plain)
        .sheet(isPresented: $isPresented) {
            WorkersStartedDetailSheet(parentRunId: parentRunId, label: label, summary: summary)
        }
    }
}

private struct WorkersStartedDetailSheet: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.dismiss) private var dismiss

    let parentRunId: String
    let label: String
    let summary: PostWorkers.Summary

    var body: some View {
        NavigationStack {
            List {
                Section("Summary") {
                    LabeledContent("Parent run") {
                        Text(parentRunId)
                            .font(BuddiesTheme.monoFont)
                            .textSelection(.enabled)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    if !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(label)
                            .font(.subheadline)
                            .foregroundStyle(theme.textPrimary)
                            .textSelection(.enabled)
                    }
                }
                .listRowBackground(theme.elevSurface1)

                if !summary.counts.isEmpty {
                    Section("Worker statuses") {
                        ForEach(summary.counts, id: \.label) { entry in
                            HStack {
                                Text(entry.label.capitalized)
                                    .foregroundStyle(theme.textPrimary)
                                Spacer()
                                Text("\(entry.count)")
                                    .font(BuddiesTheme.monoFont)
                                    .foregroundStyle(tint(for: entry.status))
                            }
                        }
                    }
                    .listRowBackground(theme.elevSurface1)
                }

                // Live per-worker polling (/api/buddies/runs/{id}/workers) needs a BuddiesHTTPClient
                // method outside this lane; keep the sheet honest with the wire status snapshot.
                Section {
                    Text("Live per-worker details are available in the web app.")
                        .font(.footnote)
                        .foregroundStyle(theme.textMuted)
                }
                .listRowBackground(Color.clear)
            }
            .scrollContentBackground(.hidden)
            .buddiesPane(.raised)
            .navigationTitle(summary.title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .environment(\.buddiesTheme, theme)
        .preferredColorScheme(theme.colorScheme)
        .presentationBackground(theme.paneRaised)
        #if os(macOS)
        .frame(minWidth: 380, minHeight: 280)
        #endif
    }

    private func tint(for status: RunStatus) -> Color {
        switch status {
        case .queued: theme.textSecondary
        case .running: theme.primary
        case .cancelRequested: theme.warning
        case .complete: theme.success
        case .failed: theme.danger
        case .cancelled: theme.textMuted
        case .unknown: theme.textSecondary
        }
    }
}

/// Compact tappable card for `expedition:<id>` entries in `post.evidence` or typed parts.
/// Routes directly to `openDestination(.expedition(id:))`.
struct PostExpeditionEvidenceCard: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.openDestination) private var openDestination

    let expeditionId: String

    var body: some View {
        Button {
            Haptics.selection()
            openDestination(.expedition(id: expeditionId))
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "map.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(theme.primary)
                    .frame(width: 24, height: 24)
                    .background(theme.primarySoft, in: RoundedRectangle(cornerRadius: 6, style: .continuous))

                VStack(alignment: .leading, spacing: 1) {
                    Text("Expedition")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(theme.textBright)
                    Text(expeditionId)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(theme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 4)

                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(theme.textMuted)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .buddiesElevation(
                .level1,
                cornerRadius: BuddiesTheme.Radius.md,
                showBorder: true,
                borderColor: theme.primary.opacity(0.28)
            )
            .contentShape(RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Open expedition \(expeditionId)")
    }
}

/// Expansion affordance shown on clipped preview posts (`post.clippedFrom != nil`).
struct ClippedPostExpansionButton: View {
    @Environment(\.buddiesTheme) private var theme

    let characterCount: Int
    let action: (() -> Void)?

    private var label: String {
        "Show full message (\(characterCount) characters)"
    }

    var body: some View {
        if let action {
            Button {
                Haptics.selection()
                action()
            } label: {
                pillContent
            }
            .buttonStyle(.plain)
            .accessibilityLabel(label)
        } else {
            pillContent
                .opacity(0.75)
        }
    }

    private var pillContent: some View {
        HStack(spacing: 5) {
            Text(label)
                .font(.system(size: 12, weight: .semibold))
            Image(systemName: "arrow.up.left.and.arrow.down.right")
                .font(.system(size: 10, weight: .semibold))
        }
        .foregroundStyle(theme.primary)
        .padding(.horizontal, 11)
        .padding(.vertical, 5)
        .background(theme.primarySoft, in: Capsule(style: .continuous))
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(theme.primary.opacity(0.28), lineWidth: 0.75)
        )
    }
}

/// Compact raw evidence list rendered on posts carrying `evidence` entries
/// (`BuddyMessages.tsx` / `BuddyTaskComments.tsx`). `expedition:<id>` entries render as
/// dedicated tappable `ExpeditionEvidenceCard`s without duplication.
struct PostEvidenceList: View {
    @Environment(\.buddiesTheme) private var theme

    let evidence: [String]

    private var expeditionIds: [String] {
        PostEvidenceParser.expeditionIds(from: evidence)
    }

    private var rawEntries: [String] {
        PostEvidenceParser.nonExpeditionEntries(from: evidence)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(expeditionIds, id: \.self) { id in
                PostExpeditionEvidenceCard(expeditionId: id)
            }

            if !rawEntries.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("EVIDENCE")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .tracking(0.5)
                        .foregroundStyle(theme.textMuted)

                    ForEach(Array(rawEntries.enumerated()), id: \.offset) { _, entry in
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: "link")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(theme.textMuted)
                                .padding(.top, 2)

                            Text(entry)
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(theme.textSecondary)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(theme.elevSurface1.opacity(0.7), in: RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous)
                        .strokeBorder(theme.borderSubtle, lineWidth: 1)
                }
            }
        }
    }
}
