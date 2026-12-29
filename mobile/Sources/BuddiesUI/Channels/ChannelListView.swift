import BuddiesCore
import BuddiesVoice
import BuddiesWire
import SwiftUI

/// Desktop-unified Channels rail (`ChannelBrowser.css` / `channels@phone.png`):
/// deep `--pane-base` canvas, clean full-bleed rows with rounded inset highlights,
/// glowing Workspace emblem switcher, bold-bright unread vs muted-read channels,
/// and glowing bioluminescent Buddy sigils with quick actions.
public struct ChannelListView: View {
    private enum CreateField: Hashable {
        case name
        case purpose
    }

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
    @State private var activeWebSheet: BuddyWebSheetItem?
    @FocusState private var focusedCreateField: CreateField?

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
        return ChannelFeedHelpers.publicChannels(in: workspaceId, connection: connection)
    }

    private var activeBuddies: [Buddy] {
        guard let workspaceId = activeWorkspaceId else { return [] }
        return ChannelFeedHelpers.activeBuddies(in: workspaceId, connection: connection)
    }

    private var unreadThreadChannelIds: Set<String> {
        guard let workspaceId = activeWorkspaceId else { return [] }
        return ChannelFeedHelpers.unreadThreadChannelIds(in: workspaceId, connection: connection)
    }

    private var totalUnreadThreads: Int {
        guard let workspaceId = activeWorkspaceId else { return 0 }
        return connection.unreadByWorkspace[workspaceId]?.unreadThreads
            ?? connection.channelsStore.followedThreads(for: workspaceId).count(where: \.isUnread)
    }

    private var taskCountByBuddyId: [String: TaskCount] {
        ChannelFeedHelpers.taskCountByBuddyId(in: activeWorkspace)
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
        #endif
        .toolbar {
            ToolbarItem(placement: .buddiesLeading) {
                WorkspaceSwitcherMenu(connection: connection)
            }
        }
        .task(id: activeWorkspaceId) {
            await loadWorkspaceData()
        }
        .sheet(isPresented: $showCreateChannelSheet) {
            createChannelSheet
        }
        .buddyWebSheet(item: $activeWebSheet, connection: connection)
    }

    // MARK: - Desktop-Unified Rail Content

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
                    .padding(.top, 8)
                    .padding(.bottom, 10)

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
                    .padding(.top, 18)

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
        HStack(spacing: 8) {
            Text(title)
                .font(BuddiesTheme.sectionLabelFont)
                .tracking(0.85)
                .foregroundStyle(theme.textMuted)

            Spacer()

            if showsAdd {
                Button {
                    prepareAndOpenCreateSheet()
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(theme.textMuted)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(InteractiveRowButtonStyle(cornerRadius: 8, horizontalInset: 8))
                .disabled(activeWorkspaceId == nil)
                .accessibilityLabel("New channel")
            }
        }
        .frame(minHeight: showsAdd ? 44 : 32)
        .padding(.leading, 18)
        .padding(.trailing, showsAdd ? 4 : 18)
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
                    Text("\(totalUnreadThreads) unread")
                        .font(.footnote.bold())
                        .foregroundStyle(theme.userBright)
                        .monospacedDigit()
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .frame(minHeight: 42)
            .contentShape(Rectangle())
        }
        .buttonStyle(InteractiveRowButtonStyle(cornerRadius: 8, horizontalInset: 8))
    }

    private func channelRow(_ channel: Channel) -> some View {
        let info = ChannelFeedHelpers.publicChannelInfo(channel)
        let hasUnread = unreadThreadChannelIds.contains(channel.id)

        return Button {
            Haptics.selection()
            onSelectChannel(channel)
        } label: {
            HStack(spacing: 12) {
                Text("#")
                    .font(.system(size: 16, weight: hasUnread ? .semibold : .regular, design: .monospaced))
                    .foregroundStyle(hasUnread ? theme.textBright : theme.textMuted.opacity(0.8))
                    .frame(width: 24)

                Text(info.name)
                    .font(.system(size: 16, weight: hasUnread ? .bold : .regular))
                    .foregroundStyle(hasUnread ? theme.textBright : theme.textMuted)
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
            .frame(minHeight: 40)
            .contentShape(Rectangle())
        }
        .buttonStyle(InteractiveRowButtonStyle(cornerRadius: 8, horizontalInset: 8))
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
                        .frame(minWidth: 20)
                        .background(theme.dangerSoft, in: Capsule())
                        .monospacedDigit()
                        .accessibilityLabel("\(counts.blocked) blocked tasks")
                } else if let counts, counts.open > 0 {
                    Text("\(counts.open)")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(theme.textMuted)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .frame(minWidth: 20)
                        .background(theme.rawTextBright.withAlpha(0.06).color, in: Capsule())
                        .monospacedDigit()
                        .accessibilityLabel("\(counts.open) open tasks")
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 8)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(InteractiveRowButtonStyle(cornerRadius: 8, horizontalInset: 8))
        .contextMenu {
            Button {
                Haptics.selection()
                onOpenBuddyDM(buddy)
            } label: {
                Label("Open DM", systemImage: "bubble.left")
            }

            Button {
                openWebSheet(for: buddy, tab: .memory)
            } label: {
                Label("Memory", systemImage: "brain")
            }

            Button {
                openWebSheet(for: buddy, tab: .schedules)
            } label: {
                Label("Schedules", systemImage: "calendar.badge.clock")
            }
        }
    }

    // MARK: - Create Channel Sheet

    private var createChannelSheet: some View {
        let nameShape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let purposeShape = RoundedRectangle(cornerRadius: 10, style: .continuous)

        return NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("CHANNEL NAME")
                            .font(BuddiesTheme.sectionLabelFont)
                            .tracking(0.8)
                            .foregroundStyle(theme.textMuted)

                        HStack(spacing: 8) {
                            Text("#")
                                .font(.system(size: 16, weight: .semibold, design: .monospaced))
                                .foregroundStyle(focusedCreateField == .name ? theme.primary : theme.textMuted)

                            TextField("launch", text: $newChannelName)
                                .font(.system(size: 16))
                                .foregroundStyle(theme.textPrimary)
                                .textFieldStyle(.plain)
                                #if os(iOS)
                                .textInputAutocapitalization(.never)
                                #endif
                                .autocorrectionDisabled()
                                .focused($focusedCreateField, equals: .name)
                                .submitLabel(.next)
                                .onSubmit {
                                    focusedCreateField = .purpose
                                }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .background(theme.paneBase, in: nameShape)
                        .overlay {
                            nameShape.strokeBorder(
                                focusedCreateField == .name ? theme.primary.opacity(0.65) : theme.borderSubtle,
                                lineWidth: 1
                            )
                        }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("PURPOSE (OPTIONAL)")
                            .font(BuddiesTheme.sectionLabelFont)
                            .tracking(0.8)
                            .foregroundStyle(theme.textMuted)

                        TextField("What is this channel about?", text: $newChannelPurpose, axis: .vertical)
                            .font(.system(size: 15))
                            .foregroundStyle(theme.textPrimary)
                            .textFieldStyle(.plain)
                            .lineLimit(3...5)
                            .focused($focusedCreateField, equals: .purpose)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                            .frame(minHeight: 84, alignment: .topLeading)
                            .background(theme.paneBase, in: purposeShape)
                            .overlay {
                                purposeShape.strokeBorder(
                                    focusedCreateField == .purpose ? theme.primary.opacity(0.65) : theme.borderSubtle,
                                    lineWidth: 1
                                )
                            }
                    }

                    if let createError {
                        InlineErrorCard(message: createError)
                    }

                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "number")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(theme.textMuted)
                            .padding(.top, 2)

                        Text("Channels live inside \(activeWorkspace?.name ?? "this workspace") and are visible to its Buddies.")
                            .font(.caption)
                            .foregroundStyle(theme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, 2)
                }
                .padding(20)
            }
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
                    .foregroundStyle(theme.textSecondary)
                }
                ToolbarItem(placement: .confirmationAction) {
                    createSubmitButton
                }
            }
            .onAppear {
                focusedCreateField = .name
            }
            #if os(macOS)
            .frame(minWidth: 400, minHeight: 320)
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

    private func openWebSheet(for buddy: Buddy, tab: BuddyWebTab) {
        guard let item = BuddyWebSheetItem.make(buddy: buddy, tab: tab, connection: connection) else {
            connection.channelsStore.lastError = "Could not build web URL for \(buddy.name)."
            return
        }
        activeWebSheet = item
    }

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
        async let threads: Void = connection.channelsStore.loadFollowedThreads(.project(workspaceId))
        _ = await (channels, threads)
    }

    private func refreshAll() async {
        async let overview: Void = connection.refreshOverview()
        async let unread: Void = connection.refreshUnread()
        _ = await (overview, unread)
        if let workspaceId = activeWorkspaceId {
            async let channels: Void = connection.channelsStore.loadChannels(workspaceId: workspaceId)
            async let threads: Void = connection.channelsStore.loadFollowedThreads(.project(workspaceId))
            _ = await (channels, threads)
        }
    }
}
