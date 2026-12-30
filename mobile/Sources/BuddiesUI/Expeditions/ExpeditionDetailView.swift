import BuddiesCore
import BuddiesWire
import SwiftUI

/// Flat-density detail view for a single expedition or proposal:
/// header summary, inline approve/decline banner, inline question answering,
/// pause/resume controls, and a hairline-divided step list.
public struct ExpeditionDetailView: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.openDestination) private var openDestination

    private let expeditionId: String
    private let connection: AppConnectionStore

    @State private var draftAnswers: [String: String] = [:]
    @State private var actionError: String?
    @State private var confirmDecline = false
    @State private var showBuddyPicker = false
    @State private var isOpeningChat = false

    public init(expeditionId: String, connection: AppConnectionStore) {
        self.expeditionId = expeditionId
        self.connection = connection
    }

    private var store: ExpeditionsStore {
        connection.expeditionsStore
    }

    private var detail: ExpeditionView? {
        store.detailById[expeditionId]
    }

    private var fallbackRow: ExpeditionRow? {
        store.allExpeditions.first(where: { $0.id == expeditionId })
    }

    private var isMutating: Bool {
        store.mutatingIds.contains(expeditionId)
    }

    private var displayGoal: String {
        detail?.goal ?? fallbackRow?.goal ?? "Expedition"
    }

    private var displayState: ExpeditionState {
        detail?.displayState ?? fallbackRow?.displayState ?? .unknown
    }

    private var displayStatus: ExpeditionStatus {
        detail?.status ?? fallbackRow?.status ?? .unknown("unknown")
    }

    private var displayBudget: ExpeditionBudget? {
        detail?.budget ?? fallbackRow?.budget
    }

    private var displaySpend: Double {
        detail?.spend ?? fallbackRow?.spend ?? 0
    }

    private var displaySteps: [ExpeditionStep] {
        detail?.steps ?? fallbackRow?.steps ?? []
    }

    private var displayQuestions: [ExpeditionQuestion] {
        detail?.questions ?? fallbackRow?.questions ?? []
    }

    private var displayProposal: ExpeditionProposalInfo? {
        detail?.proposal ?? fallbackRow?.proposal
    }

    private var displayReason: String? {
        detail?.reason ?? fallbackRow?.reason
    }

    private var displayDate: Date? {
        if let updated = detail?.updatedDate { return updated }
        if let updated = fallbackRow?.updatedDate { return updated }
        if let at = detail?.at, at > 0 { return detail?.atDate }
        if let at = fallbackRow?.at, at > 0 { return fallbackRow?.atDate }
        return nil
    }

    private var projectName: String {
        if let row = fallbackRow {
            return ExpeditionsStore.projectLabel(for: row, workspaces: connection.workspaces)
        }
        if let name = detail?.workspaceName, !name.isEmpty {
            return name
        }
        if let wsId = detail?.workspaceId,
           let ws = connection.workspace(for: wsId) {
            return ws.name
        }
        if let repo = detail?.mainRepo ?? detail?.repo, !repo.isEmpty {
            let base = URL(fileURLWithPath: repo).lastPathComponent
            if !base.isEmpty { return base }
        }
        return "Local"
    }

    private var displayChat: ExpeditionChatRef? {
        detail?.chat ?? fallbackRow?.chat
    }

    private var displayManagerId: String {
        detail?.managerId ?? fallbackRow?.managerId ?? ""
    }

    private var displayWorkspaceId: String {
        detail?.workspaceId ?? fallbackRow?.workspaceId ?? "local"
    }

    private var managerName: String? {
        if let name = detail?.managerName ?? fallbackRow?.managerName, !name.isEmpty {
            return name
        }
        guard !displayManagerId.isEmpty else { return nil }
        return connection.buddy(for: displayManagerId)?.name
    }

    private var chatBuddyName: String? {
        if let chat = displayChat {
            if let name = connection.buddy(for: chat.buddyId)?.name, !name.isEmpty {
                return name
            }
            if chat.buddyId == displayManagerId {
                return managerName
            }
            return nil
        }
        return managerName
    }

    private var eligibleChatBuddies: [Buddy] {
        func isEligible(_ buddy: Buddy) -> Bool {
            !buddy.isArchived && !connection.archivedBuddyIds.contains(buddy.id)
        }
        if displayWorkspaceId != "local",
           let workspace = connection.workspace(for: displayWorkspaceId) {
            return workspace.buddies.filter(isEligible)
        }
        let repo = detail?.mainRepo ?? fallbackRow?.mainRepo ?? detail?.repo ?? fallbackRow?.repo
        if let repo, !repo.isEmpty {
            let matched = connection.workspaces
                .filter { ws in
                    guard !ws.rootPath.isEmpty else { return false }
                    let root = ws.rootPath.hasSuffix("/") ? String(ws.rootPath.dropLast()) : ws.rootPath
                    return repo == root || repo.hasPrefix(root + "/")
                }
                .max(by: { $0.rootPath.count < $1.rootPath.count })
            if let matched {
                let active = matched.buddies.filter(isEligible)
                if !active.isEmpty {
                    return active
                }
            }
        }
        return connection.workspaces.flatMap { $0.buddies.filter(isEligible) }
    }

    public var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if detail == nil && fallbackRow == nil && store.loadingDetailIds.contains(expeditionId) {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 48)
                } else if detail == nil && fallbackRow == nil, let error = store.detailErrors[expeditionId] {
                    InlineErrorCard(message: error) {
                        Task { await store.loadDetail(id: expeditionId) }
                    }
                    .padding(16)
                } else {
                    headerSection
                    hairlineDivider

                    chatActionSection
                    hairlineDivider

                    if let actionError {
                        InlineErrorCard(message: actionError, retryTitle: "Dismiss") {
                            self.actionError = nil
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .overlay(alignment: .bottom) { HairlineDivider() }
                    }

                    if displayStatus == .proposed {
                        proposalBanner
                        hairlineDivider
                    }

                    if !displayQuestions.isEmpty && displayStatus != .stopped && displayStatus != .declined {
                        questionsSection
                        hairlineDivider
                    }

                    if let preview = displayProposal?.preview {
                        proposalPreviewSection(preview)
                        hairlineDivider
                    }

                    stepsSection
                }
            }
        }
        .frame(maxWidth: 760)
        .frame(maxWidth: .infinity)
        .buddiesPane(.center)
        .navigationTitle("Expedition")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            if displayStatus == .running || displayStatus == .paused {
                ToolbarItem(placement: .buddiesTrailing) {
                    pauseResumeButton
                }
            }
        }
        .refreshable {
            await store.loadDetail(id: expeditionId)
        }
        .task(id: expeditionId) {
            await store.loadDetail(id: expeditionId)
            while !Task.isCancelled {
                let currentStatus = store.detailById[expeditionId]?.status
                    ?? store.allExpeditions.first(where: { $0.id == expeditionId })?.status
                    ?? .unknown("unknown")
                let interval = ExpeditionsStore.detailPollInterval(for: currentStatus)
                do {
                    try await Task.sleep(for: interval)
                } catch {
                    break
                }
                guard !Task.isCancelled else { break }
                await store.loadDetail(id: expeditionId)
            }
        }
        .sheet(isPresented: $showBuddyPicker) {
            ExpeditionChatBuddyPickerSheet(
                buddies: eligibleChatBuddies,
                workspaceName: displayWorkspaceId == "local" ? nil : projectName,
                isBusy: isOpeningChat
            ) { buddy in
                showBuddyPicker = false
                Task { await openChatAndNavigate(buddyId: buddy.id) }
            }
            .environment(\.buddiesTheme, theme)
            .preferredColorScheme(theme.colorScheme)
            .tint(theme.primary)
        }
        .confirmationDialog(
            "Decline this expedition proposal?",
            isPresented: $confirmDecline,
            titleVisibility: .visible
        ) {
            Button("Decline", role: .destructive) {
                Task { await performDecline() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The proposal will be marked declined and nothing will run.")
        }
    }

    // MARK: - Header

    private var headerSection: some View {
        let state = displayState
        let railColor = ExpeditionStyle.railColor(for: state, theme: theme)
        let statusColor = ExpeditionStyle.textColor(for: state, theme: theme)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(ExpeditionStyle.label(for: state))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(statusColor)

                Text("·")
                    .foregroundStyle(theme.textMuted)

                Text(projectName)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(theme.primaryBright)

                if let managerName {
                    Text("·")
                        .foregroundStyle(theme.textMuted)
                    if !displayManagerId.isEmpty {
                        Button {
                            openDestination(.buddy(id: displayManagerId))
                        } label: {
                            HStack(spacing: 2) {
                                Text(managerName)
                                    .font(.caption.weight(.medium))
                                Image(systemName: "chevron.right")
                                    .font(.caption2.weight(.semibold))
                            }
                            .foregroundStyle(theme.primaryBright)
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("Opens manager Buddy")
                    } else {
                        Text(managerName)
                            .font(.caption)
                            .foregroundStyle(theme.textSecondary)
                    }
                }

                Spacer(minLength: 0)

                if let displayDate {
                    RelativeTimestampText(date: displayDate, style: .compact)
                }
            }

            Text(displayGoal)
                .font(.title3.weight(.semibold))
                .foregroundStyle(theme.textBright)
                .fixedSize(horizontal: false, vertical: true)

            if let budget = displayBudget {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        if let budgetUsd = budget.usd {
                            Text("\(ExpeditionsStore.formatUSD(displaySpend)) spent of \(ExpeditionsStore.formatUSD(budgetUsd))")
                                .font(.footnote.monospacedDigit())
                                .foregroundStyle(theme.textSecondary)
                        } else {
                            Text("\(ExpeditionsStore.formatUSD(displaySpend)) spent")
                                .font(.footnote.monospacedDigit())
                                .foregroundStyle(theme.textSecondary)
                        }
                        Spacer(minLength: 0)
                        Text(String(format: "%.0fh cap", budget.hours))
                            .font(.footnote.monospacedDigit())
                            .foregroundStyle(theme.textMuted)
                    }
                    if let budgetUsd = budget.usd, budgetUsd > 0 {
                        let ratio = min(1.0, max(0.0, displaySpend / budgetUsd))
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Rectangle()
                                    .fill(theme.borderSubtle)
                                    .frame(height: 2)
                                Rectangle()
                                    .fill(ratio >= 0.9 ? theme.danger : railColor)
                                    .frame(width: geo.size.width * ratio, height: 2)
                            }
                        }
                        .frame(height: 2)
                    }
                }
                .padding(.top, 2)
            }

            if let reason = displayReason, !reason.isEmpty {
                Text(reason)
                    .font(.footnote)
                    .foregroundStyle(theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let loadError = store.detailErrors[expeditionId], detail != nil {
                Text("Refresh failed: \(loadError)")
                    .font(.caption)
                    .foregroundStyle(theme.warning)
            }
        }
        .padding(.leading, 15)
        .padding(.trailing, 14)
        .padding(.vertical, 14)
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(railColor)
                .frame(width: 3)
        }
    }

    // MARK: - Expedition Chat

    private var chatActionSection: some View {
        let hasChat = displayChat != nil
        let isCLI = !hasChat && displayManagerId.isEmpty
        let title: String = if hasChat {
            chatBuddyName.map { "Open Chat with \($0)" } ?? "Open Expedition Chat"
        } else if let managerName {
            "Chat with \(managerName)"
        } else {
            "Chat with Expedition"
        }
        let subtitle: String = if hasChat {
            "Open the persistent thread for this expedition."
        } else if isCLI {
            "Started from the CLI — choose a Buddy to discuss this run."
        } else {
            "Ask about progress, failures, or next steps."
        }

        return Button {
            handleOpenChatTap()
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(theme.primary.opacity(0.14))
                        .frame(width: 36, height: 36)
                    if isOpeningChat {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: hasChat ? "bubble.left.and.bubble.right.fill" : "bubble.left.and.text.bubble.right")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(theme.primaryBright)
                    }
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(theme.textBright)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(theme.textSecondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }

                Spacer(minLength: 4)

                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(theme.textMuted)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(theme.elevSurface1.opacity(0.55))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isOpeningChat)
        .accessibilityHint(hasChat ? "Opens expedition chat thread" : "Starts an expedition chat thread")
    }

    // MARK: - Proposal Actions

    private var proposalBanner: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Waiting for your approval")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(theme.queueBright)

            Text("Nothing runs until you approve this plan. Approving starts the exact snapshot shown here.")
                .font(.footnote)
                .foregroundStyle(theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 10) {
                Button {
                    Task { await performApprove() }
                } label: {
                    HStack(spacing: 6) {
                        if isMutating {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Text("Approve & Start")
                            .font(.subheadline.weight(.semibold))
                    }
                    .frame(maxWidth: .infinity, minHeight: 40)
                    .foregroundStyle(theme.textOnAccent)
                    .background(theme.success, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(isMutating || displayProposal == nil)

                Button {
                    confirmDecline = true
                } label: {
                    Text("Decline")
                        .font(.subheadline.weight(.medium))
                        .frame(minWidth: 92, minHeight: 40)
                        .foregroundStyle(theme.danger)
                        .overlay {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(theme.danger.opacity(0.5), lineWidth: 1)
                        }
                }
                .buttonStyle(.plain)
                .disabled(isMutating)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(theme.queue.opacity(0.06))
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(theme.queue)
                .frame(width: 3)
        }
    }

    private func proposalPreviewSection(_ preview: ExpeditionPreview) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionHeader("PLAN PREVIEW")

            if let start = preview.start {
                previewRow(label: "Start", value: "\(start.line) (\(String(start.commit.prefix(7))))")
            }
            if let costUsd = preview.costUsd {
                previewRow(label: "Estimated cost", value: ExpeditionsStore.formatUSD(costUsd))
            }
            if !preview.firstWave.isEmpty {
                ForEach(preview.firstWave) { item in
                    let value = item.usd.map { "\(item.who) · \(ExpeditionsStore.formatUSD($0))" } ?? item.who
                    previewRow(
                        label: item.key,
                        value: value
                    )
                }
            }
        }
    }

    private func previewRow(label: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label)
                .font(.footnote.weight(.medium))
                .foregroundStyle(theme.textSecondary)
                .lineLimit(1)
            Spacer(minLength: 0)
            Text(value)
                .font(.footnote.monospaced())
                .foregroundStyle(theme.textPrimary)
                .lineLimit(1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .overlay(alignment: .bottom) { hairlineDivider }
    }

    // MARK: - Questions

    private var questionsSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionHeader("NEEDS YOUR INPUT (\(displayQuestions.count))")

            ForEach(displayQuestions) { question in
                questionRow(question)
            }
        }
    }

    private func questionRow(_ question: ExpeditionQuestion) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(question.question)
                .font(.callout.weight(.medium))
                .foregroundStyle(theme.textBright)
                .fixedSize(horizontal: false, vertical: true)

            if question.kind == .confirm {
                HStack(spacing: 10) {
                    Button {
                        Task { await performAnswer(key: question.key, value: .confirm(true)) }
                    } label: {
                        Text("Yes")
                            .font(.subheadline.weight(.semibold))
                            .frame(minWidth: 80, minHeight: 36)
                            .foregroundStyle(theme.textOnAccent)
                            .background(theme.queue, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(isMutating)

                    Button {
                        Task { await performAnswer(key: question.key, value: .confirm(false)) }
                    } label: {
                        Text("No")
                            .font(.subheadline.weight(.medium))
                            .frame(minWidth: 80, minHeight: 36)
                            .foregroundStyle(theme.textPrimary)
                            .overlay {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(theme.borderDefault, lineWidth: 1)
                            }
                    }
                    .buttonStyle(.plain)
                    .disabled(isMutating)
                }
            } else {
                let binding = Binding(
                    get: { draftAnswers[question.key] ?? "" },
                    set: { draftAnswers[question.key] = $0 }
                )
                HStack(spacing: 8) {
                    TextField("Your answer…", text: binding, axis: .vertical)
                        .lineLimit(1...4)
                        .font(.subheadline)
                        .foregroundStyle(theme.textPrimary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(theme.elevSurface1, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(theme.borderSubtle, lineWidth: 0.5)
                        }

                    Button {
                        let text = (draftAnswers[question.key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !text.isEmpty else { return }
                        Task {
                            await performAnswer(key: question.key, value: .text(text))
                            draftAnswers[question.key] = ""
                        }
                    } label: {
                        Text("Send")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 14)
                            .frame(minHeight: 36)
                            .foregroundStyle(theme.textOnAccent)
                            .background(theme.queue, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(
                        isMutating
                            || (draftAnswers[question.key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    )
                }
            }
        }
        .padding(.leading, 15)
        .padding(.trailing, 14)
        .padding(.vertical, 12)
        .background(theme.queue.opacity(0.05))
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(theme.queue)
                .frame(width: 3)
        }
        .overlay(alignment: .bottom) { hairlineDivider }
    }

    // MARK: - Steps

    private var stepsSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            let progress = ExpeditionsStore.stepProgress(for: displaySteps)
            let heading = displaySteps.isEmpty
                ? "STEPS"
                : "STEPS (\(progress.completed)/\(progress.total))"
            sectionHeader(heading)

            if displaySteps.isEmpty {
                Text(displayStatus == .proposed ? "Steps appear once the expedition starts." : "No steps recorded yet.")
                    .font(.footnote)
                    .foregroundStyle(theme.textMuted)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 14)
            } else {
                ForEach(displaySteps) { step in
                    ExpeditionStepRow(step: step)
                }
            }
        }
    }

    // MARK: - Toolbar & Helpers

    private var pauseResumeButton: some View {
        Button {
            Task {
                if displayStatus == .paused {
                    await performResume()
                } else {
                    await performPause()
                }
            }
        } label: {
            Text(displayStatus == .paused ? "Resume" : "Pause")
                .font(.subheadline.weight(.medium))
        }
        .disabled(isMutating)
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(BuddiesTheme.sectionLabelFont)
            .foregroundStyle(theme.textMuted)
            .padding(.horizontal, 14)
            .padding(.top, 14)
            .padding(.bottom, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .bottom) { hairlineDivider }
    }

    private var hairlineDivider: some View {
        HairlineDivider()
    }

    // MARK: - Actions

    private func performApprove() async {
        actionError = nil
        do {
            try await store.approve(id: expeditionId, hash: displayProposal?.hash)
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func performDecline() async {
        actionError = nil
        do {
            try await store.decline(id: expeditionId)
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func performAnswer(key: String, value: ExpeditionAnswerValue) async {
        actionError = nil
        do {
            try await store.answer(id: expeditionId, key: key, value: value)
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func performPause() async {
        actionError = nil
        do {
            try await store.pause(id: expeditionId)
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func performResume() async {
        actionError = nil
        do {
            try await store.resume(id: expeditionId)
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func handleOpenChatTap() {
        if let chat = displayChat {
            openDestination(.thread(channelId: chat.channelId, rootId: chat.rootId, linkedPostId: nil))
            return
        }
        if displayManagerId.isEmpty {
            showBuddyPicker = true
            return
        }
        Task { await openChatAndNavigate(buddyId: nil) }
    }

    private func openChatAndNavigate(buddyId: String?) async {
        guard !isOpeningChat else { return }
        actionError = nil
        isOpeningChat = true
        defer { isOpeningChat = false }

        if let chat = await store.openChat(id: expeditionId, buddyId: buddyId) {
            openDestination(.thread(channelId: chat.channelId, rootId: chat.rootId, linkedPostId: nil))
        } else {
            actionError = store.actionError ?? "Couldn't open expedition chat."
        }
    }
}

private struct ExpeditionChatBuddyPickerSheet: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.dismiss) private var dismiss

    let buddies: [Buddy]
    let workspaceName: String?
    let isBusy: Bool
    let onSelect: (Buddy) -> Void

    var body: some View {
        NavigationStack {
            Group {
                if buddies.isEmpty {
                    EmptyStateView(
                        icon: "person.crop.circle.badge.questionmark",
                        title: "No active Buddies",
                        message: workspaceName.map { "Add an active Buddy to \($0) to chat about this expedition." }
                            ?? "Add an active Buddy to chat about this expedition."
                    )
                    .padding()
                } else {
                    List(buddies) { buddy in
                        Button {
                            onSelect(buddy)
                        } label: {
                            HStack(spacing: 12) {
                                AvatarView(buddy: buddy, size: 32)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(buddy.name)
                                        .font(.body.weight(.medium))
                                        .foregroundStyle(theme.textBright)
                                    if !buddy.role.isEmpty {
                                        Text(buddy.role)
                                            .font(.caption)
                                            .foregroundStyle(theme.textSecondary)
                                            .lineLimit(1)
                                    }
                                }
                                Spacer(minLength: 4)
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(theme.textMuted)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(isBusy)
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("Choose a Buddy")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 340, minHeight: 280)
        #endif
    }
}

private struct ExpeditionStepRow: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.openDestination) private var openDestination
    let step: ExpeditionStep

    private var linkedConversationId: String? {
        guard let cid = step.conversationId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !cid.isEmpty else { return nil }
        return cid
    }

    var body: some View {
        if let cid = linkedConversationId {
            Button {
                openDestination(.conversation(id: cid))
            } label: {
                rowContent(isTappable: true)
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens step conversation")
        } else {
            rowContent(isTappable: false)
        }
    }

    private func rowContent(isTappable: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(step.key)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(theme.textPrimary)
                    .lineLimit(1)

                if let attempt = step.attempt, attempt > 1 {
                    Text("#\(attempt)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(theme.warning)
                }

                Spacer(minLength: 4)

                Text(step.state)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(ExpeditionStyle.stepTextColor(for: step.state, theme: theme))

                if isTappable {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(theme.textMuted)
                }
            }

            HStack(spacing: 8) {
                Text(step.who)
                    .font(.caption.monospaced())
                    .foregroundStyle(theme.textSecondary)
                    .lineLimit(1)

                if let commit = step.commit, !commit.isEmpty {
                    Text(String(commit.prefix(7)))
                        .font(.caption.monospaced())
                        .foregroundStyle(theme.textMuted)
                }

                Spacer(minLength: 0)

                if step.cost > 0 {
                    Text(ExpeditionsStore.formatUSD(step.cost))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(theme.textMuted)
                }
            }

            if let why = step.why, !why.isEmpty {
                Text(why)
                    .font(.footnote)
                    .foregroundStyle(theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.leading, 15)
        .padding(.trailing, 14)
        .padding(.vertical, 9)
        .contentShape(Rectangle())
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(ExpeditionStyle.stepRailColor(for: step.state, theme: theme))
                .frame(width: 3)
        }
        .overlay(alignment: .bottom) {
            HairlineDivider()
        }
    }
}
