import BuddiesWire
import Foundation
import Observation

/// Debounced search for channels and posts in the active project.
@MainActor
@Observable
public final class SearchStore {
    public var query: String = ""
    public private(set) var workspaceResults: SearchResults?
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
        workspaceResults = nil
        errorMessage = nil
        guard !trimmed.isEmpty, let client = httpClient, let workspaceId, !workspaceId.isEmpty else {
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
                self.errorMessage = error.localizedDescription
            }
            guard let self else { return }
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
        isSearching = false
        errorMessage = nil
    }
}
