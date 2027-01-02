import BuddiesCore
import BuddiesVoice
import BuddiesWire
import SwiftUI

// MARK: - Overview / Conversations Tab

struct BuddyOverviewTabView: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.openDestination) private var openDestination

    let store: BuddyDetailStore
    let connection: AppConnectionStore
    let onStartConversation: () -> Void

    private var conversations: [ConversationRow] {
        connection.conversationsStore.rows
            .filter { row in
                guard case .buddy(let id, _, _) = row.kind else { return false }
                return id == store.buddyId
            }
            .sorted { $0.activityAt > $1.activityAt }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.md) {
            HStack {
                Text("Conversations")
                    .font(BuddiesTheme.headlineFont)
                    .foregroundStyle(theme.textBright)
                Spacer()
                Button {
                    onStartConversation()
                } label: {
                    Label("Start conversation", systemImage: "plus.bubble")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(store.isPerformingAction)
            }

            if conversations.isEmpty {
                EmptyStateView(
                    icon: "bubble.left.and.bubble.right",
                    title: "No conversations yet",
                    message: "Start a fresh direct conversation with \(store.buddy?.name ?? "this Buddy").",
                    actionTitle: "Start conversation",
                    action: onStartConversation
                )
            } else {
                ForEach(conversations) { row in
                    Button {
                        openDestination(.conversation(id: row.id))
                    } label: {
                        HStack(spacing: BuddiesTheme.Spacing.sm) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(row.label.isEmpty ? "Direct chat" : row.label)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(theme.textBright)
                                    .lineLimit(1)
                                HStack(spacing: 6) {
                                    Text(row.provider)
                                    Text("·")
                                    Text("\(row.messageCount) msgs")
                                    Text("·")
                                    RelativeTimestampText(epochMillis: row.activityAt, style: .compact)
                                }
                                .font(.caption2)
                                .foregroundStyle(theme.textMuted)
                            }
                            Spacer()
                            if row.run == .running || row.run == .streaming {
                                Text("Live")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(theme.success)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(theme.successSoft, in: Capsule())
                            } else if row.run == .queued {
                                Text("Queued")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(theme.warning)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(theme.warningSoft, in: Capsule())
                            }
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(theme.textMuted)
                        }
                        .padding(BuddiesTheme.Spacing.md)
                        .background(theme.elevSurface1, in: RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous)
                                .strokeBorder(theme.borderSubtle, lineWidth: 1)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}

// MARK: - Work Tab (Open / Finished Tasks + Create / Edit / Pause / Resume)

struct BuddyWorkTabView: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.openDestination) private var openDestination

    let store: BuddyDetailStore
    @State private var showCreateSheet = false
    @State private var showFinished = false
    @State private var editingTask: TaskSummary?

    private var openTasks: [TaskSummary] {
        store.tasks
            .filter { $0.status.isOpen }
            .sorted { ($0.pin, $0.updatedAt) > ($1.pin, $1.updatedAt) }
    }

    private var finishedTasks: [TaskSummary] {
        store.tasks
            .filter { !$0.status.isOpen }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.md) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Work")
                        .font(BuddiesTheme.headlineFont)
                        .foregroundStyle(theme.textBright)
                    Text("\(openTasks.count) open · \(finishedTasks.count) finished")
                        .font(.caption)
                        .foregroundStyle(theme.textMuted)
                }
                Spacer()
                Button {
                    showCreateSheet = true
                } label: {
                    Label("New task", systemImage: "plus")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }

            if openTasks.isEmpty {
                EmptyStateView(
                    icon: "checklist",
                    title: "No open tasks",
                    message: "Create a task to assign work to \(store.buddy?.name ?? "this Buddy").",
                    actionTitle: "Create task",
                    action: { showCreateSheet = true }
                )
            } else {
                ForEach(openTasks) { task in
                    taskRow(task)
                }
            }

            if !finishedTasks.isEmpty {
                DisclosureGroup("Finished (\(finishedTasks.count))", isExpanded: $showFinished) {
                    VStack(spacing: BuddiesTheme.Spacing.sm) {
                        ForEach(finishedTasks) { task in
                            taskRow(task)
                        }
                    }
                    .padding(.top, BuddiesTheme.Spacing.xs)
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(theme.textSecondary)
            }
        }
        .sheet(isPresented: $showCreateSheet) {
            NavigationStack {
                CreateBuddyTaskSheet(store: store)
                    .environment(\.buddiesTheme, theme)
                    .preferredColorScheme(theme.colorScheme)
                    .tint(theme.primary)
            }
        }
        .sheet(item: $editingTask) { task in
            NavigationStack {
                EditBuddyTaskSheet(store: store, task: task)
                    .environment(\.buddiesTheme, theme)
                    .preferredColorScheme(theme.colorScheme)
                    .tint(theme.primary)
            }
        }
    }

    private func taskRow(_ task: TaskSummary) -> some View {
        VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.xs) {
            Button {
                openDestination(.task(id: task.id))
            } label: {
                HStack(alignment: .top, spacing: BuddiesTheme.Spacing.sm) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(task.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(theme.textBright)
                            .multilineTextAlignment(.leading)
                        HStack(spacing: 6) {
                            TaskStatusBadge(status: task.status)
                            if task.paused {
                                Text("Paused")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(theme.warning)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(theme.warningSoft, in: Capsule())
                            }
                            RelativeTimestampText(isoString: task.updatedAt, style: .compact)
                        }
                        if let blocked = task.blockedReason, !blocked.isEmpty {
                            Text("Blocked: \(blocked)")
                                .font(.caption)
                                .foregroundStyle(theme.warning)
                        } else if let next = task.nextAction, !next.isEmpty {
                            Text(next)
                                .font(.caption)
                                .foregroundStyle(theme.textSecondary)
                                .lineLimit(2)
                        }
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(theme.textMuted)
                }
            }
            .buttonStyle(.plain)

            HStack(spacing: BuddiesTheme.Spacing.sm) {
                Button(task.paused ? "Resume" : "Pause") {
                    Task {
                        _ = await store.updateTask(
                            id: task.id,
                            baseRevision: task.revision,
                            paused: !task.paused
                        )
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(store.isPerformingAction)

                Button("Edit") {
                    editingTask = task
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)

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
}

private struct CreateBuddyTaskSheet: View {
    @Environment(\.dismiss) private var dismiss
    let store: BuddyDetailStore
    @State private var title = ""
    @State private var doneCriteria = ""

    var body: some View {
        Form {
            Section("Task") {
                TextField("Title", text: $title)
                TextField("Done criteria", text: $doneCriteria, axis: .vertical)
                    .lineLimit(3...8)
            }
        }
        .navigationTitle("New Task")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Create") {
                    Task {
                        let created = await store.createTask(
                            title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                            doneCriteria: doneCriteria.trimmingCharacters(in: .whitespacesAndNewlines)
                        )
                        if created != nil { dismiss() }
                    }
                }
                .disabled(
                    store.isPerformingAction
                        || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || doneCriteria.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                )
            }
        }
    }
}

