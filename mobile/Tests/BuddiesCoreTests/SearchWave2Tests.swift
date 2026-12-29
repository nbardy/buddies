@testable import BuddiesCore
import BuddiesWire
import Foundation
import os
import Testing

@Suite("Wave-2 Global Search & Excerpts")
struct SearchWave2Tests {
    // MARK: - SearchExcerptBuilder

    @Test("Context window centers around a deep match with clean word-boundary ellipses")
    func excerptWindowCentersAroundMatch() {
        let prefix = String(repeating: "alpha beta gamma delta epsilon ", count: 14)
        let suffix = String(repeating: "omega sigma theta lambda kappa ", count: 14)
        let text = prefix + "targetedCheckpointValue " + suffix

        let excerpt = SearchExcerptBuilder.build(text: text, query: "targetedCheckpoint", maxLength: 240)

        #expect(excerpt.wasTrimmedLeading == true)
        #expect(excerpt.wasTrimmedTrailing == true)
        #expect(excerpt.text.hasPrefix("…"))
        #expect(excerpt.text.hasSuffix("…"))
        #expect(excerpt.text.contains("targetedCheckpointValue"))
        #expect(excerpt.matchedSubstrings == ["targetedCheckpointValue"])
        #expect(excerpt.text.count <= 246)
    }

    @Test("Stem and prefix highlighting matches inflected forms case-insensitively")
    func excerptStemAndPrefixHighlights() {
        let text = "We posted updates about posting schedules and Marketing campaigns for every market."
        let excerpt = SearchExcerptBuilder.build(text: text, query: "posts markets", maxLength: 240)

        let matched = excerpt.matchedSubstrings.map { $0.lowercased() }
        #expect(matched == ["posted", "posting", "marketing", "market"])
    }

