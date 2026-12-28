import BuddiesWire
import Foundation
import Observation

/// Debounced search across the active Buddy workspace and global conversations.
@MainActor
@Observable
public final class SearchStore {
    public var query: String = ""
    public private(set) var workspaceResults: SearchResults?
    public private(set) var conversationHits: [GlobalSearchHit] = []
    public private(set) var isSearching: Bool = false
    public private(set) var errorMessage: String?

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

    public func search(query: String, workspaceId: String?) {
        self.query = query
        searchTask?.cancel()
        searchTask = nil
        searchGeneration &+= 1
        let generation = searchGeneration

        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            workspaceResults = nil
            conversationHits = []
            isSearching = false
            errorMessage = nil
            return
        }

        guard let client = httpClient else {
            workspaceResults = nil
            conversationHits = []
            isSearching = false
            errorMessage = nil
            return
        }

        let targetWorkspaceId = workspaceId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveWorkspaceId = (targetWorkspaceId?.isEmpty == false) ? targetWorkspaceId : nil
        let debounce = debounceDuration

        isSearching = true
        errorMessage = nil

        searchTask = Task { [weak self] in
            do {
                try await Task.sleep(for: debounce)
            } catch {
                return
            }

            guard !Task.isCancelled else { return }

            async let workspaceOutcome: Result<SearchResults?, Error> = Self.performWorkspaceSearch(
                client: client,
                workspaceId: effectiveWorkspaceId,
                query: trimmed
            )
            async let conversationsOutcome: Result<GlobalSearchResponse, Error> = Self.performConversationSearch(
                client: client,
                query: trimmed
            )

            let (wsResult, convResult) = await (workspaceOutcome, conversationsOutcome)
            guard !Task.isCancelled, let self, self.searchGeneration == generation else {
                return
            }

            var errors: [String] = []

            switch wsResult {
            case .success(let value):
                self.workspaceResults = value
            case .failure(let error):
                self.workspaceResults = nil
                errors.append(error.localizedDescription)
            }

            switch convResult {
            case .success(let response):
                self.conversationHits = response.results
            case .failure(let error):
                self.conversationHits = []
                errors.append(error.localizedDescription)
            }

            self.errorMessage = errors.isEmpty ? nil : errors.joined(separator: " ")
            self.isSearching = false
            self.searchTask = nil
        }
    }

    public func clear() {
        searchTask?.cancel()
        searchTask = nil
        searchGeneration &+= 1
        query = ""
        workspaceResults = nil
        conversationHits = []
        isSearching = false
        errorMessage = nil
    }

    private static func performWorkspaceSearch(
        client: BuddiesHTTPClient,
        workspaceId: String?,
        query: String
    ) async -> Result<SearchResults?, Error> {
        guard let workspaceId else {
            return .success(nil)
        }
        do {
            return .success(try await client.searchWorkspace(workspaceId: workspaceId, query: query))
        } catch {
            return .failure(error)
        }
    }

    private static func performConversationSearch(
        client: BuddiesHTTPClient,
        query: String
    ) async -> Result<GlobalSearchResponse, Error> {
        do {
            return .success(try await client.searchConversations(query: query))
        } catch {
            return .failure(error)
        }
    }
}
