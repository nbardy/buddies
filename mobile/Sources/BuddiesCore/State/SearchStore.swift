import BuddiesWire
import Foundation
import Observation

// MARK: - Deep History Search Wire Models (GET /api/search)

/// One deep message-history match returned by `GET /api/search`
/// (`crates/unleashd-server/src/http_core.rs`).
public struct SearchHistoryHit: Codable, Sendable, Equatable, Hashable, Identifiable {
    public let conversationId: String
    public let messageIndex: Int
    public let role: String
    public let snippet: String
    public let workingDirectory: String
    public let timestamp: String

    public init(
        conversationId: String,
        messageIndex: Int,
        role: String,
        snippet: String,
        workingDirectory: String,
        timestamp: String
    ) {
        self.conversationId = conversationId
        self.messageIndex = messageIndex
        self.role = role
        self.snippet = snippet
        self.workingDirectory = workingDirectory
        self.timestamp = timestamp
    }

    public var id: String { "\(conversationId):\(messageIndex)" }

    public var timestampDate: Date? {
        BuddiesDateCoding.parseISO8601(timestamp)
    }
}

/// Top-level response envelope from `GET /api/search`.
public struct SearchHistoryResponse: Codable, Sendable, Equatable {
    public let query: String
    public let results: [SearchHistoryHit]

    public init(query: String, results: [SearchHistoryHit]) {
        self.query = query
        self.results = results
    }
}

/// Deep message-history matches grouped by conversation, newest conversation first.
public struct SearchHistoryGroup: Sendable, Equatable, Identifiable {
    public var id: String { conversationId }
    public let conversationId: String
    public let workingDirectory: String
    public let hits: [SearchHistoryHit]
    public let latestDate: Date?

    public init(
        conversationId: String,
        workingDirectory: String,
        hits: [SearchHistoryHit],
        latestDate: Date?
    ) {
        self.conversationId = conversationId
        self.workingDirectory = workingDirectory
        self.hits = hits
        self.latestDate = latestDate
    }

    public static func group(_ hits: [SearchHistoryHit]) -> [SearchHistoryGroup] {
        var order: [String] = []
        var grouped: [String: (cwd: String, hits: [SearchHistoryHit], latest: Date?)] = [:]

        for hit in hits {
            let date = hit.timestampDate
            if var existing = grouped[hit.conversationId] {
                existing.hits.append(hit)
                if let date, existing.latest == nil || date > existing.latest! {
                    existing.latest = date
                }
                if existing.cwd.isEmpty && !hit.workingDirectory.isEmpty {
                    existing.cwd = hit.workingDirectory
                }
                grouped[hit.conversationId] = existing
            } else {
                order.append(hit.conversationId)
                grouped[hit.conversationId] = (hit.workingDirectory, [hit], date)
            }
        }

        let groups = order.compactMap { id -> SearchHistoryGroup? in
            guard let entry = grouped[id] else { return nil }
            return SearchHistoryGroup(
                conversationId: id,
                workingDirectory: entry.cwd,
                hits: entry.hits,
                latestDate: entry.latest
            )
        }

        return groups.sorted { lhs, rhs in
            switch (lhs.latestDate, rhs.latestDate) {
            case let (l?, r?) where l != r:
                return l > r
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            default:
                return lhs.conversationId < rhs.conversationId
            }
        }
    }
}

/// Client-side directory match for a Buddy across all workspaces.
public struct BuddySearchHit: Sendable, Equatable, Identifiable {
    public var id: String { buddy.id }
    public let buddy: Buddy
    public let workspaceId: String
    public let workspaceName: String

    public init(buddy: Buddy, workspaceId: String, workspaceName: String) {
        self.buddy = buddy
        self.workspaceId = workspaceId
        self.workspaceName = workspaceName
    }
}

// MARK: - HTTP Client Extension

extension BuddiesHTTPClient {
    /// Deep message-history search across conversations (`GET /api/search?q=...&limit=50`).
    public func searchHistory(
        query: String,
        limit: Int = SearchStore.defaultResultLimit,
        filterDirectory: String? = nil
    ) async throws -> SearchHistoryResponse {
        var items = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "limit", value: String(max(1, min(limit, 200))))
        ]
        if let dir = filterDirectory?.trimmingCharacters(in: .whitespacesAndNewlines), !dir.isEmpty {
            items.append(URLQueryItem(name: "filterDirectory", value: dir))
        }
        return try await get("/api/search", queryItems: items)
    }
}

// MARK: - SearchStore

/// Debounced global and workspace search over Buddies, channels, posts, local conversations,
/// and deep message history (`GET /api/search`).
@MainActor
@Observable
public final class SearchStore {
    public static let minimumQueryLength = 2
    public nonisolated static let defaultResultLimit = 50
    public static let defaultRecentConversationLimit = 20

