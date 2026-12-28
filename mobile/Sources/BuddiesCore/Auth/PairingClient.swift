import Foundation

/// Parsed representation of a QR code, deep link, or manually entered server string.
public enum ParsedPairingInput: Sendable, Equatable {
    case pairingCode(baseURL: URL, code: String)
    case directToken(baseURL: URL, token: String)
    case baseURLOnly(URL)
}

/// Typed errors returned while parsing, exchanging, or verifying pairing credentials.
public enum PairingError: Error, LocalizedError, Sendable, Equatable {
    case invalidURL
    case unauthorized
    case pairingExpired
    case unreachable(String)
    case serverError(Int, String)

    public var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "The server URL is invalid."
        case .unauthorized:
            return "Access key was rejected by the server."
        case .pairingExpired:
            return "That pairing code was already used or has expired. Generate a new QR code on your computer."
        case .unreachable(let detail):
            return "Could not reach server: \(detail)"
        case .serverError(let status, let message):
            if message.isEmpty {
                return "Server returned HTTP \(status)."
            }
            return "Server returned HTTP \(status): \(message)"
        }
    }
}

/// Credentials returned after exchanging a one-time pairing code with `/__auth/pair`.
public struct PairingResult: Sendable, Equatable {
    public let baseURL: URL
    public let token: String?
    public let cookieHeader: String?

    public init(baseURL: URL, token: String?, cookieHeader: String?) {
        self.baseURL = baseURL
        self.token = token
        self.cookieHeader = cookieHeader
    }
}

/// Handles parsing pairing links, exchanging one-time codes without redirect cookie loss,
/// and probing server health/authentication.
public enum PairingClient {
    public static let sessionCookieName = "unleashd_auth"
    public static let pairPath = "/__auth/pair"
    public static let loginPath = "/__auth/login"

    /// Parses QR codes, deep links (`buddies://pair?...`), token URLs, or bare server URLs.
    public static func parse(_ rawInput: String) -> ParsedPairingInput? {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Deep link: buddies://pair?url=https://host&code=abc (or &token=xyz)
        if let components = URLComponents(string: trimmed),
           let scheme = components.scheme?.lowercased(),
           scheme == "buddies" {
            let queryItems = components.queryItems ?? []
            guard let targetRaw = queryItems.first(where: { $0.name == "url" })?.value?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                  let baseURL = normalizeBaseURL(from: targetRaw) else {
                return nil
            }
            if let code = nonEmptyQueryValue("code", in: queryItems) {
                return .pairingCode(baseURL: baseURL, code: code)
            }
            if let token = nonEmptyQueryValue("token", in: queryItems) {
                return .directToken(baseURL: baseURL, token: token)
            }
            return .baseURLOnly(baseURL)
        }

        let candidate = ensureScheme(trimmed)
        guard let components = URLComponents(string: candidate),
              let baseURL = extractOriginURL(from: components) else {
            return nil
        }

        let queryItems = components.queryItems ?? []
        let normalizedPath = components.path.lowercased()

        // Pairing link: https://host/__auth/pair?code=...
        if normalizedPath.hasSuffix(pairPath),
           let code = nonEmptyQueryValue("code", in: queryItems) {
            return .pairingCode(baseURL: baseURL, code: code)
        }

        // Direct token link: https://host/?token=...
        if let token = nonEmptyQueryValue("token", in: queryItems) {
            return .directToken(baseURL: baseURL, token: token)
        }

        // Plain code param on root if explicitly passed.
        if let code = nonEmptyQueryValue("code", in: queryItems) {
            return .pairingCode(baseURL: baseURL, code: code)
        }

        return .baseURLOnly(baseURL)
    }

    /// Exchanges a one-time pairing code via `GET /__auth/pair?code=...` without following
    /// redirects so `Set-Cookie: unleashd_auth=<encoded-token>` is captured directly from the 302.
    public static func exchangePairingCode(
        baseURL: URL,
        code: String,
        session: URLSession? = nil
    ) async throws -> PairingResult {
        guard let origin = extractOriginURL(from: baseURL) else {
            throw PairingError.invalidURL
        }
        guard var components = URLComponents(url: origin, resolvingAgainstBaseURL: false) else {
            throw PairingError.invalidURL
        }
        components.path = pairPath
        components.queryItems = [URLQueryItem(name: "code", value: code)]
        guard let pairURL = components.url else {
            throw PairingError.invalidURL
        }

        var request = URLRequest(url: pairURL)
        request.httpMethod = "GET"
        request.setValue("application/json, text/html", forHTTPHeaderField: "Accept")
        request.cachePolicy = .reloadIgnoringLocalCacheData

        let ownsSession = (session == nil)
        let activeSession: URLSession
        if let session {
            activeSession = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.httpShouldSetCookies = false
            config.httpCookieAcceptPolicy = .never
            config.timeoutIntervalForRequest = 15
            activeSession = URLSession(configuration: config)
        }
        defer {
            if ownsSession {
                activeSession.finishTasksAndInvalidate()
            }
        }

        let delegate = NonRedirectingDelegate()
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await activeSession.data(for: request, delegate: delegate)
        } catch let error as URLError {
            throw PairingError.unreachable(error.localizedDescription)
        } catch {
            throw PairingError.unreachable(error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            throw PairingError.unreachable("Unexpected non-HTTP response.")
        }

        let extracted = extractSessionCookie(from: http, url: pairURL)

        switch http.statusCode {
        case 300...399:
            let location = headerValue("Location", in: http) ?? ""
            if location.contains("pairing-expired") {
                throw PairingError.pairingExpired
            }
            if location.contains("invalid-key") {
                throw PairingError.unauthorized
            }
            if location.hasPrefix(loginPath) && extracted == nil {
                throw PairingError.unauthorized
            }
            return PairingResult(
                baseURL: origin,
                token: extracted?.decodedToken,
                cookieHeader: extracted?.cookieHeader
            )
        case 200...299:
            return PairingResult(
                baseURL: origin,
                token: extracted?.decodedToken,
                cookieHeader: extracted?.cookieHeader
            )
        case 401, 403:
            throw PairingError.unauthorized
        default:
            let message = extractErrorMessage(from: data)
            throw PairingError.serverError(http.statusCode, message)
        }
    }