private struct EditBuddyTaskSheet: View {
    @Environment(\.dismiss) private var dismiss
    let store: BuddyDetailStore
    let task: TaskSummary
    @State private var title: String
    @State private var status: TaskStatus
    @State private var paused: Bool

    init(store: BuddyDetailStore, task: TaskSummary) {
        self.store = store
        self.task = task
        _title = State(initialValue: task.title)
        _status = State(initialValue: task.status)
        _paused = State(initialValue: task.paused)
    }

    var body: some View {
        Form {
            Section("Details") {
                TextField("Title", text: $title)
                Picker("Status", selection: $status) {
                    ForEach(TaskStatus.allKnown, id: \.self) { candidate in
                        Text(candidate.display.label).tag(candidate)
                    }
                }
                Toggle("Paused", isOn: $paused)
            }
        }
        .navigationTitle("Edit Task")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    Task {
                        let ok = await store.updateTask(
                            id: task.id,
                            baseRevision: task.revision,
                            status: status != task.status ? status : nil,
                            paused: paused != task.paused ? paused : nil,
                            title: title != task.title ? title.trimmingCharacters(in: .whitespacesAndNewlines) : nil
                        )
                        if ok { dismiss() }
                    }
                }
                .disabled(store.isPerformingAction || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }
}

