import BuddiesCore
import BuddiesWire
import Foundation
import os
import Testing

@Suite("Palette Sync & Preferences Resolution")
struct PaletteSyncTests {
    // MARK: - BuddiesHTTPClient Settings & Custom Palettes

    @Test("fetchSettings decodes ServerSettings from GET /api/settings")
    func fetchSettings() async throws {
        let host = "palette-get-\(UUID().uuidString.lowercased()).buddies.local"
        let baseURL = try #require(URL(string: "https://\(host)"))
        let captured = OSAllocatedUnfairLock<[(method: String, path: String, auth: String?)]>(initialState: [])

        let session = CoreMockURLProtocol.makeSession(host: host) { request in
            captured.withLock {
                $0.append((request.httpMethod ?? "", request.url!.path, request.value(forHTTPHeaderField: "Authorization")))
            }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(#"{"colorPalette":"solarized"}"#.utf8))
        }
        defer {
            session.finishTasksAndInvalidate()
            CoreMockURLProtocol.unregister(host: host)
        }

        let client = BuddiesHTTPClient(baseURL: baseURL, authToken: "tok_pal", session: session)
        let settings = try await client.fetchSettings()
        #expect(settings == ServerSettings(colorPalette: "solarized"))

        let calls = captured.withLock { $0 }
        #expect(calls.count == 1)
        #expect(calls[0].method == "GET")
        #expect(calls[0].path == "/api/settings")
        #expect(calls[0].auth == "Bearer tok_pal")
    }

    @Test("saveSettings POSTs colorPalette JSON and returns updated ServerSettings")
    func saveSettings() async throws {
        let host = "palette-save-\(UUID().uuidString.lowercased()).buddies.local"
        let baseURL = try #require(URL(string: "https://\(host)"))
        let captured = OSAllocatedUnfairLock<[(method: String, path: String, contentType: String?, body: Data)]>(initialState: [])

        let session = CoreMockURLProtocol.makeSession(host: host) { request in
            let body = CoreMockURLProtocol.readBodyData(from: request)
            captured.withLock {
                $0.append((
                    request.httpMethod ?? "",
                    request.url!.path,
                    request.value(forHTTPHeaderField: "Content-Type"),
                    body
                ))
            }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(#"{"colorPalette":"tokyo"}"#.utf8))
        }
        defer {
            session.finishTasksAndInvalidate()
            CoreMockURLProtocol.unregister(host: host)
        }

        let client = BuddiesHTTPClient(baseURL: baseURL, authToken: "tok_pal", session: session)
        let saved = try await client.saveSettings(ServerSettings(colorPalette: "tokyo"))
        #expect(saved == ServerSettings(colorPalette: "tokyo"))

        let calls = captured.withLock { $0 }
        #expect(calls.count == 1)
        #expect(calls[0].method == "POST")
        #expect(calls[0].path == "/api/settings")
        #expect(calls[0].contentType == "application/json")
        let decodedBody = try JSONDecoder().decode(ServerSettings.self, from: calls[0].body)
        #expect(decodedBody == ServerSettings(colorPalette: "tokyo"))
    }

    @Test("fetchCustomPalettes decodes custom Palette16 map from GET /api/custom-palettes")
    func fetchCustomPalettes() async throws {
        let host = "palette-custom-\(UUID().uuidString.lowercased()).buddies.local"
        let baseURL = try #require(URL(string: "https://\(host)"))
        let capturedPaths = OSAllocatedUnfairLock<[String]>(initialState: [])

        let custom = Palette16(
            name: "Synthwave Test",
            bgCanvas: "#1a1026",
            bgSurface: "#2b1b42",
            textMuted: "#6f5b8f",
            textSubtle: "#b2a2cc",
            textBody: "#f4eefc",
            textBright: "#ffffff",
            primary: "#ff7edb",
            user: "#36f9f6",
            ai: "#72f1b8",
            success: "#72f1b8",
            warning: "#fede5d",
            queue: "#ff8b39",
            danger: "#fe4450",
            meta: "#b893ce"
        )
        let responseData = try JSONEncoder().encode(["custom_1": custom])

        let session = CoreMockURLProtocol.makeSession(host: host) { request in
            capturedPaths.withLock { $0.append(request.url!.path) }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, responseData)
        }
        defer {
            session.finishTasksAndInvalidate()
            CoreMockURLProtocol.unregister(host: host)
        }

        let client = BuddiesHTTPClient(baseURL: baseURL, authToken: "tok_pal", session: session)
        let palettes = try await client.fetchCustomPalettes()
        #expect(palettes == ["custom_1": custom])
        #expect(capturedPaths.withLock { $0 } == ["/api/custom-palettes"])
    }

    // MARK: - PreferencesStore Persistence & Resolution Fallback

    @Test("PreferencesStore persists paletteKey and custom palettes and resolves fallback chain")
    @MainActor
    func preferencesPalettePersistenceAndFallback() throws {
        let suiteName = "com.buddies.tests.palettes.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let custom = Palette16(
            name: "Oceanic Custom",
            bgCanvas: "#0f2027",
            bgSurface: "#203a43",
            textMuted: "#5c7680",
            textSubtle: "#9eb3bc",
            textBody: "#e6f1f5",
            textBright: "#ffffff",
            primary: "#4dd0e1",
            user: "#80deea",
            ai: "#64ffda",
            success: "#a5d6a7",
            warning: "#ffe082",
            queue: "#ffab91",
            danger: "#ef9a9a",
            meta: "#ce93d8"
        )

        let store = PreferencesStore(defaults: defaults)
        #expect(store.paletteKey == Palette16.defaultKey)
        #expect(store.resolvedPalette == Palette16.dracula)
        #expect(store.cachedCustomPalettes.isEmpty)

        // Built-in palette selection persists across reloads
        store.paletteKey = "nord"
        #expect(store.resolvedPalette == Palette16.nord)

        let reloadedBuiltIn = PreferencesStore(defaults: defaults)
        #expect(reloadedBuiltIn.paletteKey == "nord")
        #expect(reloadedBuiltIn.resolvedPalette == Palette16.nord)

        // Custom palette takes precedence over built-in key of same name or custom_N
        reloadedBuiltIn.cachedCustomPalettes = ["custom_42": custom]
        reloadedBuiltIn.paletteKey = "custom_42"
        #expect(reloadedBuiltIn.resolvedPalette == custom)

        let reloadedCustom = PreferencesStore(defaults: defaults)
        #expect(reloadedCustom.paletteKey == "custom_42")
        #expect(reloadedCustom.cachedCustomPalettes["custom_42"] == custom)
        #expect(reloadedCustom.resolvedPalette == custom)

        // Unknown palette key falls back cleanly to Dracula
        reloadedCustom.paletteKey = "nonexistent_palette_key"
        #expect(reloadedCustom.resolvedPalette == Palette16.dracula)

        // Custom palette overrides built-in when sharing a key
        var customOverride = custom
        customOverride.name = "Custom Tokyo Override"
        reloadedCustom.cachedCustomPalettes = ["tokyo": customOverride]
        reloadedCustom.paletteKey = "tokyo"
        #expect(reloadedCustom.resolvedPalette == customOverride)

        // resetToDefaults restores default Dracula palette key
        reloadedCustom.resetToDefaults()
        #expect(reloadedCustom.paletteKey == Palette16.defaultKey)
        #expect(reloadedCustom.resolvedPalette == Palette16.dracula)
    }
}