    public var query: String = ""
    public private(set) var workspaceResults: SearchResults?
    public private(set) var isSearching: Bool = false
    public private(set) var errorMessage: String?

    /// True when the user typed a non-empty query shorter than `minimumQueryLength`.
    public private(set) var needsMoreCharacters: Bool = false
    public private(set) var buddyHits: [BuddySearchHit] = []
    public private(set) var conversationHits: [ConversationRow] = []
    public private(set) var historyHits: [SearchHistoryHit] = []
    public private(set) var historyGroups: [SearchHistoryGroup] = []
    public private(set) var isSearchingHistory: Bool = false
    public private(set) var historyErrorMessage: String?
    public private(set) var filterDirectory: String?

    @ObservationIgnored private var httpClient: BuddiesHTTPClient?
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var searchGeneration: UInt64 = 0
    @ObservationIgnored private let debounceDuration: Duration

    public init(debounceDuration: Duration = .milliseconds(250)) {
        self.debounceDuration = debounceDuration
    }

    public func attach(httpClient: BuddiesHTTPClient?) {
        self.httpClient = httpClient
        if httpClient == nil {
            clear()
        }
    }

    /// Workspace-only channel and post search (enforces `minimumQueryLength`).
    public func search(query: String, workspaceId: String?) {
        self.query = query
        cancelInFlight()
        let generation = searchGeneration

        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        workspaceResults = nil
        errorMessage = nil
        historyErrorMessage = nil

        guard !trimmed.isEmpty else {
            needsMoreCharacters = false
            isSearching = false
            return
        }

        guard trimmed.count >= Self.minimumQueryLength else {
            needsMoreCharacters = true
            isSearching = false
            return
        }

        needsMoreCharacters = false
        guard let client = httpClient, let workspaceId, !workspaceId.isEmpty else {
            isSearching = false
            return
        }

        let debounce = debounceDuration
        isSearching = true

        searchTask = Task { [weak self] in
            do {
                try await Task.sleep(for: debounce)
            } catch {
                return
            }

            guard !Task.isCancelled else { return }

            do {
                let result = try await client.searchWorkspace(workspaceId: workspaceId, query: trimmed)
                guard !Task.isCancelled, let self, self.searchGeneration == generation else { return }
                self.workspaceResults = result
            } catch {
                guard !Task.isCancelled, let self, self.searchGeneration == generation else { return }
                self.errorMessage = Self.humanErrorMessage(for: error)
            }
            guard let self, self.searchGeneration == generation else { return }
            self.isSearching = false
            self.searchTask = nil
        }
    }

    /// Global search across Buddies directory, local/recent conversations, active workspace
    /// channels/posts, and deep message history (`GET /api/search?q=...&limit=50`).
    public func searchGlobal(
        query: String,
        workspaceId: String?,
        workspaces: [WorkspaceRoster],
        archivedBuddyIds: Set<String> = [],
        conversationRows: [ConversationRow],
        filterDirectory: String? = nil
    ) {
        self.query = query
        let normalizedFilter = Self.normalizedFilter(filterDirectory)
        self.filterDirectory = normalizedFilter
        cancelInFlight()
        let generation = searchGeneration

        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        workspaceResults = nil
        historyHits = []
        historyGroups = []
        errorMessage = nil
        historyErrorMessage = nil

        // Client-side local conversations always update immediately (including recent list when idle).
        conversationHits = Self.filterConversations(
            conversationRows,
            query: trimmed,
            filterDirectory: normalizedFilter,
            limit: Self.defaultRecentConversationLimit
        )

        guard !trimmed.isEmpty else {
            needsMoreCharacters = false
            buddyHits = []
            isSearching = false
            isSearchingHistory = false
            return
        }

        guard trimmed.count >= Self.minimumQueryLength else {
            needsMoreCharacters = true
            buddyHits = []
            isSearching = false
            isSearchingHistory = false
            return
        }

        needsMoreCharacters = false
        // Buddies directory search is unscoped across workspaces; hide when scoped to a folder
        // (matching client/src/views/search/SearchView.tsx).
        buddyHits = normalizedFilter == nil
            ? Self.filterBuddies(workspaces, archivedBuddyIds: archivedBuddyIds, query: trimmed)
            : []

        guard let client = httpClient else {
            isSearching = false
            isSearchingHistory = false
            return
        }

        let debounce = debounceDuration
        let hasWorkspace = !(workspaceId ?? "").isEmpty
        isSearching = hasWorkspace
        isSearchingHistory = true

        searchTask = Task { [weak self] in
            do {
                try await Task.sleep(for: debounce)
            } catch {
                return
            }

            guard !Task.isCancelled else { return }

            async let workspaceOutcome = Self.fetchWorkspace(
                client: client,
                workspaceId: workspaceId,
                query: trimmed
            )

            async let historyOutcome = Self.fetchHistory(
                client: client,
                query: trimmed,
                limit: Self.defaultResultLimit,
                filterDirectory: normalizedFilter
            )

            let (wsResult, histResult) = await (workspaceOutcome, historyOutcome)
            guard !Task.isCancelled, let self, self.searchGeneration == generation else { return }

            if let wsResult {
                switch wsResult {
                case .success(let results):
                    self.workspaceResults = results
                case .failure(let error):
                    self.errorMessage = Self.humanErrorMessage(for: error)
                }
            }

            switch histResult {
            case .success(let response):
                self.historyHits = response.results
                self.historyGroups = SearchHistoryGroup.group(response.results)
            case .failure(let error):
                self.historyErrorMessage = Self.humanErrorMessage(for: error)
            }

            self.isSearching = false
            self.isSearchingHistory = false
            self.searchTask = nil
        }
    }