// MARK: - Recent Tasks Tab

struct BuddyRecentTasksTabView: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.openDestination) private var openDestination

    let store: BuddyDetailStore

    private var recentTasks: [TaskSummary] {
        store.tasks
            .filter { $0.parentId == nil && $0.status != .cancelled }
            .sorted { $0.updatedAt > $1.updatedAt }
            .prefix(20)
            .map { $0 }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.sm) {
            Text("Recent tasks")
                .font(BuddiesTheme.headlineFont)
                .foregroundStyle(theme.textBright)

            if recentTasks.isEmpty {
                EmptyStateView(
                    icon: "clock.arrow.circlepath",
                    title: "No tasks yet",
                    message: "Recent top-level tasks will show up here."
                )
            } else {
                ForEach(recentTasks) { task in
                    Button {
                        openDestination(.task(id: task.id))
                    } label: {
                        HStack {
                            Text(task.title)
                                .font(.subheadline)
                                .foregroundStyle(theme.textPrimary)
                                .lineLimit(2)
                            Spacer()
                            TaskStatusBadge(status: task.status)
                        }
                        .padding(BuddiesTheme.Spacing.md)
                        .background(theme.elevSurface1, in: RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous)
                                .strokeBorder(theme.borderSubtle, lineWidth: 1)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}

// MARK: - Messages Tab (DM feed + Waiting on + Ask-for-answer / Answer / Post-as-Buddy)

struct BuddyMessagesTabView: View {
    @Environment(\.buddiesTheme) private var theme

    let store: BuddyDetailStore
    let connection: AppConnectionStore
    let voice: VoiceCoordinator

    @State private var dmDraft = ""
    @State private var dmAsRequest = false
    @State private var dmAttachments: [MediaAttachmentUpload] = []
    @State private var dmMentionPicks: [String: ConversationConfig] = [:]
    @State private var answeringRequest: Post?
    @State private var answerDraft = ""
    @State private var postAsChannelId = ""
    @State private var postAsPurpose = "standup"
    @State private var postAsBody = ""

    private var waitingOnThisBuddy: [Post] {
        guard let inbox = store.inbox else { return [] }
        return inbox.waitingOn.filter { $0.channelId == store.directChannel?.id }
    }

    private var publicChannels: [(id: String, name: String)] {
        guard let inbox = store.inbox else { return [] }
        return inbox.channels.compactMap { row in
            guard case .public(let name, _) = row.channel.kind else { return nil }
            return (id: row.channel.id, name: name)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.md) {
            if store.isLoadingMessages && store.inbox == nil {
                ProgressView("Loading messages…")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, BuddiesTheme.Spacing.lg)
            }

            // Send DM / Ask for an answer (uses the unified NativeComposerBar with voice-to-text)
            VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.sm) {
                HStack {
                    Text("Direct message")
                        .font(BuddiesTheme.headlineFont)
                        .foregroundStyle(theme.textBright)
                    Spacer()
                    Toggle("Ask for an answer", isOn: $dmAsRequest)
                        .font(.caption)
                        .toggleStyle(.switch)
                        .fixedSize()
                }

                NativeComposerBar(
                    text: $dmDraft,
                    mode: .conversation(isRunning: false),
                    voice: voice,
                    attachments: $dmAttachments,
                    isSending: store.isPerformingAction,
                    onSend: {
                        let text = dmDraft
                        let isReq = dmAsRequest
                        Task {
                            let ok = await store.sendDirectMessage(body: text, asRequest: isReq)
                            if ok {
                                dmDraft = ""
                                dmAsRequest = false
                            }
                        }
                    },
                    onAttachmentError: { _ in },
                    mentionPicks: $dmMentionPicks,
                    isEmbedded: true,
                    allowsAttachments: false
                )
            }
            .padding(BuddiesTheme.Spacing.md)
            .background(theme.elevSurface1, in: RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous))

            // Waiting on section
            if !waitingOnThisBuddy.isEmpty {
                VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.sm) {
                    Text("Waiting on")
                        .font(BuddiesTheme.sectionLabelFont)
                        .textCase(.uppercase)
                        .foregroundStyle(theme.warning)

                    ForEach(waitingOnThisBuddy) { post in
                        postCard(post, allowAnswer: true)
                    }
                }
            }

            // DM feed
            VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.sm) {
                Text("DM feed")
                    .font(BuddiesTheme.sectionLabelFont)
                    .textCase(.uppercase)
                    .foregroundStyle(theme.textMuted)

                if store.directPosts.isEmpty {
                    Text("No direct messages yet.")
                        .font(.subheadline)
                        .foregroundStyle(theme.textMuted)
                } else {
                    ForEach(store.directPosts) { post in
                        postCard(post, allowAnswer: post.request == .awaiting)
                    }
                }
            }

            // Post as Buddy form
            if !publicChannels.isEmpty {
                DisclosureGroup("Post to a channel as \(store.buddy?.name ?? "this Buddy")") {
                    VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.sm) {
                        let selectedTarget = postAsChannelId.isEmpty ? (publicChannels.first?.id ?? "") : postAsChannelId
                        Picker("Channel", selection: Binding(
                            get: { selectedTarget },
                            set: { postAsChannelId = $0 }
                        )) {
                            ForEach(publicChannels, id: \.id) { ch in
                                Text("#\(ch.name)").tag(ch.id)
                            }
                        }

                        TextField("Kind (e.g. standup, handoff)", text: $postAsPurpose)
                            .textFieldStyle(.roundedBorder)

                        TextEditor(text: $postAsBody)
                            .font(.subheadline)
                            .frame(minHeight: 72)
                            .padding(4)
                            .background(theme.elevSurface2, in: RoundedRectangle(cornerRadius: BuddiesTheme.Radius.sm, style: .continuous))

                        Button("Post as Buddy") {
                            let target = selectedTarget
                            let purpose = postAsPurpose
                            let text = postAsBody
                            Task {
                                let ok = await store.postAsBuddy(channelId: target, purpose: purpose, body: text)
                                if ok { postAsBody = "" }
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(
                            store.isPerformingAction
                                || postAsBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                || postAsPurpose.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        )
                    }
                    .padding(.top, BuddiesTheme.Spacing.xs)
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(theme.textSecondary)
                .padding(BuddiesTheme.Spacing.md)
                .background(theme.elevSurface1, in: RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous))
            }
        }
        .task {
            if let wsId = store.buddy?.workspaceId {
                await store.loadMessages(workspaceId: wsId)
            }
        }
        .sheet(item: $answeringRequest) { request in
            NavigationStack {
                Form {
                    Section("Request") {
                        Text(request.body)
                            .font(.subheadline)
                    }
                    Section("Your answer") {
                        TextEditor(text: $answerDraft)
                            .frame(minHeight: 120)
                    }
                }
                .navigationTitle("Answer Request")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { answeringRequest = nil }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Send Answer") {
                            Task {
                                let ok = await store.answerRequest(
                                    channelId: request.channelId,
                                    requestId: request.id,
                                    body: answerDraft
                                )
                                if ok {
                                    answerDraft = ""
                                    answeringRequest = nil
                                }
                            }
                        }
                        .disabled(store.isPerformingAction || answerDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                .environment(\.buddiesTheme, theme)
                .preferredColorScheme(theme.colorScheme)
                .tint(theme.primary)
            }
        }
    }

    private func postCard(_ post: Post, allowAnswer: Bool) -> some View {
        let authorLabel: String = switch post.author {
        case .owner: "You"
        case .buddy(let id): connection.buddy(for: id)?.name ?? "Buddy"
        case .system: "System"
        case .unknown(let raw): raw.capitalized
        }
        let reqLabel: String? = switch post.request {
        case .none: nil
        case .awaiting: "Awaiting an answer"
        case .answered: "Answered"
        case .cancelled: "Cancelled"
        case .failed: "Failed"
        case .unknown(let raw): raw.capitalized
        }

        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(authorLabel)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(theme.textBright)
                if let reqLabel {
                    Text(reqLabel)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(post.request == .awaiting ? theme.warning : theme.textMuted)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(theme.elevSurface2, in: Capsule())
                }
                Spacer()
                RelativeTimestampText(isoString: post.createdAt, style: .compact)
            }

            MarkdownContentView(post.body, collapsible: true)

            if allowAnswer {
                Button("Answer request") {
                    answerDraft = ""
                    answeringRequest = post
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.mini)
            }
        }
        .padding(BuddiesTheme.Spacing.md)
        .background(theme.elevSurface1, in: RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous)
                .strokeBorder(theme.borderSubtle, lineWidth: 1)
        }
    }
}