    /// Verifies reachability and auth validity against `GET /api/buddies/overview`.
    public static func probeConnection(
        profile: ServerProfile,
        session: URLSession = .shared
    ) async throws {
        guard let origin = extractOriginURL(from: profile.baseURL),
              var components = URLComponents(url: origin, resolvingAgainstBaseURL: false) else {
            throw PairingError.invalidURL
        }
        components.path = "/api/buddies/overview"
        guard let probeURL = components.url else {
            throw PairingError.invalidURL
        }

        var request = URLRequest(url: probeURL)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 10

        if let token = profile.token?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let cookie = profile.cookieHeader?.trimmingCharacters(in: .whitespacesAndNewlines), !cookie.isEmpty {
            let formatted = cookie.contains("=") ? cookie : "\(sessionCookieName)=\(cookie)"
            request.setValue(formatted, forHTTPHeaderField: "Cookie")
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError {
            throw PairingError.unreachable(error.localizedDescription)
        } catch {
            throw PairingError.unreachable(error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            throw PairingError.unreachable("Unexpected non-HTTP response.")
        }

        switch http.statusCode {
        case 200...299:
            return
        case 401, 403:
            throw PairingError.unauthorized
        default:
            let message = extractErrorMessage(from: data)
            throw PairingError.serverError(http.statusCode, message)
        }
    }

    // MARK: - Helpers

    private static func normalizeBaseURL(from raw: String) -> URL? {
        guard let components = URLComponents(string: ensureScheme(raw)) else {
            return nil
        }
        return extractOriginURL(from: components)
    }

    private static func ensureScheme(_ raw: String) -> String {
        if raw.contains("://") {
            return raw
        }
        let hostPart = raw.split(separator: "/").first.map(String.init) ?? raw
        let lower = hostPart.lowercased()
        if lower.hasPrefix("localhost")
            || lower.hasPrefix("127.0.0.1")
            || lower.hasPrefix("[::1]")
            || lower.contains(":") {
            return "http://\(raw)"
        }
        return "https://\(raw)"
    }

    private static func extractOriginURL(from url: URL) -> URL? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        return extractOriginURL(from: components)
    }

    private static func extractOriginURL(from components: URLComponents) -> URL? {
        guard let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty else {
            return nil
        }
        var origin = URLComponents()
        origin.scheme = scheme
        origin.host = host
        origin.port = components.port
        return origin.url
    }

    private static func nonEmptyQueryValue(_ name: String, in items: [URLQueryItem]) -> String? {
        guard let value = items.first(where: { $0.name == name })?.value?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else {
            return nil
        }
        return value
    }

    private static func headerValue(_ name: String, in response: HTTPURLResponse) -> String? {
        let target = name.lowercased()
        for (key, value) in response.allHeaderFields {
            if String(describing: key).lowercased() == target {
                return String(describing: value)
            }
        }
        return nil
    }

    private static func extractSessionCookie(
        from response: HTTPURLResponse,
        url: URL
    ) -> (cookieHeader: String, decodedToken: String)? {
        // Primary: inspect raw Set-Cookie header directly (preserves percent encoding and avoids
        // lossy cookie-jar filtering on non-HTTPS or redirect responses).
        if let rawSetCookie = headerValue("Set-Cookie", in: response) {
            let prefix = "\(sessionCookieName)="
            for part in rawSetCookie.split(separator: ",") {
                let firstSegment = part.split(separator: ";").first?
                    .trimmingCharacters(in: .whitespaces) ?? ""
                if firstSegment.hasPrefix(prefix) {
                    let encodedValue = String(firstSegment.dropFirst(prefix.count))
                    if !encodedValue.isEmpty {
                        let decoded = encodedValue.removingPercentEncoding ?? encodedValue
                        return ("\(sessionCookieName)=\(encodedValue)", decoded)
                    }
                }
            }
        }

        // Secondary fallback via HTTPCookie parsing.
        var stringHeaders: [String: String] = [:]
        for (key, value) in response.allHeaderFields {
            stringHeaders[String(describing: key)] = String(describing: value)
        }
        let cookies = HTTPCookie.cookies(withResponseHeaderFields: stringHeaders, for: url)
        if let cookie = cookies.first(where: { $0.name == sessionCookieName }),
           !cookie.value.isEmpty {
            let decoded = cookie.value.removingPercentEncoding ?? cookie.value
            return ("\(sessionCookieName)=\(cookie.value)", decoded)
        }
        return nil
    }

    private static func extractErrorMessage(from data: Data) -> String {
        guard !data.isEmpty else { return "" }
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let message = object["message"] as? String, !message.isEmpty {
                return message
            }
            if let error = object["error"] as? String, !error.isEmpty {
                return error
            }
        }
        return String(data: data.prefix(200), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
}

/// Prevents `URLSession` from automatically following 302 redirects so `/__auth/pair`
/// `Set-Cookie` headers are inspected directly.
private final class NonRedirectingDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