    public func clear() {
        cancelInFlight()
        query = ""
        workspaceResults = nil
        isSearching = false
        errorMessage = nil
        needsMoreCharacters = false
        buddyHits = []
        conversationHits = []
        historyHits = []
        historyGroups = []
        isSearchingHistory = false
        historyErrorMessage = nil
        filterDirectory = nil
    }

    /// Maps server HTTP 400 validation errors to friendly owner-facing copy, matching
    /// `rejection()` in `client/src/components/buddies/ChannelSearch.tsx`.
    public static func humanErrorMessage(for error: Error) -> String {
        if case let BuddiesHTTPError.badRequest(raw) = error {
            let cleaned = stripValidationPrefix(raw)
            return cleaned.isEmpty ? "Please refine your search query and try again." : cleaned
        }
        return error.localizedDescription
    }

    // MARK: - Client-Side Filters

    public static func filterBuddies(
        _ workspaces: [WorkspaceRoster],
        archivedBuddyIds: Set<String> = [],
        query: String
    ) -> [BuddySearchHit] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return [] }

        var hits: [BuddySearchHit] = []
        for workspace in workspaces {
            for buddy in workspace.buddies {
                if buddy.isArchived || archivedBuddyIds.contains(buddy.id) {
                    continue
                }
                let haystack = [buddy.name, buddy.role, buddy.slug, workspace.name]
                    .joined(separator: " ")
                    .lowercased()
                if haystack.contains(needle) {
                    hits.append(
                        BuddySearchHit(
                            buddy: buddy,
                            workspaceId: workspace.id,
                            workspaceName: workspace.name
                        )
                    )
                }
            }
        }
        return hits
    }

    public static func filterConversations(
        _ rows: [ConversationRow],
        query: String,
        filterDirectory: String? = nil,
        limit: Int = defaultRecentConversationLimit
    ) -> [ConversationRow] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let folder = normalizedFilter(filterDirectory)

        let filtered = rows.filter { row in
            if let folder, !row.cwd.hasPrefix(folder) {
                return false
            }
            guard !needle.isEmpty else { return true }
            return row.label.lowercased().contains(needle)
                || row.cwd.lowercased().contains(needle)
                || row.id.lowercased().contains(needle)
        }

        let sorted = filtered.sorted { lhs, rhs in
            if lhs.activityAt != rhs.activityAt {
                return lhs.activityAt > rhs.activityAt
            }
            return lhs.id < rhs.id
        }

        if limit > 0 && sorted.count > limit {
            return Array(sorted.prefix(limit))
        }
        return sorted
    }

    // MARK: - Helpers

    private func cancelInFlight() {
        searchTask?.cancel()
        searchTask = nil
        searchGeneration &+= 1
    }

    private static func normalizedFilter(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func stripValidationPrefix(_ message: String) -> String {
        var result = message.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["[invalid]", "invalid:", "search text:"] {
            if result.lowercased().hasPrefix(prefix) {
                result = String(result.dropFirst(prefix.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return result
    }

    private nonisolated static func fetchWorkspace(
        client: BuddiesHTTPClient,
        workspaceId: String?,
        query: String
    ) async -> Result<SearchResults, any Error>? {
        guard let workspaceId, !workspaceId.isEmpty else { return nil }
        do {
            return .success(try await client.searchWorkspace(workspaceId: workspaceId, query: query))
        } catch {
            return .failure(error)
        }
    }

    private nonisolated static func fetchHistory(
        client: BuddiesHTTPClient,
        query: String,
        limit: Int,
        filterDirectory: String?
    ) async -> Result<SearchHistoryResponse, any Error> {
        do {
            return .success(
                try await client.searchHistory(
                    query: query,
                    limit: limit,
                    filterDirectory: filterDirectory
                )
            )
        } catch {
            return .failure(error)
        }
    }
}
