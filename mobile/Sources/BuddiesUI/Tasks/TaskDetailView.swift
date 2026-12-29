import BuddiesCore
import BuddiesVoice
import BuddiesWire
import SwiftUI

/// Native task detail screen matching `client/src/components/buddies/TaskPage.tsx`:
/// breadcrumb, header, subtasks & segmented progress, next action, blocker, done criteria
/// with inline editing, cross-channel discussion + inline `.thread` composer, and collapsed
/// execution history.
public struct TaskDetailView: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.openDestination) private var openDestination
    @Environment(\.scenePhase) private var scenePhase

    public let taskId: String
    public let connection: AppConnectionStore
    private let injectedVoice: VoiceCoordinator?
    private let injectedStore: TasksStore?

    @State private var ownedVoice = VoiceCoordinator()
    @State private var ownedStore = TasksStore()

    @State private var isEditing = false
    @State private var showFinishedSubtasks = false
    @State private var showAddSubtask = false
    @State private var showExecutionHistory = false

    @State private var replyTo: ReplyTarget?
    @State private var draftText = ""
    @State private var attachments: [MediaAttachmentUpload] = []
    @State private var mentionPicks: [String: ConversationConfig] = [:]
    @State private var isSending = false
    @State private var composerError: String?
    @State private var editingPost: Post?

    @State private var subtaskActionError: String?
    @State private var busySubtaskId: String?
    @State private var runActionError: String?
    @State private var busyRunId: String?

    private struct ReplyTarget: Equatable {
        let rootId: String
        let channelId: String
    }

    public init(
        taskId: String,
        connection: AppConnectionStore,
        voice: VoiceCoordinator? = nil,
        tasksStore: TasksStore? = nil
    ) {
        self.taskId = taskId
        self.connection = connection
        self.injectedVoice = voice
        self.injectedStore = tasksStore
    }

    private var store: TasksStore {
        injectedStore ?? ownedStore
    }

    private var activeVoice: VoiceCoordinator {
        injectedVoice ?? ownedVoice
    }

    private var detail: TaskDetailResponse? {
        store.detail(for: taskId)
    }

    private var detailError: String? {
        store.detailError(for: taskId)
    }

    private var isLoadingDetail: Bool {
        store.isLoadingDetail(taskId)
    }

    private var posts: [Post]? {
        store.posts(for: taskId)
    }

    private var postsError: String? {
        store.postsError(for: taskId)
    }

    private var isLoadingPosts: Bool {
        store.isLoadingPosts(taskId)
    }

    private var hasMorePosts: Bool {
        store.hasMorePosts(for: taskId)
    }

    private var workspaceBuddies: [Buddy] {
        guard let workspaceId = detail?.task.workspaceId else { return [] }
        return ChannelFeedHelpers.activeBuddies(in: workspaceId, connection: connection)
    }

    public var body: some View {
        Group {
            if let detail {
                loadedContent(detail)
            } else if isLoadingDetail {
                loadingView
            } else if let detailError {
                ScrollView {
                    InlineErrorCard(message: detailError) {
                        Task { await refreshAll() }
                    }
                    .padding(BuddiesTheme.Spacing.lg)
                }
                .buddiesPane(.center)
            } else {
                loadingView
            }
        }
        .navigationTitle(detail?.task.title ?? "Task")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task(id: taskId) {
            if injectedStore == nil {
                ownedStore.sync(httpClient: connection.httpClient)
            }
            await refreshAll()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                Task { await refreshAll() }
            }
        }
        .sheet(item: $editingPost) { post in
            ChannelFeedEditPostSheet(post: post) { updatedBody in
                let updated = try await connection.channelsStore.editPost(
                    postId: post.id,
                    channelId: post.channelId,
                    body: updatedBody,
                    baseRevision: post.editRevision ?? 1
                )
                store.replacePost(updated, inTaskId: taskId)
                return updated
            }
        }
    }

    // MARK: - Loading

    private var loadingView: some View {
        VStack(spacing: BuddiesTheme.Spacing.md) {
            ProgressView()
                .tint(theme.primary)
            Text("Loading task…")
                .font(.subheadline)
                .foregroundStyle(theme.textSecondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .buddiesPane(.center)
    }

    // MARK: - Loaded Layout

    private func loadedContent(_ detail: TaskDetailResponse) -> some View {
        let task = detail.task
        let sortedChildren = detail.children.sorted { ($0.position, $0.id) < ($1.position, $1.id) }
        let openChildren = sortedChildren.filter(\.status.isOpen)
        let closedChildren = sortedChildren.filter { !$0.status.isOpen }

        return ScrollView {
            LazyVStack(alignment: .leading, spacing: BuddiesTheme.Spacing.xl) {
                headerSection(task)

                subtasksSection(
                    task: task,
                    allChildren: sortedChildren,
                    openChildren: openChildren,
                    closedChildren: closedChildren
                )

                if let nextAction = task.nextAction?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !nextAction.isEmpty {
                    nextActionSection(nextAction)
                }

                if let blockedReason = task.blockedReason?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !blockedReason.isEmpty {
                    blockerSection(blockedReason)
                }

                doneCriteriaSection(task)

                if let detailError {
                    InlineErrorCard(message: detailError) {
                        Task { await store.loadTaskDetail(taskId: taskId, refresh: true) }
                    }
                }

                discussionSection(detail: detail)

                executionHistorySection(runs: detail.runs)
            }
            .padding(.horizontal, BuddiesTheme.Spacing.lg)
            .padding(.vertical, BuddiesTheme.Spacing.lg)
            .frame(maxWidth: 800, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .buddiesPane(.center)
        .refreshable {
            await refreshAll()
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            composerFooter(detail: detail)
        }
    }

    // MARK: - Header

    private func headerSection(_ task: BuddyTask) -> some View {
        VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.md) {
            if let parentId = task.parentId {
                Button {
                    openDestination(.task(id: parentId))
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.turn.left.up")
                            .font(.caption.weight(.semibold))
                        Text("Project: \(store.knownTitle(for: parentId) ?? parentId)")
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(theme.primaryBright)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(theme.primarySoft, in: Capsule())
                }
                .buttonStyle(.plain)
            }

            Text(task.title)
                .font(BuddiesTheme.titleFont)
                .foregroundStyle(theme.textBright)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: BuddiesTheme.Spacing.sm) {
                TaskStatusBadge(status: task.status)

                Button {
                    openDestination(.buddy(id: task.ownerId))
                } label: {
                    Text(connection.buddy(for: task.ownerId)?.name ?? task.ownerId)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(theme.textSecondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Owner: \(connection.buddy(for: task.ownerId)?.name ?? task.ownerId)")

                if task.paused {
                    Text("Paused")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(theme.warning)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(theme.warningSoft, in: Capsule())
                }
            }
        }
        .accessibilityElement(children: .contain)
    }

    // MARK: - Subtasks

    private func subtasksSection(
        task: BuddyTask,
        allChildren: [BuddyTask],
        openChildren: [BuddyTask],
        closedChildren: [BuddyTask]
    ) -> some View {
        VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.md) {
            sectionDivider

            Text("Subtasks · \(openChildren.count) open")
                .font(BuddiesTheme.headlineFont)
                .foregroundStyle(theme.textEmphasis)

            TaskProgressView(progress: TaskProgress.compute(from: allChildren))

            if let subtaskActionError {
                InlineErrorCard(message: subtaskActionError) {
                    self.subtaskActionError = nil
                }
            }

            if openChildren.isEmpty {
                Text(closedChildren.isEmpty ? "No subtasks yet." : "All subtasks are closed.")
                    .font(.subheadline)
                    .foregroundStyle(theme.textMuted)
            } else {
                VStack(spacing: BuddiesTheme.Spacing.xs) {
                    ForEach(openChildren) { child in
                        subtaskRow(child)
                    }
                }
            }

            if !closedChildren.isEmpty {
                DisclosureGroup(
                    "Completed & cancelled · \(closedChildren.count)",
                    isExpanded: $showFinishedSubtasks
                ) {
                    VStack(spacing: BuddiesTheme.Spacing.xs) {
                        ForEach(closedChildren) { child in
                            subtaskRow(child)
                        }
                    }
                    .padding(.top, BuddiesTheme.Spacing.sm)
                }
                .font(.subheadline.weight(.medium))
                .foregroundStyle(theme.textSecondary)
            }

            DisclosureGroup("Add subtask", isExpanded: $showAddSubtask) {
                NewSubtaskForm(
                    ownerId: task.ownerId,
                    parentId: task.id,
                    store: store,
                    onCreated: {
                        showAddSubtask = false
                        Task { await store.loadTaskDetail(taskId: taskId, refresh: true) }
                    }
                )
                .padding(.top, BuddiesTheme.Spacing.sm)
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(theme.textSecondary)
            .padding(BuddiesTheme.Spacing.md)
            .background(theme.elevSurface1, in: RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous)
                    .strokeBorder(theme.borderSubtle, lineWidth: 1)
            }
        }
    }

    private func subtaskRow(_ child: BuddyTask) -> some View {
        let info = child.status.display
        let isBusy = busySubtaskId == child.id
        return HStack(spacing: BuddiesTheme.Spacing.sm) {
            Button {
                openDestination(.task(id: child.id))
            } label: {
                HStack(spacing: BuddiesTheme.Spacing.sm) {
                    Text(info.glyph)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(toneColor(info.tone))
                        .frame(width: 18)
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(child.title)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(child.status.isOpen ? theme.textPrimary : theme.textMuted)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)

                        if child.paused {
                            Text("Paused")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(theme.warning)
                        }
                    }

                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(child.title), \(info.label)\(child.paused ? ", paused" : "")")

            Button {
                togglePause(child)
            } label: {
                Text(child.paused ? "Resume" : "Pause")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(theme.textSecondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(theme.elevSurface2, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(isBusy)
        }
        .padding(.horizontal, BuddiesTheme.Spacing.md)
        .padding(.vertical, BuddiesTheme.Spacing.sm)
        .background(theme.elevSurface1, in: RoundedRectangle(cornerRadius: BuddiesTheme.Radius.sm, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: BuddiesTheme.Radius.sm, style: .continuous)
                .strokeBorder(theme.borderSubtle, lineWidth: 1)
        }
    }

    // MARK: - Next Action & Blocker

    private func nextActionSection(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.sm) {
            Text("Next action")
                .font(BuddiesTheme.headlineFont)
                .foregroundStyle(theme.textEmphasis)

            ExpandableTaskCopy(text: text)
        }
        .padding(BuddiesTheme.Spacing.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.elevSurface1, in: RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous))
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(theme.primary)
                .frame(width: 3)
                .clipShape(Capsule())
        }
        .overlay {
            RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous)
                .strokeBorder(theme.borderSubtle, lineWidth: 1)
        }
    }

    private func blockerSection(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.sm) {
            sectionDivider

            Text("Blocked by")
                .font(BuddiesTheme.headlineFont)
                .foregroundStyle(theme.warning)

            ExpandableTaskCopy(text: text)
        }
    }

    // MARK: - Done Criteria & Inline Edit

    private func doneCriteriaSection(_ task: BuddyTask) -> some View {
        VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.md) {
            sectionDivider

            HStack {
                Text("Done when")
                    .font(BuddiesTheme.headlineFont)
                    .foregroundStyle(theme.textEmphasis)

                Spacer()

                Button(isEditing ? "Cancel editing" : "Edit task") {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        isEditing.toggle()
                    }
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(theme.primaryBright)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(theme.primarySoft, in: Capsule())
                .buttonStyle(.plain)
            }

            if isEditing {
                TaskEditForm(
                    task: task,
                    store: store,
                    onSaved: {
                        isEditing = false
                    }
                )
                .id(task.revision)
            }

            ExpandableTaskCopy(text: task.doneCriteria)
        }
    }

    // MARK: - Discussion

    private func discussionSection(detail: TaskDetailResponse) -> some View {
        VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.md) {
            sectionDivider

            Text("Discussion")
                .font(BuddiesTheme.headlineFont)
                .foregroundStyle(theme.textEmphasis)

            if let postsError {
                InlineErrorCard(message: postsError) {
                    Task { await store.loadTaskPosts(taskId: taskId, refresh: true) }
                }
            }

            if hasMorePosts {
                Button {
                    Task { await store.loadOlderTaskPosts(taskId: taskId) }
                } label: {
                    HStack(spacing: 6) {
                        if isLoadingPosts {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Text("Load older comments ↑")
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(theme.primaryBright)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(theme.primarySoft, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isLoadingPosts)
            }

            if let posts {
                if posts.isEmpty {
                    Text("No comments yet. @mention a Buddy to bring them into the task.")
                        .font(.subheadline)
                        .foregroundStyle(theme.textMuted)
                        .padding(BuddiesTheme.Spacing.md)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            theme.elevSurface1,
                            in: RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous)
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous)
                                .strokeBorder(theme.borderSubtle, lineWidth: 1)
                        }
                } else {
                    LazyVStack(alignment: .leading, spacing: BuddiesTheme.Spacing.sm) {
                        ForEach(posts) { post in
                            commentRow(post, taskChannelId: detail.channel.id)
                        }
                    }
                }
            } else if postsError == nil {
                HStack(spacing: BuddiesTheme.Spacing.sm) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Loading comments…")
                        .font(.subheadline)
                        .foregroundStyle(theme.textSecondary)
                }
            }
        }
    }

    private func commentRow(_ post: Post, taskChannelId: String) -> some View {
        let authorName = ChannelFeedHelpers.authorName(for: post.author, connection: connection)
        let authorBuddy = post.author.buddyId.flatMap { connection.buddy(for: $0) }
        let isSpeaking = activeVoice.isSpeaking && activeVoice.currentItem?.sourceId == post.id

        return VStack(alignment: .leading, spacing: 2) {
            PostRowView(
                post: post,
                authorName: authorName,
                authorBuddy: authorBuddy,
                isOwner: post.author.isOwner,
                isContinuation: false,
                threadStat: nil,
                isInThread: true,
                resolveMediaURL: { connection.mediaURL(for: $0) },
                isSpeaking: isSpeaking,
                onReply: {
                    replyTo = ReplyTarget(rootId: post.rootId ?? post.id, channelId: post.channelId)
                },
                onOpenThread: nil,
                onReact: { emoji, currentlyActive in
                    Task {
                        await connection.channelsStore.toggleReaction(
                            postId: post.id,
                            channelId: post.channelId,
                            emoji: emoji,
                            currentlyActive: currentlyActive
                        )
                        await store.loadTaskPosts(taskId: taskId, refresh: true)
                    }
                },
                onSpeak: {
                    ChannelFeedHelpers.toggleSpeak(post: post, authorName: authorName, voice: activeVoice)
                },
                onRetry: nil,
                onEdit: post.author.isOwner ? { editingPost = post } : nil
            )

            HStack(spacing: BuddiesTheme.Spacing.sm) {
                Button("Reply in thread") {
                    replyTo = ReplyTarget(rootId: post.rootId ?? post.id, channelId: post.channelId)
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(theme.textSecondary)
                .buttonStyle(.plain)

                if post.channelId != taskChannelId {
                    Text("From channel")
                        .font(.caption2)
                        .foregroundStyle(theme.textMuted)
                }
            }
            .padding(.leading, 48)
            .padding(.bottom, 4)
        }
    }

    // MARK: - Execution History

    private func executionHistorySection(runs: [Run]) -> some View {
        VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.sm) {
            sectionDivider

            DisclosureGroup(
                "Execution history · \(runs.count) \(runs.count == 1 ? "run" : "runs")",
                isExpanded: $showExecutionHistory
            ) {
                VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.sm) {
                    if let runActionError {
                        InlineErrorCard(message: runActionError) {
                            self.runActionError = nil
                        }
                    }

                    if runs.isEmpty {
                        Text("No runs for this task yet.")
                            .font(.subheadline)
                            .foregroundStyle(theme.textMuted)
                    } else {
                        ForEach(runs) { run in
                            runRow(run)
                        }
                    }
                }
                .padding(.top, BuddiesTheme.Spacing.sm)
            }
            .font(BuddiesTheme.headlineFont)
            .foregroundStyle(theme.textEmphasis)
        }
    }

    private func runRow(_ run: Run) -> some View {
        let timestamp = run.endedAt ?? run.startedAt ?? run.createdAt
        let isBusy = busyRunId == run.id

        return HStack(alignment: .top, spacing: BuddiesTheme.Spacing.sm) {
            VStack(alignment: .leading, spacing: 3) {
                Text(run.input.displayLabel)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(theme.textPrimary)

                HStack(spacing: 4) {
                    Text(run.status.displayLabel)
                    Text("·")
                    RelativeTimestampText(isoString: timestamp, style: .relative)
                }
                .font(.caption)
                .foregroundStyle(theme.textSecondary)

                if let error = run.error, !error.isEmpty {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(theme.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer(minLength: 8)

            HStack(spacing: BuddiesTheme.Spacing.xs) {
                if let conversationId = run.conversationId {
                    Button("Open") {
                        openDestination(.conversation(id: conversationId))
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(theme.primaryBright)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(theme.primarySoft, in: Capsule())
                    .buttonStyle(.plain)
                }

                if run.status.isCancellable {
                    Button("Cancel") {
                        cancelRun(run)
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(theme.danger)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(theme.dangerSoft, in: Capsule())
                    .buttonStyle(.plain)
                    .disabled(isBusy)
                }
            }
        }
        .padding(BuddiesTheme.Spacing.md)
        .background(theme.elevSurface1, in: RoundedRectangle(cornerRadius: BuddiesTheme.Radius.sm, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: BuddiesTheme.Radius.sm, style: .continuous)
                .strokeBorder(theme.borderSubtle, lineWidth: 1)
        }
    }

    // MARK: - Composer Footer (reuses NativeComposerBar in .thread mode)

    private func composerFooter(detail: TaskDetailResponse) -> some View {
        VStack(spacing: 0) {
            if let composerError {
                InlineErrorCard(message: composerError, retryTitle: "Dismiss") {
                    self.composerError = nil
                }
                .padding(.horizontal, BuddiesTheme.Spacing.md)
                .padding(.vertical, BuddiesTheme.Spacing.xs)
                .background(theme.paneRaised)
            }

            if replyTo != nil {
                HStack(spacing: BuddiesTheme.Spacing.sm) {
                    Text("Replying in thread")
                        .font(.caption)
                        .foregroundStyle(theme.textSecondary)

                    Spacer()

                    Button("New comment") {
                        replyTo = nil
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(theme.primaryBright)
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, BuddiesTheme.Spacing.lg)
                .padding(.vertical, BuddiesTheme.Spacing.xs)
                .background(theme.paneRaised)
            }

            NativeComposerBar(
                text: $draftText,
                mode: .thread,
                buddies: workspaceBuddies,
                voice: activeVoice,
                attachments: $attachments,
                isSending: isSending,
                onSend: { sendComment(taskChannelId: detail.channel.id) },
                onAttachmentError: { composerError = $0 },
                mentionPicks: $mentionPicks,
                catalog: connection.providerCatalog
            )
        }
    }

    private var sectionDivider: some View {
        Rectangle()
            .fill(theme.borderSubtle)
            .frame(height: 1)
    }

    private func toneColor(_ tone: TaskStatusTone) -> Color {
        switch tone {
        case .idle: theme.textSecondary
        case .active: theme.primary
        case .blocked: theme.warning
        case .done: theme.success
        }
    }

    // MARK: - Actions

    private func refreshAll() async {
        async let detailTask: Void = store.loadTaskDetail(taskId: taskId, refresh: true)
        async let postsTask: Void = store.loadTaskPosts(taskId: taskId, refresh: true)
        _ = await (detailTask, postsTask)
    }

    private func sendComment(taskChannelId: String) {
        let rawBody = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        let staged = attachments
        guard !rawBody.isEmpty || !staged.isEmpty, !isSending else { return }

        // A typed `@Name` shows a model chip but `mentionConfigs` reads only resolved
        // `[@Name](buddy:id)` links, so the pick was dropped on send. Resolve first, as
        // ThreadView and ChannelFeedView do.
        let resolution = MentionParser.resolveReferences(in: rawBody, buddies: workspaceBuddies)
        guard resolution.foreign.isEmpty else {
            composerError = "\(resolution.foreign[0]) is not a Buddy in this workspace; edit it to mention someone else"
            return
        }
        let trimmed = resolution.body.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetChannelId = replyTo?.channelId ?? taskChannelId
        let targetRootId = replyTo?.rootId
        let configs = MentionReplyChoice.mentionConfigs(for: trimmed, picks: mentionPicks)

        isSending = true
        composerError = nil

        Task {
            defer { isSending = false }
            do {
                let post = try await connection.channelsStore.sendPost(
                    channelId: targetChannelId,
                    body: trimmed,
                    replyToId: targetRootId,
                    attachments: staged,
                    mentionConfigs: configs
                )
                draftText = ""
                let sent = Set(staged.map(\.id))
                attachments.removeAll { sent.contains($0.id) }
                mentionPicks = [:]
                store.recordCreatedPost(post, forTaskId: taskId)
                await store.loadTaskPosts(taskId: taskId, refresh: true)
            } catch {
                composerError = error.localizedDescription
            }
        }
    }

    private func togglePause(_ child: BuddyTask) {
        guard busySubtaskId == nil else { return }
        busySubtaskId = child.id
        subtaskActionError = nil

        Task {
            defer { busySubtaskId = nil }
            do {
                _ = try await store.updateTask(
                    id: child.id,
                    baseRevision: child.revision,
                    changes: TaskChangesPayload(paused: !child.paused)
                )
            } catch {
                subtaskActionError = error.localizedDescription
            }
        }
    }

    private func cancelRun(_ run: Run) {
        guard busyRunId == nil else { return }
        busyRunId = run.id
        runActionError = nil

        Task {
            defer { busyRunId = nil }
            do {
                _ = try await store.cancelRun(runId: run.id, taskId: taskId)
            } catch {
                runActionError = error.localizedDescription
            }
        }
    }
}

// MARK: - Expandable Markdown Copy

private struct ExpandableTaskCopy: View {
    @Environment(\.buddiesTheme) private var theme
    let text: String
    @State private var expanded = false

    private var isLong: Bool {
        text.count > 200 || text.split(separator: "\n", omittingEmptySubsequences: false).count > 5
    }

    var body: some View {
        VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.xs) {
            if isLong && !expanded {
                Text(MarkdownBlockParser.previewText(text, maxChars: 240))
                    .font(BuddiesTheme.postBodyFont)
                    .foregroundStyle(theme.textPrimary)
                    .lineLimit(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                MarkdownContentView(text)
            }

            if isLong {
                Button(expanded ? "Show less" : "Read more") {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        expanded.toggle()
                    }
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(theme.primaryBright)
                .buttonStyle(.plain)
            }
        }
    }
}

// MARK: - Inline Subtask Creation Form

private struct NewSubtaskForm: View {
    @Environment(\.buddiesTheme) private var theme
    let ownerId: String
    let parentId: String
    let store: TasksStore
    let onCreated: () -> Void

    @State private var title = ""
    @State private var doneCriteria = ""
    @State private var isSubmitting = false
    @State private var errorMessage: String?

    private var canSubmit: Bool {
        !isSubmitting
            && !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !doneCriteria.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.sm) {
            TextField("New todo title", text: $title)
                .textFieldStyle(.plain)
                .padding(BuddiesTheme.Spacing.sm)
                .background(theme.bgContent, in: RoundedRectangle(cornerRadius: BuddiesTheme.Radius.sm, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: BuddiesTheme.Radius.sm, style: .continuous)
                        .strokeBorder(theme.borderSubtle, lineWidth: 1)
                }

            TextField("Done when", text: $doneCriteria)
                .textFieldStyle(.plain)
                .padding(BuddiesTheme.Spacing.sm)
                .background(theme.bgContent, in: RoundedRectangle(cornerRadius: BuddiesTheme.Radius.sm, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: BuddiesTheme.Radius.sm, style: .continuous)
                        .strokeBorder(theme.borderSubtle, lineWidth: 1)
                }

            if let errorMessage {
                InlineErrorCard(message: errorMessage) {
                    self.errorMessage = nil
                }
            }

            Button {
                submit()
            } label: {
                HStack(spacing: 6) {
                    if isSubmitting {
                        ProgressView().controlSize(.small)
                    }
                    Text("Add todo")
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(canSubmit ? theme.textOnAccent : theme.textMuted)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(canSubmit ? theme.primary : theme.elevSurface2, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(!canSubmit)
        }
    }

    private func submit() {
        guard canSubmit else { return }
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedCriteria = doneCriteria.trimmingCharacters(in: .whitespacesAndNewlines)
        isSubmitting = true
        errorMessage = nil

        Task {
            defer { isSubmitting = false }
            do {
                _ = try await store.createTask(
                    ownerId: ownerId,
                    parentId: parentId,
                    title: trimmedTitle,
                    doneCriteria: trimmedCriteria
                )
                title = ""
                doneCriteria = ""
                onCreated()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

// MARK: - Inline Task Edit Form

private struct TaskEditForm: View {
    @Environment(\.buddiesTheme) private var theme
    let task: BuddyTask
    let store: TasksStore
    let onSaved: () -> Void

    @State private var status: TaskStatus
    @State private var nextAction: String
    @State private var blockedReason: String
    @State private var isSaving = false
    @State private var errorMessage: String?

    init(task: BuddyTask, store: TasksStore, onSaved: @escaping () -> Void) {
        self.task = task
        self.store = store
        self.onSaved = onSaved
        self._status = State(initialValue: task.status)
        self._nextAction = State(initialValue: task.nextAction ?? "")
        self._blockedReason = State(initialValue: task.blockedReason ?? "")
    }

    private var statusOptions: [TaskStatus] {
        var options = TaskStatus.allKnown
        if !options.contains(task.status) {
            options.append(task.status)
        }
        return options
    }

    private var changes: TaskChangesPayload {
        TaskChangesPayload(
            status: status != task.status ? status : nil,
            nextAction: nextAction != (task.nextAction ?? "") ? nextAction : nil,
            blockedReason: blockedReason != (task.blockedReason ?? "") ? blockedReason : nil
        )
    }

    private var canSave: Bool {
        !isSaving && !changes.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: BuddiesTheme.Spacing.md) {
            Text("Update task progress")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(theme.textEmphasis)

            Text("Change the status, next action or blocker.")
                .font(.caption)
                .foregroundStyle(theme.textSecondary)

            HStack {
                Text("Status")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(theme.textSecondary)
                Spacer()
                Picker("Status", selection: $status) {
                    ForEach(statusOptions, id: \.self) { option in
                        Text(option.display.label).tag(option)
                    }
                }
                .labelsHidden()
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Next action")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(theme.textSecondary)
                TextField("Next concrete step", text: $nextAction)
                    .textFieldStyle(.plain)
                    .padding(BuddiesTheme.Spacing.sm)
                    .background(theme.bgContent, in: RoundedRectangle(cornerRadius: BuddiesTheme.Radius.sm, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: BuddiesTheme.Radius.sm, style: .continuous)
                            .strokeBorder(theme.borderSubtle, lineWidth: 1)
                    }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Blocker")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(theme.textSecondary)
                TextField("What is blocking progress", text: $blockedReason)
                    .textFieldStyle(.plain)
                    .padding(BuddiesTheme.Spacing.sm)
                    .background(theme.bgContent, in: RoundedRectangle(cornerRadius: BuddiesTheme.Radius.sm, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: BuddiesTheme.Radius.sm, style: .continuous)
                            .strokeBorder(theme.borderSubtle, lineWidth: 1)
                    }
            }

            if let errorMessage {
                InlineErrorCard(message: errorMessage) {
                    self.errorMessage = nil
                }
            }

            Button {
                save()
            } label: {
                HStack(spacing: 6) {
                    if isSaving {
                        ProgressView().controlSize(.small)
                    }
                    Text("Save task")
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(canSave ? theme.textOnAccent : theme.textMuted)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(canSave ? theme.primary : theme.elevSurface2, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(!canSave)
        }
        .padding(BuddiesTheme.Spacing.md)
        .background(theme.elevSurface1, in: RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: BuddiesTheme.Radius.md, style: .continuous)
                .strokeBorder(theme.borderSubtle, lineWidth: 1)
        }
    }

    private func save() {
        let patch = changes
        guard !isSaving, !patch.isEmpty else { return }
        isSaving = true
        errorMessage = nil

        Task {
            defer { isSaving = false }
            do {
                _ = try await store.updateTask(
                    id: task.id,
                    baseRevision: task.revision,
                    changes: patch
                )
                onSaved()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
