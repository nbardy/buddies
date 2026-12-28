import BuddiesCore
import BuddiesVoice
import BuddiesWire
import SwiftUI

/// Desktop-unified Channels rail (`ChannelBrowser.css` / `channels@phone.png`):
/// deep `--pane-base` canvas, clean full-bleed rows with rounded inset highlights,
/// glowing Workspace emblem switcher, bold-bright unread vs muted-read channels,
/// and glowing bioluminescent Buddy sigils with quick actions.
public struct ChannelListView: View {
    private enum BuddyWebTab: String, Identifiable {
        case memory
        case schedules

        var id: String { rawValue }

        var titleSuffix: String {
            switch self {
            case .memory: "Memory"
            case .schedules: "Schedules"
            }
        }

        func path(for buddyId: String) -> String {
            let encoded = buddyId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? buddyId
            switch self {
            case .memory: return "/buddies/\(encoded)/memory"
            case .schedules: return "/buddies/\(encoded)/schedules"
            }
        }
    }

    private struct BuddyWebSheet: Identifiable {
        let id = UUID()
        let buddyName: String
        let tab: BuddyWebTab
        let url: URL
    }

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
    @State private var activeWebSheet: BuddyWebSheet?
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

    private var rowHoverColor: Color {
        theme.rawTextBright.withAlpha(0.05).color
    }

    private var rowPressColor: Color {
        theme.rawTextBright.withAlpha(0.09).color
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
        }
        #else
        .toolbar {
            ToolbarItem(placement: .navigation) {
                workspaceSwitcherMenu
            }
        }
        #endif
        .task(id: activeWorkspaceId) {
            await loadWorkspaceData()
        }
        .sheet(isPresented: $showCreateChannelSheet) {
            createChannelSheet
        }
        .sheet(item: $activeWebSheet) { item in
            WebFallbackSheet(
                title: "\(item.buddyName) · \(item.tab.titleSuffix)",
                url: item.url,
                authToken: connection.activeProfile?.token,
                sessionCookie: connection.activeProfile?.cookieHeader
            )
            .environment(\.buddiesTheme, theme)
            .preferredColorScheme(theme.colorScheme)
            .tint(theme.primary)
        }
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
                .buttonStyle(RailIconButtonStyle(highlight: rowPressColor, hoverHighlight: rowHoverColor))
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
                    Text("\(totalUnreadThreads)")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .frame(minWidth: 20)
                        .background(theme.danger, in: Capsule())
                        .monospacedDigit()
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .frame(minHeight: 42)
            .contentShape(Rectangle())
        }
        .buttonStyle(RailRowButtonStyle(pressHighlight: rowPressColor, hoverHighlight: rowHoverColor))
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
        .buttonStyle(RailRowButtonStyle(pressHighlight: rowPressColor, hoverHighlight: rowHoverColor))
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
        .buttonStyle(RailRowButtonStyle(pressHighlight: rowPressColor, hoverHighlight: rowHoverColor))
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
        guard let url = connection.authenticatedWebURL(forPath: tab.path(for: buddy.id)) else {
            connection.channelsStore.lastError = "Could not build web URL for \(buddy.name)."
            return
        }
        activeWebSheet = BuddyWebSheet(buddyName: buddy.name, tab: tab, url: url)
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

// MARK: - Rail Button Styles

private struct RailRowButtonStyle: ButtonStyle {
    let pressHighlight: Color
    let hoverHighlight: Color

    func makeBody(configuration: Configuration) -> some View {
        RailRowHighlightContainer(
            configuration: configuration,
            pressHighlight: pressHighlight,
            hoverHighlight: hoverHighlight
        )
    }
}

private struct RailRowHighlightContainer: View {
    let configuration: ButtonStyleConfiguration
    let pressHighlight: Color
    let hoverHighlight: Color

    @State private var isHovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        let fill: Color = configuration.isPressed
            ? pressHighlight
            : (isHovered ? hoverHighlight : .clear)

        configuration.label
            .background {
                shape
                    .fill(fill)
                    .padding(.horizontal, 8)
            }
            .onHover { hovering in
                isHovered = hovering
            }
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
            .animation(.easeOut(duration: 0.12), value: isHovered)
    }
}

private struct RailIconButtonStyle: ButtonStyle {
    let highlight: Color
    let hoverHighlight: Color

    func makeBody(configuration: Configuration) -> some View {
        RailIconHighlightContainer(
            configuration: configuration,
            highlight: highlight,
            hoverHighlight: hoverHighlight
        )
    }
}

private struct RailIconHighlightContainer: View {
    let configuration: ButtonStyleConfiguration
    let highlight: Color
    let hoverHighlight: Color

    @State private var isHovered = false

    var body: some View {
        let fill: Color = configuration.isPressed
            ? highlight
            : (isHovered ? hoverHighlight : .clear)

        configuration.label
            .background {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(fill)
                    .frame(width: 28, height: 28)
            }
            .onHover { hovering in
                isHovered = hovering
            }
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
            .animation(.easeOut(duration: 0.12), value: isHovered)
    }
}