    @Test("searchTerms ignores OR, @author, -exclusions, quotes, and single-char tokens")
    func searchTermsFiltering() {
        let terms = SearchExcerptBuilder.searchTerms(from: #"OR @alice -draft "release" a notes"#)
        #expect(terms == ["release", "notes"])
        #expect(SearchExcerptBuilder.stem("ran") == "ran")
        #expect(SearchExcerptBuilder.stem("posts") == "post")
        #expect(SearchExcerptBuilder.stem("marketing") == "market")
    }

    @Test("Special punctuation queries never crash or produce invalid ranges")
    func excerptHandlesPunctuationQueries() {
        let text = "Upgraded c++ toolchain and [release] build check."
        let excerpt = SearchExcerptBuilder.build(text: text, query: "c++ [release]", maxLength: 240)
        #expect(excerpt.text == text)
        for range in excerpt.highlightRanges {
            #expect(range.lowerBound >= excerpt.text.startIndex)
            #expect(range.upperBound <= excerpt.text.endIndex)
            #expect(range.lowerBound < range.upperBound)
        }
    }

    @Test("Empty text returns empty excerpt and no-match keeps leading window")
    func excerptEmptyAndNoMatch() {
        let empty = SearchExcerptBuilder.build(text: "   \n  ", query: "hello")
        #expect(empty.text.isEmpty)
        #expect(empty.highlightRanges.isEmpty)

        let longText = String(repeating: "word ", count: 80)
        let noMatch = SearchExcerptBuilder.build(text: longText, query: "nonexistent", maxLength: 100)
        #expect(noMatch.highlightRanges.isEmpty)
        #expect(noMatch.wasTrimmedLeading == false)
        #expect(noMatch.wasTrimmedTrailing == true)
        #expect(noMatch.text.hasSuffix("…"))
    }

    // MARK: - Minimum Length Gating & 400 Mapping

    @Test("Single-character query sets hint and never sends HTTP request")
    @MainActor
    func singleCharQueryDoesNotFireRequest() async throws {
        let host = "search-min-\(UUID().uuidString.lowercased()).buddies.local"
        let baseURL = try #require(URL(string: "https://\(host)"))
        let requestCount = OSAllocatedUnfairLock<Int>(initialState: 0)

        let session = CoreMockURLProtocol.makeSession(host: host) { request in
            requestCount.withLock { $0 += 1 }
            let response = HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!
            return (response, Data(#"{"error":"too short"}"#.utf8))
        }
        defer {
            session.finishTasksAndInvalidate()
            CoreMockURLProtocol.unregister(host: host)
        }

        let client = BuddiesHTTPClient(baseURL: baseURL, session: session)
        let store = SearchStore(debounceDuration: .milliseconds(20))
        store.attach(httpClient: client)

        store.search(query: "a", workspaceId: "ws_1")
        #expect(store.needsMoreCharacters == true)
        #expect(store.isSearching == false)
        #expect(store.errorMessage == nil)

        try await Task.sleep(for: .milliseconds(60))
        #expect(requestCount.withLock { $0 } == 0)

        // Global search with 1 char also stays local only.
        let conv = ConversationRow(
            id: "conv_alpha",
            kind: .chat,
            provider: "claude",
            cwd: "/Users/me/alpha",
            label: "Alpha chat",
            createdAt: 100,
            activityAt: 200,
            messageCount: 3
        )
        store.searchGlobal(
            query: "a",
            workspaceId: "ws_1",
            workspaces: [],
            conversationRows: [conv]
        )
        #expect(store.needsMoreCharacters == true)
        #expect(store.conversationHits.count == 1)
        #expect(store.buddyHits.isEmpty)
        try await Task.sleep(for: .milliseconds(60))
        #expect(requestCount.withLock { $0 } == 0)
    }

    @Test("HTTP 400 validation errors are mapped to clean human copy")
    @MainActor
    func badRequestErrorMapping() {
        let error = BuddiesHTTPError.badRequest("[invalid] invalid: search text: no Buddy named ghost")
        #expect(SearchStore.humanErrorMessage(for: error) == "no Buddy named ghost")
    }

    // MARK: - Deep /api/search Decoding & Global Search

    @Test("Decodes exact /api/search JSON shape and groups hits newest conversation first")
    func decodeAndGroupDeepSearchResponse() throws {
        let json = """
        {
          "query": "deploy",
          "results": [
            {
              "conversationId": "conv_old",
              "messageIndex": 4,
              "role": "user",
              "snippet": "ready to deploy yesterday",
              "workingDirectory": "/Users/me/repo-a",
              "timestamp": "2026-12-27T10:00:00.000Z"
            },
            {
              "conversationId": "conv_new",
              "messageIndex": 12,
              "role": "assistant",
              "snippet": "deploy finished cleanly",
              "workingDirectory": "/Users/me/repo-b",
              "timestamp": "2026-12-29T08:00:00.000Z"
            },
            {
              "conversationId": "conv_new",
              "messageIndex": 10,
              "role": "user",
              "snippet": "please deploy now",
              "workingDirectory": "/Users/me/repo-b",
              "timestamp": "2026-12-29T07:55:00.000Z"
            }
          ]
        }
        """

        let decoded = try BuddiesDateCoding.makeDecoder().decode(
            SearchHistoryResponse.self,
            from: Data(json.utf8)
        )
        #expect(decoded.query == "deploy")
        #expect(decoded.results.count == 3)

        let groups = SearchHistoryGroup.group(decoded.results)
        #expect(groups.count == 2)
        #expect(groups[0].conversationId == "conv_new")
        #expect(groups[0].hits.count == 2)
        #expect(groups[1].conversationId == "conv_old")
        #expect(groups[1].hits.count == 1)
    }

    @Test("searchGlobal calls workspace search and /api/search with limit=50 and filterDirectory")
    @MainActor
    func searchGlobalIntegration() async throws {
        let host = "search-global-\(UUID().uuidString.lowercased()).buddies.local"
        let baseURL = try #require(URL(string: "https://\(host)"))
        let recorded = OSAllocatedUnfairLock<[String]>(initialState: [])

        let session = CoreMockURLProtocol.makeSession(host: host) { request in
            let pathAndQuery = request.url!.path + (request.url!.query.map { "?\($0)" } ?? "")
            recorded.withLock { $0.append(pathAndQuery) }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            if request.url!.path == "/api/search" {
                let body = """
                {
                  "query": "rocket",
                  "results": [
                    {
                      "conversationId": "conv_1",
                      "messageIndex": 7,
                      "role": "assistant",
                      "snippet": "rocket launch sequence armed",
                      "workingDirectory": "/Users/me/rocket",
                      "timestamp": "2026-12-29T08:00:00.000Z"
                    }
                  ]
                }
                """
                return (response, Data(body.utf8))
            }
            return (response, Data(#"{"channels":[],"posts":[]}"#.utf8))
        }
        defer {
            session.finishTasksAndInvalidate()
            CoreMockURLProtocol.unregister(host: host)
        }

        let client = BuddiesHTTPClient(baseURL: baseURL, session: session)
        let store = SearchStore(debounceDuration: .milliseconds(25))
        store.attach(httpClient: client)

        let activeBuddy = Buddy(
            id: "b_active",
            workspaceId: "ws_1",
            slug: "rocket-lead",
            name: "Nova",
            role: "Rocket systems architect",
            status: .active,
            maxActiveRuns: 2,
            createdAt: "2026-12-01T00:00:00Z"
        )
        let archivedBuddy = Buddy(
            id: "b_archived",
            workspaceId: "ws_1",
            slug: "old-rocket",
            name: "Old Nova",
            role: "Archived rocket lead",
            status: .archived,
            maxActiveRuns: 1,
            createdAt: "2026-11-01T00:00:00Z"
        )
        let roster = WorkspaceRoster(
            id: "ws_1",
            name: "Propulsion",
            rootPath: "/Users/me/rocket",
            createdAt: "2026-11-01T00:00:00Z",
            buddies: [activeBuddy, archivedBuddy],
            taskCounts: []
        )
        let matchingConv = ConversationRow(
            id: "conv_1",
            kind: .chat,
            provider: "codex",
            cwd: "/Users/me/rocket",
            label: "Rocket checklist",
            createdAt: 100,
            activityAt: 500,
            messageCount: 12
        )
        let otherConv = ConversationRow(
            id: "conv_2",
            kind: .chat,
            provider: "claude",
            cwd: "/Users/me/other",
            label: "Rocket notes elsewhere",
            createdAt: 100,
            activityAt: 400,
            messageCount: 4
        )

        // Unscoped global search finds active buddy (not archived) + both conversations.
        store.searchGlobal(
            query: "rocket",
            workspaceId: "ws_1",
            workspaces: [roster],
            conversationRows: [matchingConv, otherConv]
        )
        for _ in 0..<40 {
            if !store.isSearching && !store.isSearchingHistory { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(store.buddyHits.map(\.buddy.id) == ["b_active"])
        #expect(store.conversationHits.map(\.id) == ["conv_1", "conv_2"])
        #expect(store.historyGroups.count == 1)
        #expect(store.historyGroups[0].conversationId == "conv_1")
        #expect(recorded.withLock { $0 }.contains { $0.hasPrefix("/api/search?") && $0.contains("limit=50") })

        // Scoped directory search hides buddies and filters conversations + passes filterDirectory.
        recorded.withLock { $0.removeAll() }
        store.searchGlobal(
            query: "rocket",
            workspaceId: "ws_1",
            workspaces: [roster],
            conversationRows: [matchingConv, otherConv],
            filterDirectory: "/Users/me/rocket"
        )
        for _ in 0..<40 {
            if !store.isSearching && !store.isSearchingHistory { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(store.buddyHits.isEmpty)
        #expect(store.conversationHits.map(\.id) == ["conv_1"])
        #expect(recorded.withLock { $0 }.contains {
            $0.hasPrefix("/api/search?") && $0.contains("filterDirectory=") && $0.contains("limit=50")
        })

        store.clear()
        #expect(store.buddyHits.isEmpty)
        #expect(store.conversationHits.isEmpty)
        #expect(store.historyGroups.isEmpty)
        #expect(store.historyHits.isEmpty)
        #expect(store.filterDirectory == nil)
        #expect(store.needsMoreCharacters == false)
    }
}
