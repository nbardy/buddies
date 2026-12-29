import BuddiesCore
import BuddiesVoice
import BuddiesWire
import SwiftUI

/// Standalone filterable list for `/chats` (Active) and `/done` (Done) conversations.
public struct ConversationsListView: View {
    @Environment(\.buddiesTheme) private var theme

    private let connection: AppConnectionStore
    private let voice: VoiceCoordinator

    @State private var showDone: Bool
    @State private var searchText: String = ""
    @State private var seenMessageCounts: [String: Int]
    @State private var actionError: String?

    private static let seenDefaultsKey = "buddies.conversations.seenMessageCounts"

    public init(
        showDone: Bool = false,
        connection: AppConnectionStore,
        voice: VoiceCoordinator
    ) {
        self.connection = connection
        self.voice = voice
        self._showDone = State(initialValue: showDone)
        self._seenMessageCounts = State(initialValue: Self.loadSeenCounts())
    }

    private var store: ConversationsStore {
        connection.conversationsStore
    }

    private var filteredRows: [ConversationRow] {
        let needle = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let archivedIds = connection.archivedBuddyIds

        return store.rows
            .filter { row in
                if row.done != showDone {
                    return false
                }
                if case let .buddy(buddyId, _, _) = row.kind, archivedIds.contains(buddyId) {
                    return false
                }
                guard !needle.isEmpty else { return true }
                return row.label.lowercased().contains(needle)
                    || row.cwd.lowercased().contains(needle)
                    || row.id.lowercased().contains(needle)
                    || row.provider.lowercased().contains(needle)
            }
            .sorted { lhs, rhs in
                if lhs.activityAt != rhs.activityAt {
                    return lhs.activityAt > rhs.activityAt
                }
                return lhs.id < rhs.id
            }
    }