// MARK: - Runs Tab

struct BuddyRunsTabView: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.openDestination) private var openDestination

    let store: BuddyDetailStore

    var body: some View {
        VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.sm) {
            HStack {
                Text("Runs")
                    .font(BuddiesTheme.headlineFont)
                    .foregroundStyle(theme.textBright)
                Spacer()
                Button {
                    Task { await store.refreshRuns() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            if store.runs.isEmpty {
                EmptyStateView(
                    icon: "bolt.horizontal",
                    title: "No runs yet",
                    message: "Executed turns and background runs will appear here."
                )
            } else {
                ForEach(store.runs) { run in
                    runRow(run)
                }
            }
        }
    }

    private func runRow(_ run: BuddyRunRecord) -> some View {
        let tint: Color = switch run.status {
        case .running: theme.success
        case .queued, .cancelRequested: theme.warning
        case .failed: theme.danger
        case .complete: theme.primary
        case .cancelled, .unknown: theme.textMuted
        }

        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(run.displayTitle)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(theme.textBright)
                    HStack(spacing: 6) {
                        Text(run.status.displayLabel)
                            .foregroundStyle(tint)
                            .fontWeight(.semibold)
                        if let model = run.model, !model.isEmpty {
                            Text("· \(model)")
                                .foregroundStyle(theme.textMuted)
                        }
                        if !run.sortTimestamp.isEmpty {
                            Text("·")
                                .foregroundStyle(theme.textMuted)
                            RelativeTimestampText(isoString: run.sortTimestamp, style: .compact)
                        }
                    }
                    .font(.caption2)
                }
                Spacer()
            }

            if let error = run.error, !error.isEmpty {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(theme.danger)
            }

            HStack(spacing: BuddiesTheme.Spacing.sm) {
                if let convId = run.conversationId, !convId.isEmpty {
                    Button {
                        openDestination(.conversation(id: convId))
                    } label: {
                        Label("Open", systemImage: "arrow.up.right.square")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
                if run.isCancellable {
                    Button("Cancel", role: .destructive) {
                        Task { _ = await store.cancelRun(id: run.id) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(store.isPerformingAction)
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
}

// MARK: - Schedules Tab

struct BuddySchedulesTabView: View {
    @Environment(\.buddiesTheme) private var theme

    let store: BuddyDetailStore
    @State private var showCreate = false
    @State private var editingSchedule: BuddyScheduleRecord?

    var body: some View {
        VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.md) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Schedules")
                        .font(BuddiesTheme.headlineFont)
                        .foregroundStyle(theme.textBright)
                    let enabledCount = store.schedules.filter(\.enabled).count
                    Text("\(enabledCount) enabled · \(store.schedules.count) total")
                        .font(.caption)
                        .foregroundStyle(theme.textMuted)
                }
                Spacer()
                Button {
                    showCreate = true
                } label: {
                    Label("New", systemImage: "plus")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }

            if store.schedules.isEmpty {
                EmptyStateView(
                    icon: "calendar.badge.clock",
                    title: "No schedules yet",
                    message: "Set up recurring check-ins or automated tasks for this Buddy.",
                    actionTitle: "Create schedule",
                    action: { showCreate = true }
                )
            } else {
                ForEach(store.schedules) { sched in
                    scheduleCard(sched)
                }
            }
        }
        .sheet(isPresented: $showCreate) {
            NavigationStack {
                BuddyScheduleFormSheet(store: store, existing: nil)
                    .environment(\.buddiesTheme, theme)
                    .preferredColorScheme(theme.colorScheme)
                    .tint(theme.primary)
            }
        }
        .sheet(item: $editingSchedule) { sched in
            NavigationStack {
                BuddyScheduleFormSheet(store: store, existing: sched)
                    .environment(\.buddiesTheme, theme)
                    .preferredColorScheme(theme.colorScheme)
                    .tint(theme.primary)
            }
        }
    }

    private func scheduleCard(_ schedule: BuddyScheduleRecord) -> some View {
        VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.xs) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(schedule.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(theme.textBright)
                    Text("\(schedule.cron) · \(schedule.timezone)")
                        .font(.caption.monospaced())
                        .foregroundStyle(theme.textSecondary)
                }
                Spacer()
                Text(schedule.enabled ? "Enabled" : "Disabled")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(schedule.enabled ? theme.success : theme.textMuted)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background((schedule.enabled ? theme.success : theme.textMuted).opacity(0.15), in: Capsule())
            }

            Text(schedule.prompt)
                .font(.caption)
                .foregroundStyle(theme.textSecondary)
                .lineLimit(3)

            HStack(spacing: 8) {
                if let last = schedule.lastRunAt {
                    Text("Last run:")
                        .font(.caption2)
                        .foregroundStyle(theme.textMuted)
                    RelativeTimestampText(isoString: last, style: .relative)
                }
                if let next = schedule.nextRunAt {
                    Text("Next:")
                        .font(.caption2)
                        .foregroundStyle(theme.textMuted)
                    RelativeTimestampText(isoString: next, style: .compact)
                }
            }

            HStack(spacing: BuddiesTheme.Spacing.sm) {
                Button {
                    Task { _ = await store.runScheduleNow(scheduleId: schedule.id) }
                } label: {
                    Label("Run now", systemImage: "play.fill")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.mini)
                .disabled(store.isPerformingAction)

                Button("Edit") {
                    editingSchedule = schedule
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)

                if schedule.enabled {
                    Button("Disable", role: .destructive) {
                        Task { _ = await store.disableSchedule(schedule) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(store.isPerformingAction)
                }
                Spacer()
            }
            .padding(.top, 2)
        }
        .padding(BuddiesTheme.Spacing.md)
        .background(theme.elevSurface1, in: RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous)
                .strokeBorder(theme.borderSubtle, lineWidth: 1)
        }
    }
}

private struct BuddyScheduleFormSheet: View {
    @Environment(\.dismiss) private var dismiss
    let store: BuddyDetailStore
    let existing: BuddyScheduleRecord?

    @State private var name: String
    @State private var cron: String
    @State private var timezone: String
    @State private var prompt: String
    @State private var enabled: Bool

    init(store: BuddyDetailStore, existing: BuddyScheduleRecord?) {
        self.store = store
        self.existing = existing
        _name = State(initialValue: existing?.name ?? "")
        _cron = State(initialValue: existing?.cron ?? "0 9 * * 1-5")
        _timezone = State(initialValue: existing?.timezone ?? TimeZone.current.identifier)
        _prompt = State(initialValue: existing?.prompt ?? "")
        _enabled = State(initialValue: existing?.enabled ?? true)
    }

    var body: some View {
        Form {
            Section("Schedule") {
                TextField("Name", text: $name)
                TextField("Cron expression", text: $cron)
                    .font(.body.monospaced())
                TextField("Timezone", text: $timezone)
                Toggle("Enabled", isOn: $enabled)
            }
            Section("Prompt") {
                TextEditor(text: $prompt)
                    .frame(minHeight: 120)
            }
        }
        .navigationTitle(existing == nil ? "New Schedule" : "Edit Schedule")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(existing == nil ? "Create" : "Save") {
                    let input = BuddyScheduleInput(
                        taskId: existing?.taskId,
                        name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                        cron: cron.trimmingCharacters(in: .whitespacesAndNewlines),
                        timezone: timezone.trimmingCharacters(in: .whitespacesAndNewlines),
                        prompt: prompt.trimmingCharacters(in: .whitespacesAndNewlines),
                        enabled: enabled
                    )
                    Task {
                        let ok: Bool
                        if let existing {
                            ok = await store.updateSchedule(scheduleId: existing.id, input: input)
                        } else {
                            ok = await store.createSchedule(input: input)
                        }
                        if ok { dismiss() }
                    }
                }
                .disabled(
                    store.isPerformingAction
                        || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || cron.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || timezone.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                )
            }
        }
    }
}

