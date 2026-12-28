import BuddiesCore
import BuddiesVoice
import BuddiesWire
import SwiftUI

/// Channel browser listing Followed Threads, public channels, and active workspace Buddies
/// with a workspace switcher menu and Create Channel sheet.
public struct ChannelListView: View {
    private let connection: AppConnectionStore
    private let voice: VoiceCoordinator
    private let onSelectChannel: (Channel) -> Void
    private let onSelectThreads: () -> Void
    private let onOpenBuddyDM: (Buddy) -> Void

    @State private var isLoading = false
    @State private var showCreateChannelSheet = false
    @State private var newChannelName = ""
    @State private var newChannelPurpose = ""
    @State private var createError: String?
    @State private var isCreatingChannel = false

    public init(
        connection: AppConnectionStore,
        voice: VoiceCoordinator,
        onSelectChannel: @escaping (Channel) -> Void,
        onSelectThreads: @escaping () -> Void,
        onOpenBuddyDM: @escaping (Buddy) -> Void
    ) {
        self.connection = connection
        self.voice = voice
        self.onSelectChannel = onSelectChannel
        self.onSelectThreads = onSelectThreads
        self.onOpenBuddyDM = onOpenBuddyDM
    }

    private var activeWorkspace: WorkspaceRoster? {
        connection.selectedWorkspace
    }

    private var activeWorkspaceId: String? {
        activeWorkspace?.id
    }

    private var publicChannels: [Channel] {
        guard let workspaceId = activeWorkspaceId else { return [] }
        return connection.channelsStore.channels(for: workspaceId).filter { channel in
            guard channel.archivedAt == nil else { return false }
            if case .public = channel.kind { return true }
            return false
        }
    }

    private var activeBuddies: [Buddy] {
        guard let workspace = activeWorkspace else { return [] }
        return workspace.buddies.filter { buddy in
            !buddy.isArchived && !connection.archivedBuddyIds.contains(buddy.id)
        }
    }

    private var unreadThreadChannelIds: Set<String> {
        guard let workspaceId = activeWorkspaceId else { return [] }
        return Set(connection.channelsStore.followedThreads(for: workspaceId).compactMap { thread in
            if case .unread = thread.tail {
                return thread.channel.id
            }
            return nil
        })
    }

    private var totalUnreadThreads: Int {
        if let unread = connection.unread,
           let workspaceId = activeWorkspaceId,
           unread.workspaceId == workspaceId {
            return unread.unreadThreads
        }
        guard let workspaceId = activeWorkspaceId else { return 0 }
        return connection.channelsStore.followedThreads(for: workspaceId).reduce(0) { count, thread in
            if case .unread = thread.tail {
                return count + 1
            }
            return count
        }
    }

    private var taskCountByBuddyId: [String: TaskCount] {
        guard let workspace = activeWorkspace else { return [:] }
        var map: [String: TaskCount] = [:]
        map.reserveCapacity(workspace.taskCounts.count)
        for count in workspace.taskCounts {
            map[count.buddyId] = count
        }
        return map
    }

