import BuddiesCore
import BuddiesVoice
import BuddiesWire
import SwiftUI

/// Desktop-unified Channels rail (`ChannelBrowser.css` / `channels@phone.png`):
/// deep `--pane-base` canvas, starred-first ordering for channels and Buddies,
/// collapsible archived channels section with Archive/Restore actions,
/// per-channel unread and pending request badges, required-purpose channel creation,
/// and Buddy rail rows with Wake, Star, Workers, Start fresh DM, and New Buddy shortcuts.
public struct ChannelListView: View {
    private enum CreateField: Hashable {
        case name
        case purpose
    }

    @Environment(\.buddiesTheme) private var theme
    @Environment(\.openDestination) private var openDestination

    private let connection: AppConnectionStore
    private let voice: VoiceCoordinator
    private let preferences: PreferencesStore = .shared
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
    @State private var showArchivedSection = false
    @State private var archivedChannels: [Channel] = []
    @State private var workspaceInbox: Inbox?
    @State private var railError: String?
    @State private var archivingChannelIds: Set<String> = []
    @State private var wakingBuddyIds: Set<String> = []
    @State private var wokenBuddyIds: Set<String> = []
    @State private var wakeErrorByBuddyId: [String: String] = [:]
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
        let raw = ChannelFeedHelpers.publicChannels(in: workspaceId, connection: connection)
        return PreferencesStore.sortedChannels(raw, starred: preferences.starredChannelIDs)
    }

    private var activeBuddies: [Buddy] {
        guard let workspaceId = activeWorkspaceId else { return [] }
        let raw = ChannelFeedHelpers.activeBuddies(in: workspaceId, connection: connection)
        return PreferencesStore.sortedBuddies(raw, starred: preferences.starredBuddyIDs)
    }

    private var unreadThreadChannelIds: Set<String> {
        guard let workspaceId = activeWorkspaceId else { return [] }
        return ChannelFeedHelpers.unreadThreadChannelIds(in: workspaceId, connection: connection)
    }

    private var unreadCountByChannelId: [String: Int] {
        guard let workspaceInbox else { return [:] }
        var map: [String: Int] = [:]
        map.reserveCapacity(workspaceInbox.channels.count)
        for entry in workspaceInbox.channels {
            map[entry.channel.id] = entry.unread
        }
        return map
    }

    private var requestCountByChannelId: [String: Int] {
        guard let workspaceInbox else { return [:] }
        var map: [String: Int] = [:]
        for post in workspaceInbox.requests {
            map[post.channelId, default: 0] += 1
        }
        return map
    }

    private var dmRequestCountByBuddyId: [String: Int] {
        guard let workspaceInbox else { return [:] }
        let requests = requestCountByChannelId
        var map: [String: Int] = [:]
        for entry in workspaceInbox.channels {
            guard case let .direct(members) = entry.channel.kind,
                  let count = requests[entry.channel.id],
                  count > 0 else { continue }
            for member in members {
                if case let .buddy(buddyId) = member {
                    map[buddyId, default: 0] += count
                }
            }
        }
        return map
    }

    private var totalUnreadThreads: Int {
        guard let workspaceId = activeWorkspaceId else { return 0 }
        return connection.unreadThreadCount(for: workspaceId)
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
            archivedChannels = []
            workspaceInbox = nil
            railError = nil
            wakeErrorByBuddyId = [:]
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
                if let error = railError ?? connection.channelsStore.lastError {
                    InlineErrorCard(message: error) {
                        railError = nil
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
                railSectionHeader("CHANNELS", showsAdd: true, addLabel: "New channel") {
                    prepareAndOpenCreateSheet()
                }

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
                            channelRow(channel, isArchived: false)
                        }
                    }
                }

                // Collapsible ARCHIVED channels section
                if !archivedChannels.isEmpty {
                    archivedSection
                        .padding(.top, 10)
                }

                // BUDDIES section
                railSectionHeader("BUDDIES", showsAdd: true, addLabel: "New Buddy") {
                    Haptics.impact(.light)
                    openDestination(.buddyDirectory)
                }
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

    private func railSectionHeader(
        _ title: String,
        showsAdd: Bool,
        addLabel: String = "Add",
        onAdd: @escaping () -> Void = {}
    ) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(BuddiesTheme.sectionLabelFont)
                .tracking(0.85)
                .foregroundStyle(theme.textMuted)

            Spacer()

            if showsAdd {
                Button(action: onAdd) {
                    Image(systemName: "plus")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(theme.textMuted)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(InteractiveRowButtonStyle(cornerRadius: 8, horizontalInset: 8))
                .disabled(activeWorkspaceId == nil)
                .accessibilityLabel(addLabel)
            }
        }
        .frame(minHeight: showsAdd ? 44 : 32)
        .padding(.leading, 18)
        .padding(.trailing, showsAdd ? 4 : 18)
    }

    private var archivedSection: some View {
        VStack(alignment: .leading, spacing: 1) {
            Button {
                Haptics.selection()
                withAnimation(.easeOut(duration: 0.18)) {
                    showArchivedSection.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: showArchivedSection ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(theme.textMuted)
                        .frame(width: 14)

                    Text("ARCHIVED (\(archivedChannels.count))")
                        .font(BuddiesTheme.sectionLabelFont)
                        .tracking(0.85)
                        .foregroundStyle(theme.textMuted)

                    Spacer()
                }
                .padding(.horizontal, 18)
                .frame(minHeight: 32)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if showArchivedSection {
                ForEach(archivedChannels) { channel in
                    channelRow(channel, isArchived: true)
                }
            }
        }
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

    private func channelRow(_ channel: Channel, isArchived: Bool) -> some View {
        let info = ChannelFeedHelpers.publicChannelInfo(channel)
        let unreadCount = unreadCountByChannelId[channel.id] ?? 0
        let hasUnread = unreadCount > 0 || unreadThreadChannelIds.contains(channel.id)
        let requestCount = requestCountByChannelId[channel.id] ?? 0
        let isStarred = preferences.isChannelStarred(channel.id)
        let isArchiving = archivingChannelIds.contains(channel.id)

        return HStack(spacing: 6) {
            Button {
                Haptics.selection()
                onSelectChannel(channel)
            } label: {
                HStack(spacing: 12) {
                    Text("#")
                        .font(.system(size: 16, weight: hasUnread && !isArchived ? .semibold : .regular, design: .monospaced))
                        .foregroundStyle(
                            isArchived
                                ? theme.textMuted.opacity(0.5)
                                : (hasUnread ? theme.textBright : theme.textMuted.opacity(0.8))
                        )
                        .frame(width: 24)

                    Text(info.name)
                        .font(.system(size: 16, weight: hasUnread && !isArchived ? .bold : .regular))
                        .foregroundStyle(
                            isArchived
                                ? theme.textMuted.opacity(0.7)
                                : (hasUnread ? theme.textBright : theme.textMuted)
                        )
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    if isArchiving {
                        ProgressView().controlSize(.mini)
                    } else {
                        if requestCount > 0 {
                            Text("\(requestCount)")
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundStyle(theme.danger)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .frame(minWidth: 20)
                                .background(theme.dangerSoft, in: Capsule())
                                .monospacedDigit()
                                .accessibilityLabel("\(requestCount) pending requests")
                        }

                        if hasUnread && !isArchived {
                            Circle()
                                .fill(theme.primary)
                                .frame(width: 7, height: 7)
                                .accessibilityLabel("Unread activity")
                        }
                    }
                }
                .padding(.leading, 18)
                .padding(.trailing, isArchived ? 18 : 2)
                .padding(.vertical, 10)
                .frame(minHeight: 40)
                .contentShape(Rectangle())
            }
            .buttonStyle(InteractiveRowButtonStyle(cornerRadius: 8, horizontalInset: 8))

            if !isArchived {
                Button {
                    Haptics.selection()
                    preferences.toggleStarredChannel(channel.id)
                } label: {
                    Image(systemName: isStarred ? "star.fill" : "star")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(isStarred ? theme.warning : theme.textMuted.opacity(0.55))
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(InteractiveRowButtonStyle(cornerRadius: 6))
                .padding(.trailing, 8)
                .accessibilityLabel(isStarred ? "Unstar #\(info.name)" : "Star #\(info.name)")
            }
        }
        .contextMenu {
            if !isArchived {
                Button {
                    preferences.toggleStarredChannel(channel.id)
                } label: {
                    Label(isStarred ? "Unstar" : "Star", systemImage: isStarred ? "star.slash" : "star")
                }
            }

            if case .public = channel.kind {
                Button(role: isArchived ? nil : .destructive) {
                    setChannelArchived(channel, archived: !isArchived)
                } label: {
                    Label(
                        isArchived ? "Restore channel" : "Archive channel",
                        systemImage: isArchived ? "arrow.uturn.backward" : "archivebox"
                    )
                }
            }
        }
    }

    private func buddyRow(_ buddy: Buddy) -> some View {
        let counts = taskCountByBuddyId[buddy.id]
        let dmRequests = dmRequestCountByBuddyId[buddy.id] ?? 0
        let isStarred = preferences.isBuddyStarred(buddy.id)
        let isWaking = wakingBuddyIds.contains(buddy.id)
        let justWoke = wokenBuddyIds.contains(buddy.id)
        let wakeError = wakeErrorByBuddyId[buddy.id]

        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 2) {
                Button {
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

                        if dmRequests > 0 {
                            Text("\(dmRequests)")
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundStyle(theme.danger)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .frame(minWidth: 20)
                                .background(theme.dangerSoft, in: Capsule())
                                .monospacedDigit()
                                .accessibilityLabel("\(dmRequests) pending DM requests")
                        } else if let counts, counts.blocked > 0 {
                            Text("\(counts.blocked)")
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundStyle(theme.danger)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .frame(minWidth: 20)
                                .background(theme.dangerSoft, in: Capsule())
                                .monospacedDigit()
                                .accessibilityLabel("\(counts.blocked) blocked tasks")
                        } else if let counts, counts.open > 0 {
                            Text("\(counts.open)")
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundStyle(theme.textMuted)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .frame(minWidth: 20)
                                .background(theme.rawTextBright.withAlpha(0.06).color, in: Capsule())
                                .monospacedDigit()
                                .accessibilityLabel("\(counts.open) open tasks")
                        }
                    }
                    .padding(.leading, 18)
                    .padding(.trailing, 4)
                    .padding(.vertical, 8)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(InteractiveRowButtonStyle(cornerRadius: 8, horizontalInset: 8))

                HStack(spacing: 0) {
                    Button {
                        wakeBuddy(buddy)
                    } label: {
                        Group {
                            if isWaking {
                                ProgressView().controlSize(.mini)
                            } else if justWoke {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 11, weight: .bold))
                                    .foregroundStyle(theme.success)
                            } else {
                                Image(systemName: "bell")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(theme.textMuted)
                            }
                        }
                        .frame(width: 28, height: 32)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(InteractiveRowButtonStyle(cornerRadius: 6))
                    .disabled(isWaking)
                    .accessibilityLabel("Wake \(buddy.name)")

                    Button {
                        Haptics.selection()
                        preferences.toggleStarredBuddy(buddy.id)
                    } label: {
                        Image(systemName: isStarred ? "star.fill" : "star")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(isStarred ? theme.warning : theme.textMuted.opacity(0.55))
                            .frame(width: 28, height: 32)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(InteractiveRowButtonStyle(cornerRadius: 6))
                    .accessibilityLabel(isStarred ? "Unstar \(buddy.name)" : "Star \(buddy.name)")

                    Button {
                        Haptics.selection()
                        openDestination(.buddyWorkers(id: buddy.id))
                    } label: {
                        Image(systemName: "cpu")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(theme.textMuted)
                            .frame(width: 28, height: 32)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(InteractiveRowButtonStyle(cornerRadius: 6))
                    .accessibilityLabel("\(buddy.name) workers")
                }
                .padding(.trailing, 8)
            }

            if let wakeError {
                Text(wakeError)
                    .font(.caption2)
                    .foregroundStyle(theme.danger)
                    .padding(.horizontal, 18)
                    .padding(.bottom, 4)
            }
        }
        .contextMenu {
            Button {
                Haptics.selection()
                onOpenBuddyDM(buddy)
            } label: {
                Label("Open DM", systemImage: "bubble.left")
            }

            Button {
                Haptics.selection()
                openDestination(.directMessages(buddyId: buddy.id))
            } label: {
                Label("Start fresh DM", systemImage: "square.and.pencil")
            }

            Button {
                Haptics.selection()
                openDestination(.buddy(id: buddy.id))
            } label: {
                Label("Profile", systemImage: "person.crop.circle")
            }

            Button {
                Haptics.selection()
                openDestination(.buddyWorkers(id: buddy.id))
            } label: {
                Label("Workers", systemImage: "cpu")
            }

            Button {
                wakeBuddy(buddy)
            } label: {
                Label("Wake", systemImage: "bell")
            }

            Button {
                preferences.toggleStarredBuddy(buddy.id)
            } label: {
                Label(isStarred ? "Unstar" : "Star", systemImage: isStarred ? "star.slash" : "star")
            }

            Divider()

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

    // MARK: - Create Channel Sheet (Purpose Required)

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
                        Text("PURPOSE (REQUIRED)")
                            .font(BuddiesTheme.sectionLabelFont)
                            .tracking(0.8)
                            .foregroundStyle(theme.textMuted)

                        TextField("What is this channel for?", text: $newChannelPurpose, axis: .vertical)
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
        .disabled(sanitizedNewChannelName.isEmpty || sanitizedNewChannelPurpose.isEmpty || isCreatingChannel)
    }

    private var sanitizedNewChannelName: String {
        newChannelName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "#"))
    }

    private var sanitizedNewChannelPurpose: String {
        newChannelPurpose.trimmingCharacters(in: .whitespacesAndNewlines)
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
        let purpose = sanitizedNewChannelPurpose
        guard !name.isEmpty, !purpose.isEmpty else {
            createError = "Channel name and purpose are required."
            return
        }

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

    private func setChannelArchived(_ channel: Channel, archived: Bool) {
        guard let client = connection.httpClient, let workspaceId = activeWorkspaceId else { return }
        archivingChannelIds.insert(channel.id)
        railError = nil
        Task {
            defer { archivingChannelIds.remove(channel.id) }
            do {
                _ = try await client.archiveChannel(channelId: channel.id, archived: archived)
                Haptics.notification(.success)
                await loadChannelsIncludingArchived(workspaceId: workspaceId)
            } catch {
                railError = error.localizedDescription
                Haptics.notification(.error)
            }
        }
    }

    private func wakeBuddy(_ buddy: Buddy) {
        guard let client = connection.httpClient, !wakingBuddyIds.contains(buddy.id) else { return }
        wakingBuddyIds.insert(buddy.id)
        wokenBuddyIds.remove(buddy.id)
        wakeErrorByBuddyId.removeValue(forKey: buddy.id)
        Haptics.impact(.light)

        Task {
            defer { wakingBuddyIds.remove(buddy.id) }
            do {
                _ = try await client.wakeBuddy(buddyId: buddy.id)
                wokenBuddyIds.insert(buddy.id)
                Haptics.notification(.success)
                try? await Task.sleep(for: .seconds(3))
                wokenBuddyIds.remove(buddy.id)
            } catch {
                wakeErrorByBuddyId[buddy.id] = error.localizedDescription
                Haptics.notification(.error)
            }
        }
    }

    private func loadWorkspaceData() async {
        guard let workspaceId = activeWorkspaceId else { return }
        isLoading = true
        defer { isLoading = false }
        async let channels: Void = loadChannelsIncludingArchived(workspaceId: workspaceId)
        async let threads: Void = connection.channelsStore.loadFollowedThreads(.project(workspaceId))
        async let inbox: Void = loadInbox(workspaceId: workspaceId)
        _ = await (channels, threads, inbox)
    }

    private func loadChannelsIncludingArchived(workspaceId: String) async {
        await connection.channelsStore.loadChannels(workspaceId: workspaceId)
        guard let client = connection.httpClient else { return }
        if let all = try? await client.fetchChannels(workspaceId: workspaceId, includeArchived: true),
           activeWorkspaceId == workspaceId {
            archivedChannels = all.filter { channel in
                guard channel.archivedAt != nil else { return false }
                if case .public = channel.kind { return true }
                return false
            }
        }
    }

    private func loadInbox(workspaceId: String) async {
        guard let client = connection.httpClient else { return }
        if let fetched = try? await WorkspaceWave2API.fetchInbox(client: client, workspaceId: workspaceId),
           activeWorkspaceId == workspaceId {
            workspaceInbox = fetched
        }
    }

    private func refreshAll() async {
        async let overview: Void = connection.refreshOverview()
        async let unread: Void = connection.refreshUnread()
        _ = await (overview, unread)
        if let workspaceId = activeWorkspaceId {
            async let channels: Void = loadChannelsIncludingArchived(workspaceId: workspaceId)
            async let threads: Void = connection.channelsStore.loadFollowedThreads(.project(workspaceId))
            async let inbox: Void = loadInbox(workspaceId: workspaceId)
            _ = await (channels, threads, inbox)
        }
    }
}