    public var body: some View {
        VStack(spacing: 0) {
            filterPicker

            if let error = actionError ?? store.lastError {
                InlineErrorCard(message: error, retryTitle: "Dismiss") {
                    actionError = nil
                    store.lastError = nil
                }
            }

            contentList
        }
        .buddiesPane(.center)
        .navigationTitle(showDone ? "Done" : "Chats")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.large)
        #endif
        .searchable(text: $searchText, prompt: "Search conversations")
        .onAppear {
            seenMessageCounts = Self.loadSeenCounts()
        }
    }

    // MARK: - Segmented Filter

    private var filterPicker: some View {
        Picker("Conversation Filter", selection: $showDone) {
            Text("Active").tag(false)
            Text("Done").tag(true)
        }
        .pickerStyle(.segmented)
        .padding(.horizontal, BuddiesTheme.Spacing.lg)
        .padding(.vertical, BuddiesTheme.Spacing.sm)
    }

    // MARK: - List Body

    @ViewBuilder
    private var contentList: some View {
        if filteredRows.isEmpty {
            ScrollView {
                EmptyStateView(
                    icon: showDone ? "checkmark.circle" : "bubble.left.and.bubble.right",
                    title: emptyTitle,
                    message: emptyMessage
                )
                .padding(.top, BuddiesTheme.Spacing.xl)
                .frame(maxWidth: 760)
                .frame(maxWidth: .infinity)

                if store.hasMore {
                    loadOlderButton
                        .padding(.top, BuddiesTheme.Spacing.md)
                }
            }
        } else {
            List {
                ForEach(filteredRows) { row in
                    let hasNew = Self.hasUnseenAfter(seenCount: seenMessageCounts[row.id], totalMessages: row.messageCount)
                    NavigationLink {
                        ConversationDetailView(
                            conversationId: row.id,
                            connection: connection,
                            voice: voice
                        )
                        .onAppear {
                            markSeen(row)
                        }
                    } label: {
                        ConversationListRowView(
                            row: row,
                            hasNewBadge: hasNew
                        )
                    }
                    .listRowBackground(Color.clear)
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        Button {
                            toggleDone(for: row)
                        } label: {
                            Label(
                                row.done ? "Reopen" : "Done",
                                systemImage: row.done ? "arrow.uturn.backward" : "checkmark"
                            )
                        }
                        .tint(row.done ? theme.primary : theme.success)
                    }
                }

                if store.hasMore {
                    loadOlderButton
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
        }
    }

    private var loadOlderButton: some View {
        Button {
            Task {
                await store.loadMoreRows()
            }
        } label: {
            HStack(spacing: 8) {
                if store.isLoadingMore {
                    ProgressView()
                        .controlSize(.small)
                }
                Text(store.isLoadingMore ? "Loading older…" : "Load older")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(theme.textSecondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
        }
        .buttonStyle(.plain)
        .disabled(store.isLoadingMore)
    }

    private var emptyTitle: String {
        if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "No Matching Conversations"
        }
        return showDone ? "No Completed Conversations" : "No Active Conversations"
    }

    private var emptyMessage: String {
        if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Try a different keyword or switch between Active and Done."
        }
        return showDone
            ? "Conversations marked done will appear here."
            : "Active conversations on this server will appear here."
    }

    // MARK: - Actions & Device-Local NEW Badge

    private func toggleDone(for row: ConversationRow) {
        Haptics.impact(.light)
        Task {
            do {
                try await store.setDone(conversationId: row.id, done: !row.done)
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    private func markSeen(_ row: ConversationRow) {
        guard seenMessageCounts[row.id] != row.messageCount else { return }
        seenMessageCounts[row.id] = row.messageCount
        UserDefaults.standard.set(seenMessageCounts, forKey: Self.seenDefaultsKey)
    }

    private static func loadSeenCounts() -> [String: Int] {
        (UserDefaults.standard.dictionary(forKey: seenDefaultsKey) as? [String: Int]) ?? [:]
    }

    /// Matches `hasUnseenAfter` in `client/src/atoms/ui.ts`: no recorded index means never
    /// opened on this device, which is not shown as `NEW`.
    private static func hasUnseenAfter(seenCount: Int?, totalMessages: Int) -> Bool {
        guard totalMessages > 0, let seenCount else { return false }
        return totalMessages > seenCount
    }
}

// MARK: - Row View

private struct ConversationListRowView: View {
    @Environment(\.buddiesTheme) private var theme
    let row: ConversationRow
    let hasNewBadge: Bool

    private var displayTitle: String {
        let trimmed = row.label.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        let shortPath = shortenConversationPath(row.cwd)
        return shortPath.isEmpty ? String(row.id.prefix(8)) : shortPath
    }

    private var isActiveRun: Bool {
        row.run == .running || row.run == .streaming
    }

    private var isQueued: Bool {
        row.run == .queued
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .center, spacing: 6) {
                if isActiveRun {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(theme.success)
                } else if isQueued {
                    Circle()
                        .fill(theme.queue)
                        .frame(width: 7, height: 7)
                }

                Text(displayTitle)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(theme.textBright)
                    .lineLimit(1)

                if hasNewBadge {
                    Text("NEW")
                        .font(.system(size: 9.5, weight: .bold, design: .rounded))
                        .foregroundStyle(theme.textOnAccent)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(theme.primary, in: Capsule())
                }

                Spacer(minLength: 4)

                RelativeTimestampText(epochMillis: row.activityAt, style: .compact)
            }

            HStack(spacing: 8) {
                let shortPath = shortenConversationPath(row.cwd)
                if !shortPath.isEmpty {
                    Text(shortPath)
                        .font(.caption)
                        .foregroundStyle(theme.textSecondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Text(row.provider)
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .foregroundStyle(theme.providerColor(for: row.provider))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(theme.elevSurface2, in: Capsule())

                Text("\(row.messageCount) msg")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(theme.textMuted)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }
}

private func shortenConversationPath(_ path: String) -> String {
    let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "" }
    #if os(macOS)
    let home = NSHomeDirectory()
    if trimmed.hasPrefix(home) {
        return "~" + trimmed.dropFirst(home.count)
    }
    #endif
    let parts = trimmed.split(separator: "/")
    if parts.count >= 2, parts[0] == "Users" {
        return "~/" + parts.dropFirst(2).joined(separator: "/")
    }
    return trimmed
}