    public var body: some View {
        VStack(spacing: 0) {
            ConnectionBannerView(state: connection.connectionState) {
                Task { await connection.reconnectNow() }
            }

            Group {
                if activeWorkspace == nil && !connection.isConnecting {
                    EmptyStateView(
                        icon: "number.square",
                        title: "No Workspace Selected",
                        message: "Select or refresh a workspace to browse its channels and Buddies.",
                        actionTitle: "Refresh"
                    ) {
                        Task { await refreshAll() }
                    }
                    .frame(maxHeight: .infinity)
                    .background(BuddiesTheme.canvas)
                } else {
                    channelListContent
                }
            }
        }
        .background(BuddiesTheme.canvas)
        .navigationTitle("Channels")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                workspaceSwitcherMenu
            }
            ToolbarItem(placement: .topBarTrailing) {
                createChannelButton
            }
        }
        #else
        .toolbar {
            ToolbarItem(placement: .navigation) {
                workspaceSwitcherMenu
            }
            ToolbarItem(placement: .primaryAction) {
                createChannelButton
            }
        }
        #endif
        .task(id: activeWorkspaceId) {
            await loadWorkspaceData()
        }
        .sheet(isPresented: $showCreateChannelSheet) {
            createChannelSheet
        }
    }

    // MARK: - List Content

    private var channelListContent: some View {
        List {
            if let error = connection.channelsStore.lastError {
                Section {
                    InlineErrorCard(message: error) {
                        connection.channelsStore.lastError = nil
                        Task { await refreshAll() }
                    }
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                    .listRowSeparator(.hidden)
                }
            }

            // Threads shortcut at top
            Section {
                threadsRow
                    .listRowBackground(BuddiesTheme.surface)
            }

            // Public channels
            Section {
                if isLoading && publicChannels.isEmpty {
                    ForEach(0..<3, id: \.self) { _ in
                        SkeletonRowView(showsAvatar: false, lineCount: 2)
                            .listRowBackground(BuddiesTheme.surface)
                    }
                } else if publicChannels.isEmpty {
                    EmptyStateView(
                        icon: "number",
                        title: "No Channels Yet",
                        message: "Create a channel to coordinate work with your Buddies.",
                        actionTitle: "New Channel"
                    ) {
                        prepareAndOpenCreateSheet()
                    }
                    .listRowBackground(BuddiesTheme.surface)
                } else {
                    ForEach(publicChannels) { channel in
                        channelRow(channel)
                            .listRowBackground(BuddiesTheme.surface)
                    }
                }
            } header: {
                sectionLabel("Channels")
            }

            // Workspace Buddies
            Section {
                if isLoading && activeBuddies.isEmpty {
                    ForEach(0..<2, id: \.self) { _ in
                        SkeletonRowView(showsAvatar: true, lineCount: 1)
                            .listRowBackground(BuddiesTheme.surface)
                    }
                } else if activeBuddies.isEmpty {
                    HStack(spacing: BuddiesTheme.Spacing.sm) {
                        Image(systemName: "person.2")
                            .foregroundStyle(BuddiesTheme.textTertiary)
                        Text("No active Buddies in this workspace.")
                            .font(.subheadline)
                            .foregroundStyle(BuddiesTheme.textSecondary)
                    }
                    .padding(.vertical, 4)
                    .listRowBackground(BuddiesTheme.surface)
                } else {
                    ForEach(activeBuddies) { buddy in
                        buddyRow(buddy)
                            .listRowBackground(BuddiesTheme.surface)
                    }
                }
            } header: {
                sectionLabel("Buddies")
            }
        }
        #if os(iOS)
        .listStyle(.insetGrouped)
        #else
        .listStyle(.inset)
        #endif
        .scrollContentBackground(.hidden)
        .background(BuddiesTheme.canvas)
        .refreshable {
            await refreshAll()
        }
    }

    private var threadsRow: some View {
        Button {
            Haptics.selection()
            onSelectThreads()
        } label: {
            HStack(spacing: BuddiesTheme.Spacing.md) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(totalUnreadThreads > 0 ? BuddiesTheme.accentSoft : BuddiesTheme.codeBackground)
                        .frame(width: 30, height: 30)
                    Image(systemName: "bubble.left.and.text.bubble.right.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(totalUnreadThreads > 0 ? BuddiesTheme.accent : BuddiesTheme.textSecondary)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text("Threads")
                        .font(.body.weight(totalUnreadThreads > 0 ? .semibold : .medium))
                        .foregroundStyle(BuddiesTheme.textPrimary)
                    Text(totalUnreadThreads > 0 ? "Unread replies waiting" : "Followed conversations")
                        .font(.caption)
                        .foregroundStyle(BuddiesTheme.textSecondary)
                }

                Spacer(minLength: 4)

                if totalUnreadThreads > 0 {
                    Text("\(totalUnreadThreads)")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(BuddiesTheme.accent, in: Capsule())
                        .monospacedDigit()
                }

                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(BuddiesTheme.textTertiary)
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func channelRow(_ channel: Channel) -> some View {
        let info = Self.publicChannelInfo(channel)
        let hasUnread = unreadThreadChannelIds.contains(channel.id)

        return Button {
            Haptics.selection()
            onSelectChannel(channel)
        } label: {
            HStack(spacing: BuddiesTheme.Spacing.md) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(hasUnread ? BuddiesTheme.accentSoft : BuddiesTheme.codeBackground)
                        .frame(width: 28, height: 28)
                    Image(systemName: "number")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(hasUnread ? BuddiesTheme.accent : BuddiesTheme.textSecondary)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(info.name)
                        .font(.body.weight(hasUnread ? .semibold : .regular))
                        .foregroundStyle(BuddiesTheme.textPrimary)
                        .lineLimit(1)

                    if !info.purpose.isEmpty {
                        Text(info.purpose)
                            .font(.caption)
                            .foregroundStyle(BuddiesTheme.textSecondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 4)

                if hasUnread {
                    Circle()
                        .fill(BuddiesTheme.accent)
                        .frame(width: 8, height: 8)
                        .accessibilityLabel("Unread activity")
                }

                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(BuddiesTheme.textTertiary)
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func buddyRow(_ buddy: Buddy) -> some View {
        let counts = taskCountByBuddyId[buddy.id]

        return Button {
            Haptics.selection()
            onOpenBuddyDM(buddy)
        } label: {
            HStack(spacing: BuddiesTheme.Spacing.md) {
                AvatarView(buddy: buddy, size: 32)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(buddy.name)
                            .font(.body.weight(.medium))
                            .foregroundStyle(BuddiesTheme.textPrimary)
                            .lineLimit(1)

                        if let counts, counts.blocked > 0 {
                            Text("\(counts.blocked)")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(BuddiesTheme.danger)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(BuddiesTheme.danger.opacity(0.12), in: Capsule())
                                .monospacedDigit()
                        } else if let counts, counts.open > 0 {
                            Text("\(counts.open)")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(BuddiesTheme.textSecondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(BuddiesTheme.codeBackground, in: Capsule())
                                .monospacedDigit()
                        }
                    }

                    Text(buddy.role.isEmpty ? buddy.slug : buddy.role)
                        .font(.caption)
                        .foregroundStyle(BuddiesTheme.textSecondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                if voice.isSpeaking {
                    Image(systemName: "waveform")
                        .font(.caption)
                        .foregroundStyle(BuddiesTheme.accent)
                        .symbolEffect(.variableColor, isActive: true)
                }

                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(BuddiesTheme.textTertiary)
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func sectionLabel(_ title: String) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(BuddiesTheme.textTertiary)
            .textCase(.uppercase)
    }

    // MARK: - Toolbar Controls

    private var workspaceSwitcherMenu: some View {
        Menu {
            if connection.workspaces.isEmpty {
                Text("No workspaces available")
            } else {
                ForEach(connection.workspaces) { workspace in
                    Button {
                        guard workspace.id != activeWorkspaceId else { return }
                        Haptics.selection()
                        connection.selectWorkspace(workspace.id)
                    } label: {
                        HStack {
                            Text(workspace.name)
                            if workspace.id == activeWorkspaceId {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 5) {
                Text(activeWorkspace?.name ?? "Workspace")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(BuddiesTheme.textPrimary)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(BuddiesTheme.textTertiary)
            }
        }
        .accessibilityLabel("Switch workspace")
    }

    private var createChannelButton: some View {
        Button {
            prepareAndOpenCreateSheet()
        } label: {
            Image(systemName: "plus")
                .font(.subheadline.weight(.semibold))
        }
        .disabled(activeWorkspaceId == nil)
        .accessibilityLabel("Create channel")
    }

    // MARK: - Create Channel Sheet

    private var createChannelSheet: some View {
        NavigationStack {
            Form {
                Section("Channel Details") {
                    TextField("Channel name (e.g. launch)", text: $newChannelName)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()

                    TextField("Purpose (optional)", text: $newChannelPurpose, axis: .vertical)
                        .lineLimit(2...4)
                }

                if let createError {
                    Section {
                        InlineErrorCard(message: createError)
                    }
                }

                Section {
                    Text("Channels live inside \(activeWorkspace?.name ?? "this workspace") and are visible to its Buddies.")
                        .font(.caption)
                        .foregroundStyle(BuddiesTheme.textSecondary)
                }
            }
            .formStyle(.grouped)
            .navigationTitle("New Channel")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        showCreateChannelSheet = false
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    createSubmitButton
                }
            }
            #else
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        showCreateChannelSheet = false
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    createSubmitButton
                }
            }
            .frame(minWidth: 380, minHeight: 280)
            #endif
        }
    }

    private var createSubmitButton: some View {
        Button {
            submitCreateChannel()
        } label: {
            if isCreatingChannel {
                ProgressView()
                    .controlSize(.small)
            } else {
                Text("Create")
                    .fontWeight(.semibold)
            }
        }
        .disabled(sanitizedNewChannelName.isEmpty || isCreatingChannel)
    }

    private var sanitizedNewChannelName: String {
        newChannelName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "#"))
    }

    // MARK: - Actions

    private func prepareAndOpenCreateSheet() {
        Haptics.impact(.light)
        newChannelName = ""
        newChannelPurpose = ""
        createError = nil
        showCreateChannelSheet = true
    }

    private func submitCreateChannel() {
        guard let workspaceId = activeWorkspaceId else { return }
        let name = sanitizedNewChannelName
        guard !name.isEmpty else { return }
        let purpose = newChannelPurpose.trimmingCharacters(in: .whitespacesAndNewlines)

        isCreatingChannel = true
        createError = nil
        Task {
            defer { isCreatingChannel = false }
            do {
                let channel = try await connection.channelsStore.createChannel(
                    workspaceId: workspaceId,
                    name: name,
                    purpose: purpose
                )
                Haptics.notification(.success)
                showCreateChannelSheet = false
                onSelectChannel(channel)
            } catch {
                createError = error.localizedDescription
            }
        }
    }

    private func loadWorkspaceData() async {
        guard let workspaceId = activeWorkspaceId else { return }
        isLoading = true
        defer { isLoading = false }
        async let channels: Void = connection.channelsStore.loadChannels(workspaceId: workspaceId)
        async let threads: Void = connection.channelsStore.loadFollowedThreads(workspaceId: workspaceId)
        _ = await (channels, threads)
    }

    private func refreshAll() async {
        async let overview: Void = connection.refreshOverview()
        async let unread: Void = connection.refreshUnread()
        _ = await (overview, unread)
        if let workspaceId = activeWorkspaceId {
            async let channels: Void = connection.channelsStore.loadChannels(workspaceId: workspaceId)
            async let threads: Void = connection.channelsStore.loadFollowedThreads(workspaceId: workspaceId)
            _ = await (channels, threads)
        }
    }

    // MARK: - Helpers

    private static func publicChannelInfo(_ channel: Channel) -> (name: String, purpose: String) {
        if case let .public(name, purpose) = channel.kind {
            return (name, purpose)
        }
        return (channel.id, "")
    }
}
