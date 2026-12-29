import Foundation

/// Pure, testable representation of every deep-link URL accepted by the Buddies app
/// across custom schemes (`buddies://`, `buddy:`, `task:`, `expedition:`) and server web routes.
///
/// Matches `client/src/App.tsx` and `client/src/components/buddies/channels-view.ts`.
public enum DeepLinkRoute: Equatable, Hashable, Sendable {
    case pair(urlString: String)
    case chat(id: String)
    case chats(done: Bool)
    case channelsIndex
    case workspaceChannels(workspaceId: String)
    case workspaceHome(workspaceId: String)
    case workspaceThreads(workspaceId: String)
    case workspaceExpeditions(workspaceId: String, expeditionId: String?)
    case channel(workspaceId: String, channelId: String)
    case thread(workspaceId: String, channelId: String, rootId: String, linkedPostId: String?)
    case task(workspaceId: String?, channelId: String?, taskId: String)
    case dm(workspaceId: String?, conversationId: String)
    case workers(workspaceId: String?, buddyId: String)
    case workspaceActivity(workspaceId: String)
    case buddyDirectory
    case buddy(id: String, tab: String?)
    case expeditions
    case expedition(id: String)

    /// Parses an incoming URL into a typed ``DeepLinkRoute``, or `nil` if unsupported or malformed.
    public static func parse(_ url: URL) -> DeepLinkRoute? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }

        let scheme = components.scheme?.lowercased()
        let host = components.host?.lowercased()
        let segments = components.path
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
        let queryItems = components.queryItems ?? []

        // 1. Opaque/direct custom schemes: buddy:<id>, task:<id>, expedition:<id>
        //    (also accepts double-slash forms like buddy://<id>).
        if let direct = parseDirectScheme(scheme: scheme, components: components, segments: segments) {
            return direct
        }
        if scheme == "buddy" || scheme == "task" || scheme == "expedition" {
            return nil
        }

        // 2. buddies:// custom scheme with an explicit host (triple-slash buddies:///path falls through).
        if scheme == "buddies", let host, !host.isEmpty {
            return parseBuddiesHostRoute(
                host: host,
                segments: segments,
                queryItems: queryItems,
                rawURL: url.absoluteString
            )
        }

        // 3. Only HTTP(S), path-only, or triple-slash buddies:/// URLs continue to path matching.
        guard scheme == nil || scheme == "http" || scheme == "https" || scheme == "buddies" else {
            return nil
        }

        return parsePathRoute(
            path: components.path,
            segments: segments,
            queryItems: queryItems,
            rawURL: url.absoluteString
        )
    }

    // MARK: - Direct Custom Schemes

    private static func parseDirectScheme(
        scheme: String?,
        components: URLComponents,
        segments: [String]
    ) -> DeepLinkRoute? {
        guard scheme == "buddy" || scheme == "task" || scheme == "expedition" else {
            return nil
        }

        let hostSegment = nonEmpty(components.percentEncodedHost?.removingPercentEncoding ?? components.host)
        var parts: [String] = []
        if let hostSegment {
            parts.append(hostSegment)
        }
        parts.append(contentsOf: segments)

        guard let rawId = parts.first, let id = nonEmpty(rawId) else {
            return nil
        }

        switch scheme {
        case "buddy":
            let tab = parts.count >= 2 ? nonEmpty(parts[1]) : nil
            return .buddy(id: id, tab: tab)
        case "task":
            return .task(workspaceId: nil, channelId: nil, taskId: id)
        case "expedition":
            return .expedition(id: id)
        default:
            return nil
        }
    }

    // MARK: - buddies://<host>/...

    private static func parseBuddiesHostRoute(
        host: String,
        segments: [String],
        queryItems: [URLQueryItem],
        rawURL: String
    ) -> DeepLinkRoute? {
        switch host {
        case "pair":
            return .pair(urlString: rawURL)
        case "chat":
            guard let id = segments.first.flatMap(nonEmpty) else { return nil }
            return .chat(id: id)
        case "chats":
            return .chats(done: false)
        case "done":
            return .chats(done: true)
        case "channels":
            guard let workspaceId = segments.first.flatMap(nonEmpty) else {
                return .channelsIndex
            }
            if segments.count >= 2, let channelId = nonEmpty(segments[1]) {
                if let threadId = nonEmptyQueryValue("thread", in: queryItems) {
                    return .thread(
                        workspaceId: workspaceId,
                        channelId: channelId,
                        rootId: threadId,
                        linkedPostId: nonEmptyQueryValue("post", in: queryItems)
                    )
                }
                return .channel(workspaceId: workspaceId, channelId: channelId)
            }
            return .workspaceChannels(workspaceId: workspaceId)
        case "buddies":
            guard let first = segments.first.flatMap(nonEmpty) else {
                return .buddyDirectory
            }
            if first.lowercased() == "workspaces" {
                guard segments.count >= 2, let workspaceId = nonEmpty(segments[1]) else {
                    return nil
                }
                if segments.count >= 3, segments[2].lowercased() == "channels" {
                    return parseWorkspaceChannelsQuery(workspaceId: workspaceId, queryItems: queryItems)
                }
                return .workspaceActivity(workspaceId: workspaceId)
            }
            let tab = segments.count >= 2 ? nonEmpty(segments[1]) : nil
            return .buddy(id: first, tab: tab)
        case "expeditions":
            if let id = segments.first.flatMap(nonEmpty) {
                return .expedition(id: id)
            }
            return .expeditions
        case "task":
            guard let taskId = segments.first.flatMap(nonEmpty) else { return nil }
            return .task(workspaceId: nil, channelId: nil, taskId: taskId)
        default:
            return nil
        }
    }

    // MARK: - Path-Based Web Routes

    private static func parsePathRoute(
        path: String,
        segments: [String],
        queryItems: [URLQueryItem],
        rawURL: String
    ) -> DeepLinkRoute? {
        // /__auth/pair?code=... (also matches prefixed deployments like /sub/__auth/pair?code=...)
        let normalizedPath = path.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if normalizedPath == "__auth/pair" || normalizedPath.hasSuffix("/__auth/pair") {
            return nonEmptyQueryValue("code", in: queryItems) != nil ? .pair(urlString: rawURL) : nil
        }

        guard let first = segments.first?.lowercased() else {
            return nil
        }

        switch first {
        case "pair":
            return .pair(urlString: rawURL)

        case "chat":
            guard segments.count >= 2, let conversationId = nonEmpty(segments[1]) else {
                return nil
            }
            return .chat(id: conversationId)

        case "chats":
            return .chats(done: false)

        case "done":
            return .chats(done: true)

        case "channels":
            return .channelsIndex

        case "expeditions":
            if segments.count >= 2, let id = nonEmpty(segments[1]) {
                return .expedition(id: id)
            }
            return .expeditions

        case "buddies":
            guard segments.count >= 2, let second = nonEmpty(segments[1]) else {
                return .buddyDirectory
            }
            if second.lowercased() == "workspaces" {
                guard segments.count >= 3, let workspaceId = nonEmpty(segments[2]) else {
                    return nil
                }
                if segments.count >= 4, segments[3].lowercased() == "channels" {
                    return parseWorkspaceChannelsQuery(workspaceId: workspaceId, queryItems: queryItems)
                }
                return .workspaceActivity(workspaceId: workspaceId)
            }
            let tab = segments.count >= 3 ? nonEmpty(segments[2]) : nil
            return .buddy(id: second, tab: tab)

        default:
            return nil
        }
    }

    // MARK: - /buddies/workspaces/:workspaceId/channels?<query>

    /// Matches precedence in `client/src/components/buddies/channels-view.ts`.
    private static func parseWorkspaceChannelsQuery(
        workspaceId: String,
        queryItems: [URLQueryItem]
    ) -> DeepLinkRoute {
        if let buddyId = nonEmptyQueryValue("workers", in: queryItems) {
            return .workers(workspaceId: workspaceId, buddyId: buddyId)
        }
        if let conversationId = nonEmptyQueryValue("dm", in: queryItems) {
            return .dm(workspaceId: workspaceId, conversationId: conversationId)
        }
        if let view = nonEmptyQueryValue("view", in: queryItems)?.lowercased() {
            switch view {
            case "home":
                return .workspaceHome(workspaceId: workspaceId)
            case "threads":
                return .workspaceThreads(workspaceId: workspaceId)
            case "expeditions":
                return .workspaceExpeditions(
                    workspaceId: workspaceId,
                    expeditionId: nonEmptyQueryValue("expedition", in: queryItems)
                )
            default:
                break
            }
        }

        let channelId = nonEmptyQueryValue("channel", in: queryItems)
        let rootId = nonEmptyQueryValue("thread", in: queryItems)
        if let channelId, let rootId {
            return .thread(
                workspaceId: workspaceId,
                channelId: channelId,
                rootId: rootId,
                linkedPostId: nonEmptyQueryValue("post", in: queryItems)
            )
        }
        if let taskId = nonEmptyQueryValue("task", in: queryItems) {
            return .task(workspaceId: workspaceId, channelId: channelId, taskId: taskId)
        }
        if let channelId {
            return .channel(workspaceId: workspaceId, channelId: channelId)
        }
        return .workspaceChannels(workspaceId: workspaceId)
    }

    // MARK: - Helpers

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func nonEmptyQueryValue(_ name: String, in items: [URLQueryItem]) -> String? {
        guard let raw = items.first(where: { $0.name == name })?.value else {
            return nil
        }
        return nonEmpty(raw)
    }
}
