import BuddiesCore
import BuddiesVoice
import BuddiesWire
import SwiftUI

/// Desktop-unified Channels rail (`ChannelBrowser.css` / `channels@phone.png`):
/// deep `--pane-base` canvas, clean Slack-like rows without heavy grouped-list boxes,
/// glowing Workspace emblem switcher, bold-bright unread vs muted-read channels,
/// and glowing bioluminescent Buddy sigils.
public struct ChannelListView: View {
    @Environment(\.buddiesTheme) private var theme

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
                } else {
                    railScrollContent
                }
            }
        }
        .buddiesPane(.base)
        .navigationTitle("")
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

    // MARK: - Desktop-Unified Rail Content (No heavy grouped boxes)

    private var railScrollContent: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if let error = connection.channelsStore.lastError {
                    InlineErrorCard(message: error) {
                        connection.channelsStore.lastError = nil
                        Task { await refreshAll() }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, 8)
                }

                // Threads shortcut row (matches desktop rail top items)
                threadsRow
                    .padding(.top, 10)
                    .padding(.bottom, 14)

                // CHANNELS section
                railSectionHeader("CHANNELS", showsAdd: true)

                if isLoading && publicChannels.isEmpty {
                    VStack(spacing: 4) {
                        ForEach(0..<4, id: \.self) { _ in
                            SkeletonRowView(showsAvatar: false, lineCount: 1)
                                .padding(.horizontal, 18)
                        }
                    }
                } else if publicChannels.isEmpty {
                    Text("No channels yet")
                        .font(.subheadline)
                        .foregroundStyle(theme.textMuted)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                } else {
                    VStack(spacing: 1) {
                        ForEach(publicChannels) { channel in
                            channelRow(channel)
                        }
                    }
                }

                // BUDDIES section
                railSectionHeader("BUDDIES", showsAdd: false)
                    .padding(.top, 22)

                if isLoading && activeBuddies.isEmpty {
                    VStack(spacing: 6) {
                        ForEach(0..<3, id: \.self) { _ in
                            SkeletonRowView(showsAvatar: true, lineCount: 1)
                                .padding(.horizontal, 18)
                        }
                    }
                } else if activeBuddies.isEmpty {
                    Text("No active Buddies in this workspace.")
                        .font(.subheadline)
                        .foregroundStyle(theme.textMuted)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                } else {
                    VStack(spacing: 2) {
                        ForEach(activeBuddies) { buddy in
                            buddyRow(buddy)
                        }
                    }
                }
            }
            .padding(.bottom, 28)
        }
        .refreshable {
            await refreshAll()
        }
    }

    private func railSectionHeader(_ title: String, showsAdd: Bool) -> some View {
        HStack {
            Text(title)
                .font(BuddiesTheme.sectionLabelFont)
                .tracking(0.9)
                .foregroundStyle(theme.textMuted)

            Spacer()

            if showsAdd {
                Button {
                    prepareAndOpenCreateSheet()
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(theme.textMuted)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(activeWorkspaceId == nil)
                .accessibilityLabel("New channel")
            }
        }
        .padding(.horizontal, 18)
        .padding(.bottom, 6)
    }

    private var threadsRow: some View {
        Button {
            Haptics.selection()
            onSelectThreads()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "text.alignleft")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(totalUnreadThreads > 0 ? theme.textBright : theme.textMuted)
                    .frame(width: 24)

                Text("Threads")
                    .font(.system(size: 16, weight: totalUnreadThreads > 0 ? .bold : .medium))
                    .foregroundStyle(totalUnreadThreads > 0 ? theme.textBright : theme.textSecondary)

                Spacer(minLength: 4)

                if totalUnreadThreads > 0 {
                    Text("\(totalUnreadThreads)")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(theme.danger, in: Capsule())
                        .monospacedDigit()
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(RailRowButtonStyle(highlight: theme.rawTextBright.withAlpha(0.07).color))
    }

    private func channelRow(_ channel: Channel) -> some View {
        let info = Self.publicChannelInfo(channel)
        let hasUnread = unreadThreadChannelIds.contains(channel.id)

        return Button {
            Haptics.selection()
            onSelectChannel(channel)
        } label: {
            HStack(spacing: 12) {
                Text("#")
                    .font(.system(size: 16, weight: .medium, design: .monospaced))
                    .foregroundStyle(hasUnread ? theme.textBright : theme.textMuted)
                    .frame(width: 24)

                Text(info.name)
                    .font(.system(size: 16, weight: hasUnread ? .bold : .regular))
                    .foregroundStyle(hasUnread ? theme.textBright : theme.textSecondary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                if hasUnread {
                    Circle()
                        .fill(theme.primary)
                        .frame(width: 7, height: 7)
                        .accessibilityLabel("Unread activity")
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(RailRowButtonStyle(highlight: theme.rawTextBright.withAlpha(0.07).color))
    }

    private func buddyRow(_ buddy: Buddy) -> some View {
        let counts = taskCountByBuddyId[buddy.id]

        return Button {
            Haptics.selection()
            onOpenBuddyDM(buddy)
        } label: {
            HStack(spacing: 12) {
                AvatarView(buddy: buddy, size: 28)

                VStack(alignment: .leading, spacing: 1) {
                    Text(buddy.name)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(theme.textPrimary)
                        .lineLimit(1)

                    if !buddy.role.isEmpty {
                        Text(buddy.role)
                            .font(.caption)
                            .foregroundStyle(theme.textMuted)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 4)

                if let counts, counts.blocked > 0 {
                    Text("\(counts.blocked)")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundStyle(theme.danger)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(theme.dangerSoft, in: Capsule())
                        .monospacedDigit()
                } else if let counts, counts.open > 0 {
                    Text("\(counts.open)")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(theme.textMuted)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(theme.rawTextBright.withAlpha(0.06).color, in: Capsule())
                        .monospacedDigit()
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(RailRowButtonStyle(highlight: theme.rawTextBright.withAlpha(0.07).color))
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

    private var createChannelButton: some View {
        Button {
            prepareAndOpenCreateSheet()
        } label: {
            Image(systemName: "plus")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(theme.textSecondary)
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
                        .listRowBackground(theme.elevSurface1)

                    TextField("Purpose (optional)", text: $newChannelPurpose, axis: .vertical)
                        .lineLimit(2...4)
                        .listRowBackground(theme.elevSurface1)
                }

                if let createError {
                    Section {
                        InlineErrorCard(message: createError)
                            .listRowBackground(Color.clear)
                    }
                }

                Section {
                    Text("Channels live inside \(activeWorkspace?.name ?? "this workspace") and are visible to its Buddies.")
                        .font(.caption)
                        .foregroundStyle(theme.textSecondary)
                        .listRowBackground(Color.clear)
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .buddiesPane(.raised)
            .navigationTitle("New Channel")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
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
            #if os(macOS)
            .frame(minWidth: 380, minHeight: 280)
            #endif
        }
        .environment(\.buddiesTheme, theme)
        .preferredColorScheme(theme.colorScheme)
        .tint(theme.primary)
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

    private static func publicChannelInfo(_ channel: Channel) -> (name: String, purpose: String) {
        if case let .public(name, purpose) = channel.kind {
            return (name, purpose)
        }
        return (channel.id, "")
    }
}

private struct RailRowButtonStyle: ButtonStyle {
    let highlight: Color

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(configuration.isPressed ? highlight : Color.clear)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}
