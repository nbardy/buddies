import BuddiesWire
import Foundation

/// Connection lifecycle state emitted by ``BuddiesWebSocketClient``.
public enum WebSocketConnectionState: Sendable, Equatable {
    case disconnected
    case connecting
    case connected
    case reconnecting(attempt: Int)
    case protocolOutdated(serverVersion: Int)
    case authFailed
}

/// Errors thrown by ``BuddiesWebSocketClient`` operations.
public enum WebSocketClientError: Error, LocalizedError, Sendable, Equatable {
    case notConnected
    case timeout
    case disconnectedBeforeAck
    case encodingFailed
    case invalidURL

    public var errorDescription: String? {
        switch self {
        case .notConnected:
            return "WebSocket is not connected."
        case .timeout:
            return "Timed out waiting for server acknowledgement."
        case .disconnectedBeforeAck:
            return "WebSocket disconnected before receiving acknowledgement."
        case .encodingFailed:
            return "Failed to encode WebSocket message."
        case .invalidURL:
            return "Invalid WebSocket server URL."
        }
    }
}

/// Protocol v4 WebSocket client for Buddies / unleashd.
///
/// Manages a single authenticated socket, inflates gzipped binary server frames,
/// correlates command acknowledgements by `commandId`, pings periodically to detect
/// half-open mobile connections, and reconnects with capped exponential backoff.
public actor BuddiesWebSocketClient {
    private static let maxIncomingMessageSize = 16 * 1024 * 1024
    private static let maxBackoffSeconds = 15.0
    private static let initialBackoffSeconds = 0.5
    public static let maxJitterRatio = 0.2
    private static let keepaliveInterval: Duration = .seconds(20)
    private static let pingTimeout: Duration = .seconds(10)

    private var baseURL: URL
    private var authToken: String?
    private var sessionCookie: String?
    private let helloLimit: Int
    private let session: URLSession

    private var state: WebSocketConnectionState = .disconnected
    private var hasRequestedConnection = false
    private var intentionalDisconnect = true
    private var reconnectAttempt = 0
    private var connectionGeneration: UInt64 = 0

    private var webSocketTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var keepaliveTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?

    private var pendingAcks: [String: CheckedContinuation<AckResult, Error>] = [:]
    private var pendingAckTimeouts: [String: Task<Void, Never>] = [:]

    private var frameContinuations: [UUID: AsyncStream<ServerFrame>.Continuation] = [:]
    private var stateContinuations: [UUID: AsyncStream<WebSocketConnectionState>.Continuation] = [:]

    public init(
        baseURL: URL,
        authToken: String? = nil,
        sessionCookie: String? = nil,
        helloLimit: Int = 80,
        session: URLSession = .shared
    ) {
        self.baseURL = baseURL
        self.authToken = authToken
        self.sessionCookie = sessionCookie
        self.helloLimit = max(1, helloLimit)
        self.session = session
    }

    deinit {
        reconnectTask?.cancel()
        receiveTask?.cancel()
        keepaliveTask?.cancel()
        webSocketTask?.cancel(with: .normalClosure, reason: nil)
        for task in pendingAckTimeouts.values {
            task.cancel()
        }
        for continuation in pendingAcks.values {
            continuation.resume(throwing: WebSocketClientError.disconnectedBeforeAck)
        }
        for continuation in frameContinuations.values {
            continuation.finish()
        }
        for continuation in stateContinuations.values {
            continuation.finish()
        }
    }

    // MARK: - Public Streams & State

    /// Multi-subscriber stream of decoded server frames (including `.ack` frames).
    public var frames: AsyncStream<ServerFrame> {
        let id = UUID()
        return AsyncStream { continuation in
            self.frameContinuations[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { [weak self] in
                    await self?.removeFrameSubscriber(id)
                }
            }
        }
    }

    /// Multi-subscriber stream of connection state changes.
    /// Immediately yields the current state upon subscription.
    public var states: AsyncStream<WebSocketConnectionState> {
        let id = UUID()
        let snapshot = self.state
        return AsyncStream { continuation in
            self.stateContinuations[id] = continuation
            continuation.yield(snapshot)
            continuation.onTermination = { [weak self] _ in
                Task { [weak self] in
                    await self?.removeStateSubscriber(id)
                }
            }
        }
    }

    public func currentState() -> WebSocketConnectionState {
        state
    }

    // MARK: - Lifecycle

    /// Opens the WebSocket connection if not already connecting or connected.
    public func connect() {
        hasRequestedConnection = true
        intentionalDisconnect = false

        if webSocketTask != nil {
            switch state {
            case .connecting, .connected:
                return
            case .disconnected, .reconnecting, .protocolOutdated, .authFailed:
                break
            }
        }

        reconnectTask?.cancel()
        reconnectTask = nil
        reconnectAttempt = 0
        startSocket(initialState: .connecting)
    }

    /// Intentionally closes the socket and stops automatic reconnection.
    public func disconnect() {
        hasRequestedConnection = false
        intentionalDisconnect = true
        connectionGeneration &+= 1
        reconnectAttempt = 0

        cancelBackgroundTasks()
        let task = webSocketTask
        webSocketTask = nil
        task?.cancel(with: .normalClosure, reason: nil)

        failAllPendingAcks(with: WebSocketClientError.disconnectedBeforeAck)
        transition(to: .disconnected)
    }

    /// Immediately tears down any current/backoff state and opens a fresh socket.
    public func reconnectNow() {
        hasRequestedConnection = true
        intentionalDisconnect = false
        reconnectAttempt = 0
        reconnectTask?.cancel()
        reconnectTask = nil

        failAllPendingAcks(with: WebSocketClientError.disconnectedBeforeAck)
        startSocket(initialState: .connecting)
    }

    /// Updates server URL and auth credentials. If the client is currently active,
    /// reconnects immediately using the new credentials.
    public func updateCredentials(
        baseURL: URL,
        authToken: String?,
        sessionCookie: String?
    ) {
        self.baseURL = baseURL
        self.authToken = authToken
        self.sessionCookie = sessionCookie

        if hasRequestedConnection && !intentionalDisconnect {
            reconnectNow()
        }
    }

    // MARK: - Sending

    /// Awaits the correlated acknowledgement, including the config patch for settings changes.
    public func sendCommand(
        _ message: ClientMessage,
        commandId: String,
        timeout: Duration = .seconds(15)
    ) async throws -> AckResult {
        guard let task = webSocketTask, state == .connected else {
            throw WebSocketClientError.notConnected
        }
        let text = try Self.encodeMessage(message)
        let generation = connectionGeneration

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.registerPendingAck(
                    commandId: commandId,
                    continuation: continuation,
                    timeout: timeout
                )
                if Task.isCancelled {
                    self.failPendingAck(commandId: commandId, error: CancellationError())
                    return
                }
                Task { [weak self] in
                    await self?.transmitCommand(
                        text: text,
                        task: task,
                        commandId: commandId,
                        generation: generation
                    )
                }
            }
        } onCancel: {
            Task { [weak self] in
                await self?.failPendingAck(commandId: commandId, error: CancellationError())
            }
        }
    }

    /// Sends a fire-and-forget client message as a JSON text frame.
    public func send(_ message: ClientMessage) async throws {
        guard let task = webSocketTask, state == .connected else {
            throw WebSocketClientError.notConnected
        }
        let text = try Self.encodeMessage(message)
        try await task.send(.string(text))
    }

    // MARK: - Pure Frame Decoding & URL Helpers

    /// Decodes a WebSocket message (text or binary, optionally gzip-compressed) into a `ServerFrame`.
    public static func decodeFrame(from message: URLSessionWebSocketTask.Message) throws -> ServerFrame {
        switch message {
        case .string(let text):
            return try decodeFrameData(Data(text.utf8))
        case .data(let data):
            return try decodeFrameData(data)
        @unknown default:
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: [],
                    debugDescription: "Unsupported URLSessionWebSocketTask.Message case"
                )
            )
        }
    }

    /// Decodes raw frame bytes (inflating gzip payloads when magic bytes match) into a `ServerFrame`.
    public static func decodeFrameData(_ data: Data) throws -> ServerFrame {
        let payload = GzipInflate.isGzipped(data) ? try GzipInflate.gunzip(data) : data
        let decoder = BuddiesDateCoding.makeDecoder()
        return try decoder.decode(ServerFrame.self, from: payload)
    }

    /// Builds the `ws://` or `wss://` upgrade URL targeting `/ws?protocol=4&limit=<helloLimit>`.
    public static func buildWebSocketURL(
        baseURL: URL,
        protocolVersion: Int = WireProtocol.version,
        helloLimit: Int = 80
    ) throws -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: true),
              let rawScheme = components.scheme?.lowercased(),
              let host = components.host,
              !host.isEmpty
        else {
            throw WebSocketClientError.invalidURL
        }

        switch rawScheme {
        case "http":
            components.scheme = "ws"
        case "https":
            components.scheme = "wss"
        case "ws", "wss":
            components.scheme = rawScheme
        default:
            throw WebSocketClientError.invalidURL
        }

        var path = components.path
        while path.hasSuffix("/") {
            path.removeLast()
        }
        if !path.hasSuffix("/ws") {
            path += "/ws"
        }
        components.path = path
        components.fragment = nil
        components.queryItems = [
            URLQueryItem(name: "protocol", value: String(protocolVersion)),
            URLQueryItem(name: "limit", value: String(max(1, helloLimit))),
        ]

        guard let url = components.url else {
            throw WebSocketClientError.invalidURL
        }
        return url
    }

    /// Constructs the authenticated `URLRequest` used to open the WebSocket task.
    public static func makeWebSocketRequest(
        baseURL: URL,
        authToken: String?,
        sessionCookie: String?,
        protocolVersion: Int = WireProtocol.version,
        helloLimit: Int = 80
    ) throws -> URLRequest {
        let url = try buildWebSocketURL(
            baseURL: baseURL,
            protocolVersion: protocolVersion,
            helloLimit: helloLimit
        )
        var request = URLRequest(url: url)
        request.timeoutInterval = 30

        if let token = authToken?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        if let cookie = sessionCookie?.trimmingCharacters(in: .whitespacesAndNewlines), !cookie.isEmpty {
            let headerValue = cookie.contains("unleashd_auth=") ? cookie : "unleashd_auth=\(cookie)"
            request.setValue(headerValue, forHTTPHeaderField: "Cookie")
        }

        return request
    }

    /// Computes capped exponential backoff delay (0.5s, 1s, 2s, 4s, 8s, capped at 15s + jitter).
    public static func reconnectDelay(
        attempt: Int,
        jitterRatio: Double = Double.random(in: 0...maxJitterRatio)
    ) -> Duration {
        let exponent = Double(max(0, attempt - 1))
        let base = min(initialBackoffSeconds * pow(2.0, exponent), maxBackoffSeconds)
        let clampedJitter = min(max(jitterRatio, 0.0), maxJitterRatio)
        return .seconds(base + base * clampedJitter)
    }

    // MARK: - Internal Connection Management

    private func startSocket(initialState: WebSocketConnectionState) {
        connectionGeneration &+= 1
        let generation = connectionGeneration

        cancelBackgroundTasks()
        let previousTask = webSocketTask
        webSocketTask = nil
        previousTask?.cancel(with: .normalClosure, reason: nil)

        let request: URLRequest
        do {
            request = try Self.makeWebSocketRequest(
                baseURL: baseURL,
                authToken: authToken,
                sessionCookie: sessionCookie,
                protocolVersion: WireProtocol.version,
                helloLimit: helloLimit
            )
        } catch {
            transition(to: .disconnected)
            return
        }

        transition(to: initialState)

        let task = session.webSocketTask(with: request)
        task.maximumMessageSize = Self.maxIncomingMessageSize
        webSocketTask = task
        task.resume()

        receiveTask = Task { [weak self] in
            await self?.runReceiveLoop(task: task, generation: generation)
        }

        keepaliveTask = Task { [weak self] in
            await self?.runKeepaliveLoop(task: task, generation: generation)
        }
    }

    private func runReceiveLoop(task: URLSessionWebSocketTask, generation: UInt64) async {
        while !Task.isCancelled {
            do {
                let message = try await task.receive()
                handleReceivedMessage(message, generation: generation)
            } catch {
                handleSocketFailure(error: error, task: task, generation: generation)
                return
            }
        }
    }

    private func runKeepaliveLoop(task: URLSessionWebSocketTask, generation: UInt64) async {
        do {
            // Confirm handshake completion even if the server sends no immediate frame.
            try await Self.performPing(on: task, timeout: Self.pingTimeout)
            markConnected(generation: generation)

            while !Task.isCancelled {
                try await Task.sleep(for: Self.keepaliveInterval)
                guard !Task.isCancelled else { return }
                guard generation == connectionGeneration else { return }
                try await Self.performPing(on: task, timeout: Self.pingTimeout)
            }
        } catch is CancellationError {
            return
        } catch {
            handleSocketFailure(error: error, task: task, generation: generation)
        }
    }

    private func handleReceivedMessage(
        _ message: URLSessionWebSocketTask.Message,
        generation: UInt64
    ) {
        guard generation == connectionGeneration else { return }
        markConnected(generation: generation)

        let frame: ServerFrame
        do {
            frame = try Self.decodeFrame(from: message)
        } catch {
            // Drop malformed or uninflatable frames rather than tearing down a healthy stream.
            return
        }

        if let (commandId, result) = frame.commandResult {
            resolvePendingAck(commandId: commandId, with: .success(result))
        }

        for continuation in frameContinuations.values {
            continuation.yield(frame)
        }

        if case let .skew(serverVersion) = frame {
            if serverVersion > WireProtocol.version {
                terminateForOutdatedProtocol(serverVersion: serverVersion, generation: generation)
            } else {
                closeForSkewReconnect(generation: generation)
            }
        }
    }

    private func handleSocketFailure(
        error: Error,
        task: URLSessionWebSocketTask,
        generation: UInt64
    ) {
        guard generation == connectionGeneration else { return }

        connectionGeneration &+= 1
        cancelBackgroundTasks()
        webSocketTask = nil
        task.cancel(with: .goingAway, reason: nil)
        failAllPendingAcks(with: WebSocketClientError.disconnectedBeforeAck)

        guard !intentionalDisconnect else {
            transition(to: .disconnected)
            return
        }

        if let closeAction = Self.socketCloseAction(for: task) {
            switch closeAction {
            case let .outdated(serverVersion):
                transition(to: .protocolOutdated(serverVersion: serverVersion))
                return
            case .skew:
                scheduleReconnect()
                return
            case .dropped:
                break
            }
        }

        if Self.isAuthFailure(task: task, error: error) {
            transition(to: .authFailed)
            return
        }

        scheduleReconnect()
    }

    private func terminateForOutdatedProtocol(serverVersion: Int, generation: UInt64) {
        guard generation == connectionGeneration else { return }
        connectionGeneration &+= 1
        cancelBackgroundTasks()
        let task = webSocketTask
        webSocketTask = nil
        task?.cancel(with: .normalClosure, reason: nil)
        failAllPendingAcks(with: WebSocketClientError.disconnectedBeforeAck)
        transition(to: .protocolOutdated(serverVersion: serverVersion))
    }

    private func closeForSkewReconnect(generation: UInt64) {
        guard generation == connectionGeneration else { return }
        connectionGeneration &+= 1
        cancelBackgroundTasks()
        let task = webSocketTask
        webSocketTask = nil
        task?.cancel(with: .normalClosure, reason: nil)
        failAllPendingAcks(with: WebSocketClientError.disconnectedBeforeAck)
        scheduleReconnect()
    }

    private func scheduleReconnect() {
        guard !intentionalDisconnect else {
            transition(to: .disconnected)
            return
        }

        reconnectTask?.cancel()
        reconnectAttempt += 1
        let attempt = reconnectAttempt
        let delay = Self.reconnectDelay(attempt: attempt)
        transition(to: .reconnecting(attempt: attempt))

        reconnectTask = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            await self?.beginReconnectAttempt(attempt: attempt)
        }
    }

    private func beginReconnectAttempt(attempt: Int) {
        guard !intentionalDisconnect else { return }
        guard reconnectTask != nil else { return }
        reconnectTask = nil
        startSocket(initialState: .reconnecting(attempt: attempt))
    }

    private func markConnected(generation: UInt64) {
        guard generation == connectionGeneration else { return }
        if state != .connected {
            reconnectAttempt = 0
            transition(to: .connected)
        }
    }

    private func cancelBackgroundTasks() {
        receiveTask?.cancel()
        receiveTask = nil
        keepaliveTask?.cancel()
        keepaliveTask = nil
    }

    private func transition(to newState: WebSocketConnectionState) {
        guard state != newState else { return }
        state = newState
        for continuation in stateContinuations.values {
            continuation.yield(newState)
        }
    }

    private func removeFrameSubscriber(_ id: UUID) {
        frameContinuations.removeValue(forKey: id)
    }

    private func removeStateSubscriber(_ id: UUID) {
        stateContinuations.removeValue(forKey: id)
    }

    // MARK: - Pending Ack Correlation

    private func registerPendingAck(
        commandId: String,
        continuation: CheckedContinuation<AckResult, Error>,
        timeout: Duration
    ) {
        if let existing = pendingAcks.removeValue(forKey: commandId) {
            pendingAckTimeouts.removeValue(forKey: commandId)?.cancel()
            existing.resume(throwing: CancellationError())
        }

        pendingAcks[commandId] = continuation
        pendingAckTimeouts[commandId] = Task { [weak self] in
            do {
                try await Task.sleep(for: timeout)
            } catch {
                return
            }
            await self?.failPendingAck(commandId: commandId, error: WebSocketClientError.timeout)
        }
    }

    private func transmitCommand(
        text: String,
        task: URLSessionWebSocketTask,
        commandId: String,
        generation: UInt64
    ) async {
        guard generation == connectionGeneration, webSocketTask === task else {
            failPendingAck(commandId: commandId, error: WebSocketClientError.disconnectedBeforeAck)
            return
        }
        guard pendingAcks[commandId] != nil else { return }

        do {
            try await task.send(.string(text))
        } catch {
            failPendingAck(commandId: commandId, error: error)
        }
    }

    private func resolvePendingAck(commandId: String, with result: Result<AckResult, Error>) {
        guard let continuation = pendingAcks.removeValue(forKey: commandId) else { return }
        pendingAckTimeouts.removeValue(forKey: commandId)?.cancel()
        continuation.resume(with: result)
    }

    private func failPendingAck(commandId: String, error: Error) {
        resolvePendingAck(commandId: commandId, with: .failure(error))
    }

    private func failAllPendingAcks(with error: Error) {
        let timeouts = pendingAckTimeouts
        pendingAckTimeouts.removeAll()
        for timeout in timeouts.values {
            timeout.cancel()
        }

        let continuations = pendingAcks
        pendingAcks.removeAll()
        for continuation in continuations.values {
            continuation.resume(throwing: error)
        }
    }

    // MARK: - Encoding, Ping & Error Classification

    private static func encodeMessage(_ message: ClientMessage) throws -> String {
        let encoder = BuddiesDateCoding.makeEncoder()
        let data: Data
        do {
            data = try encoder.encode(message)
        } catch {
            throw WebSocketClientError.encodingFailed
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw WebSocketClientError.encodingFailed
        }
        return text
    }

    private final class PingState: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Error>?
        private var timerTask: Task<Void, Never>?
        private var cancelledBeforeAttach = false

        func attach(_ continuation: CheckedContinuation<Void, Error>) -> Bool {
            let failImmediately: Bool = lock.withLock {
                if cancelledBeforeAttach {
                    return true
                }
                self.continuation = continuation
                return false
            }
            if failImmediately {
                continuation.resume(throwing: CancellationError())
                return false
            }
            return true
        }

        func setTimer(_ task: Task<Void, Never>) {
            let shouldCancel: Bool = lock.withLock {
                if continuation == nil || cancelledBeforeAttach {
                    return true
                }
                timerTask = task
                return false
            }
            if shouldCancel {
                task.cancel()
            }
        }

        func cancel() {
            let (cont, timer): (CheckedContinuation<Void, Error>?, Task<Void, Never>?) = lock.withLock {
                cancelledBeforeAttach = true
                let c = continuation
                let t = timerTask
                continuation = nil
                timerTask = nil
                return (c, t)
            }
            timer?.cancel()
            cont?.resume(throwing: CancellationError())
        }

        func resume(with result: Result<Void, Error>) {
            let (cont, timer): (CheckedContinuation<Void, Error>?, Task<Void, Never>?) = lock.withLock {
                let c = continuation
                let t = timerTask
                continuation = nil
                timerTask = nil
                return (c, t)
            }
            timer?.cancel()
            cont?.resume(with: result)
        }
    }

    private static func performPing(
        on task: URLSessionWebSocketTask,
        timeout: Duration
    ) async throws {
        let state = PingState()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                guard state.attach(continuation) else { return }

                let timer = Task {
                    do {
                        try await Task.sleep(for: timeout)
                    } catch {
                        return
                    }
                    state.resume(with: .failure(WebSocketClientError.timeout))
                    task.cancel(with: .goingAway, reason: nil)
                }
                state.setTimer(timer)

                task.sendPing { error in
                    if let error {
                        state.resume(with: .failure(error))
                    } else {
                        state.resume(with: .success(()))
                    }
                }
            }
        } onCancel: {
            state.cancel()
        }
    }

    private static func socketCloseAction(for task: URLSessionWebSocketTask) -> SocketCloseAction? {
        let code = task.closeCode.rawValue
        guard code != URLSessionWebSocketTask.CloseCode.invalid.rawValue else {
            return nil
        }
        let reason = task.closeReason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        return classifySocketClose(code: code, reason: reason)
    }

    private static func isAuthFailure(task: URLSessionWebSocketTask, error: Error) -> Bool {
        if let http = task.response as? HTTPURLResponse,
           http.statusCode == 401 || http.statusCode == 403 {
            return true
        }
        let nsError = error as NSError
        if let http = nsError.userInfo["response"] as? HTTPURLResponse,
           http.statusCode == 401 || http.statusCode == 403 {
            return true
        }
        return false
    }
}

extension ServerFrame {
    // Pattern: fix-guards (docs/patterns.md#fix-guards)
    // A successful config save sends only a patch. Waiting for another ack timed out after 15s.
    // Uncorrelated conflict patches must leave the rejection pending. Guard: configAcknowledgement.
    var commandResult: (String, AckResult)? {
        switch self {
        case let .ack(id, result): (id, result)
        case let .patch(_, .config(_, id?)): (id, .accepted)
        default: nil
        }
    }
}