// MARK: - Settings Tab (Profile Edit + Archive Confirmation)

struct BuddySettingsTabView: View {
    @Environment(\.buddiesTheme) private var theme

    let store: BuddyDetailStore
    let connection: AppConnectionStore
    let onArchived: () -> Void

    @State private var name = ""
    @State private var role = ""
    @State private var managerId = ""
    @State private var provider = ""
    @State private var model = ""
    @State private var modelExact = false
    @State private var reasoningEffort = ""
    @State private var maxActiveRuns = 1
    @State private var loadedForId: String?
    @State private var showArchiveConfirm = false

    private var candidateManagers: [Buddy] {
        guard let wsId = store.buddy?.workspaceId,
              let ws = connection.workspace(for: wsId) else {
            return []
        }
        return ws.buddies.filter { $0.status == .active && $0.id != store.buddyId }
    }

    private var providers: [CatalogProvider] {
        (connection.providerCatalog?.providers ?? []).filter {
            $0.supportsRequiredMcp || $0.id == provider
        }
    }

    private var selectedProvider: CatalogProvider? {
        connection.providerCatalog?.providers.first { $0.id == provider }
    }

    private var selectedModel: CatalogModel? {
        selectedProvider?.models.first { $0.id == model }
    }

    private var patchRequest: BuddyPatchRequest? {
        guard let original = store.buddy else { return nil }
        return BuddyPatchRequest.diff(
            from: original,
            name: name,
            role: role,
            managerId: managerId,
            provider: provider,
            model: model,
            modelExact: modelExact,
            reasoningEffort: reasoningEffort,
            maxActiveRuns: maxActiveRuns
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.md) {
            if let buddy = store.buddy {
                VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.md) {
                    Text("Profile settings")
                        .font(BuddiesTheme.headlineFont)
                        .foregroundStyle(theme.textBright)

                    labeledField("Name") {
                        TextField("Name", text: $name)
                            .textFieldStyle(.roundedBorder)
                    }

                    labeledField("Role") {
                        TextEditor(text: $role)
                            .font(.subheadline)
                            .frame(minHeight: 72)
                            .padding(4)
                            .background(theme.elevSurface2, in: RoundedRectangle(cornerRadius: BuddiesTheme.Radius.xs, style: .continuous))
                    }

                    labeledField("Reports to") {
                        Picker("Reports to", selection: $managerId) {
                            Text("You (the owner)").tag("")
                            ForEach(candidateManagers) { mgr in
                                Text(mgr.name).tag(mgr.id)
                            }
                        }
                        .pickerStyle(.menu)
                    }

                    labeledField("Provider") {
                        Picker("Provider", selection: $provider) {
                            Text("Server default").tag("")
                            ForEach(providers) { p in
                                Text(p.displayName).tag(p.id)
                            }
                        }
                        .pickerStyle(.menu)
                        .onChange(of: provider) { _, newValue in
                            let nextProv = connection.providerCatalog?.providers.first { $0.id == newValue }
                            let nextModel = nextProv?.models.first { $0.id == nextProv?.defaultModelId }
                            model = nextModel?.id ?? ""
                            reasoningEffort = nextModel?.reasoning?.defaultEffort ?? ""
                        }
                    }

                    labeledField("Model") {
                        Picker("Model", selection: $model) {
                            Text("Provider default").tag("")
                            ForEach(selectedProvider?.models ?? []) { m in
                                Text(m.displayName).tag(m.id)
                            }
                        }
                        .pickerStyle(.menu)
                    }

                    if !model.isEmpty {
                        Toggle("Pin exact model version", isOn: $modelExact)
                            .font(.subheadline)
                    }

                    if let levels = selectedModel?.reasoning?.levels, !levels.isEmpty {
                        labeledField("Reasoning effort") {
                            Picker("Reasoning effort", selection: $reasoningEffort) {
                                Text("Model default").tag("")
                                ForEach(levels, id: \.self) { level in
                                    Text(level).tag(level)
                                }
                            }
                            .pickerStyle(.menu)
                        }
                    }

                    Stepper("Concurrent runs: \(maxActiveRuns)", value: $maxActiveRuns, in: 1...20)
                        .font(.subheadline)

                    Button {
                        guard let req = patchRequest, req.hasChanges else { return }
                        Task {
                            let ok = await store.saveSettings(req)
                            if ok {
                                await connection.refreshOverview()
                            }
                        }
                    } label: {
                        Text(store.isPerformingAction ? "Saving…" : "Save settings")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(store.isPerformingAction || patchRequest?.hasChanges != true)
                }
                .padding(BuddiesTheme.Spacing.md)
                .background(theme.elevSurface1, in: RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous)
                        .strokeBorder(theme.borderSubtle, lineWidth: 1)
                }

                // Danger zone: Archive Buddy
                VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.sm) {
                    Text("Archive Buddy")
                        .font(BuddiesTheme.headlineFont)
                        .foregroundStyle(theme.danger)
                    Text("Archive \(buddy.name): its queued runs are cancelled and it leaves the roster. Its posts, docs and history are kept.")
                        .font(.caption)
                        .foregroundStyle(theme.textSecondary)
                    Button("Archive \(buddy.name)", role: .destructive) {
                        showArchiveConfirm = true
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(theme.danger)
                    .disabled(store.isPerformingAction)
                }
                .padding(BuddiesTheme.Spacing.md)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(theme.dangerSoft, in: RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous))
                .confirmationDialog(
                    "Archive \(buddy.name)?",
                    isPresented: $showArchiveConfirm,
                    titleVisibility: .visible
                ) {
                    Button("Archive \(buddy.name)", role: .destructive) {
                        Task {
                            let ok = await store.archive()
                            if ok {
                                await connection.refreshOverview()
                                onArchived()
                            }
                        }
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Queued runs will be cancelled. Posts, docs, and history remain preserved.")
                }
            }
        }
        .onAppear { syncFields() }
        .onChange(of: store.buddy?.id) { _, _ in syncFields() }
    }

    private func syncFields() {
        guard let buddy = store.buddy, loadedForId != buddy.id else { return }
        loadedForId = buddy.id
        name = buddy.name
        role = buddy.role
        managerId = buddy.managerId ?? ""
        provider = buddy.provider ?? ""
        model = buddy.model ?? ""
        modelExact = buddy.modelExact == true
        reasoningEffort = buddy.reasoningEffort ?? ""
        maxActiveRuns = max(1, buddy.maxActiveRuns)
    }

    private func labeledField<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.caption.weight(.semibold))
                .foregroundStyle(theme.textSecondary)
            content()
        }
    }
}
