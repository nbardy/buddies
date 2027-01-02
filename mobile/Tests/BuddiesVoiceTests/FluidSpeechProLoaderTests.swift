import BuddiesVoice
import Foundation
import os
import Testing

private final class StubRangeURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (statusCode: Int, headers: [String: String], body: Data, delayMs: UInt64, onFinish: (@Sendable () -> Void)?)

    private final class AsyncDelivery: @unchecked Sendable {
        let client: (any URLProtocolClient)?
        let proto: URLProtocol
        let response: HTTPURLResponse
        let body: Data
        let sendHeadersLater: Bool
        let onFinish: (@Sendable () -> Void)?

        init(
            client: (any URLProtocolClient)?,
            proto: URLProtocol,
            response: HTTPURLResponse,
            body: Data,
            sendHeadersLater: Bool,
            onFinish: (@Sendable () -> Void)?
        ) {
            self.client = client
            self.proto = proto
            self.response = response
            self.body = body
            self.sendHeadersLater = sendHeadersLater
            self.onFinish = onFinish
        }

        func complete() {
            if sendHeadersLater {
                client?.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
            }
            let sliceSize = 32 * 1024
            var offset = 0
            while offset < body.count {
                let end = min(body.count, offset + sliceSize)
                client?.urlProtocol(proto, didLoad: body.subdata(in: offset..<end))
                offset = end
            }
            onFinish?()
            client?.urlProtocolDidFinishLoading(proto)
        }
    }

    private static let handlers = OSAllocatedUnfairLock<[String: Handler]>(initialState: [:])

    static func register(host: String, handler: @escaping Handler) {
        handlers.withLock { $0[host] = handler }
    }

    static func unregister(host: String) {
        _ = handlers.withLock { $0.removeValue(forKey: host) }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host else { return false }
        return handlers.withLock { $0[host] != nil }
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url, let host = url.host,
              let handler = Self.handlers.withLock({ $0[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }

        do {
            let (statusCode, headers, body, delayMs, onFinish) = try handler(request)
            let response = HTTPURLResponse(
                url: url,
                statusCode: statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: headers
            )!
            if delayMs > 0 {
                let onComplete = headers["X-Test-Hold-Complete"] == "1"
                if onComplete {
                    // Deliver HTTP headers immediately so the loader can fan out parallel ranges,
                    // then stream body asynchronously without blocking CFNetwork's loader thread.
                    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                }
                let delivery = AsyncDelivery(
                    client: self.client,
                    proto: self,
                    response: response,
                    body: body,
                    sendHeadersLater: !onComplete,
                    onFinish: onFinish
                )
                DispatchQueue.global(qos: .userInitiated).asyncAfter(
                    deadline: .now() + .milliseconds(Int(delayMs))
                ) {
                    delivery.complete()
                }
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !body.isEmpty {
                let sliceSize = 32 * 1024
                var offset = 0
                while offset < body.count {
                    let end = min(body.count, offset + sliceSize)
                    client?.urlProtocol(self, didLoad: body.subdata(in: offset..<end))
                    offset = end
                }
            }
            onFinish?()
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

@Suite("FluidSpeechProLoader parallel & resumable downloads")
struct FluidSpeechProLoaderTests {
    private static func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fsp-loader-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func makeStubSessionConfig() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubRangeURLProtocol.self]
        config.httpMaximumConnectionsPerHost = 8
        return config
    }

    private static func deterministicPayload(count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        for i in 0..<count {
            bytes[i] = UInt8((i * 31 + 17) & 0xFF)
        }
        return Data(bytes)
    }

    private static func parseRangeHeader(_ header: String?, total: Int) -> Range<Int>? {
        guard let header, header.hasPrefix("bytes=") else { return nil }
        let spec = header.dropFirst("bytes=".count)
        let parts = spec.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2,
              let start = Int(parts[0]),
              let end = Int(parts[1]),
              start >= 0, end >= start, end < total else {
            return nil
        }
        return start..<(end + 1)
    }

    private static func buildFixtureFiles(encoderSize: Int) -> [String: Data] {
        var files: [String: Data] = [
            "parakeet_vocab.json": Data(#"{"0":"<unk>"}"#.utf8),
            "Preprocessor.mlmodelc/coremldata.bin": Data([1, 2, 3, 4]),
            "Preprocessor.mlmodelc/weights/weight.bin": deterministicPayload(count: 1024),
            "Encoder.mlmodelc/coremldata.bin": Data([5, 6, 7, 8]),
            "Encoder.mlmodelc/weights/weight.bin": deterministicPayload(count: encoderSize),
            "Decoder.mlmodelc/coremldata.bin": Data([9, 10, 11, 12]),
            "Decoder.mlmodelc/weights/weight.bin": deterministicPayload(count: 2048),
            "JointDecision.mlmodelc/coremldata.bin": Data([13, 14, 15, 16]),
            "JointDecision.mlmodelc/weights/weight.bin": deterministicPayload(count: 512),
        ]
        // Include an unrelated file that selectRequiredFiles must ignore.
        files["README.md"] = Data("ignore me".utf8)
        return files
    }

    private static func treeJSON(for files: [String: Data]) throws -> Data {
        let entries: [[String: Any]] = files.keys.sorted().map { path in
            ["type": "file", "path": path, "size": files[path]!.count]
        }
        return try JSONSerialization.data(withJSONObject: entries)
    }

    @Test("planByteRanges splits sizes cleanly across exact, uneven, and empty inputs")
    func planByteRangesCases() {
        #expect(FluidSpeechProLoader.planByteRanges(totalSize: 0, chunkSize: 1024).isEmpty)
        #expect(FluidSpeechProLoader.planByteRanges(totalSize: -10, chunkSize: 1024).isEmpty)

        let small = FluidSpeechProLoader.planByteRanges(totalSize: 500, chunkSize: 1024)
        #expect(small == [.init(index: 0, start: 0, end: 499)])

        let exact = FluidSpeechProLoader.planByteRanges(totalSize: 2048, chunkSize: 1024)
        #expect(exact == [
            .init(index: 0, start: 0, end: 1023),
            .init(index: 1, start: 1024, end: 2047),
        ])

        let uneven = FluidSpeechProLoader.planByteRanges(totalSize: 2500, chunkSize: 1024)
        #expect(uneven == [
            .init(index: 0, start: 0, end: 1023),
            .init(index: 1, start: 1024, end: 2047),
            .init(index: 2, start: 2048, end: 2499),
        ])
        #expect(uneven.reduce(Int64(0)) { $0 + $1.expectedLength } == 2500)
    }

    @Test("partKey is deterministic, filesystem-safe, and unique per relative path")
    func partKeySafety() {
        let a1 = FluidSpeechProLoader.partKey(for: "Encoder.mlmodelc/weights/weight.bin")
        let a2 = FluidSpeechProLoader.partKey(for: "Encoder.mlmodelc/weights/weight.bin")
        let b = FluidSpeechProLoader.partKey(for: "Decoder.mlmodelc/weights/weight.bin")

        #expect(a1 == a2)
        #expect(a1 != b)
        #expect(!a1.contains("/"))
        #expect(!a1.contains(".."))
        #expect(!a1.isEmpty)
    }

    @Test("Parallel HTTP Range chunks assemble byte-exact output, emit progress snapshots, and clean .fsp-parts")
    func parallelRangeDownloadAndAssembly() async throws {
        let host = "fsp-parallel-\(UUID().uuidString.lowercased()).test"
        let cacheDir = try Self.makeTempDir()
        defer {
            StubRangeURLProtocol.unregister(host: host)
            try? FileManager.default.removeItem(at: cacheDir)
        }

        let chunkSize = 64 * 1024
        let encoderSize = chunkSize * 4 + 4096
        let files = Self.buildFixtureFiles(encoderSize: encoderSize)
        let treeData = try Self.treeJSON(for: files)
        let encoderPath = "Encoder.mlmodelc/weights/weight.bin"
        let prefix = "/\(FluidSpeechProLoader.repoPath)/resolve/main/"

        struct Stats {
            var encoderRanges: [String] = []
            var inFlight = 0
            var peakInFlight = 0
        }
        let stats = OSAllocatedUnfairLock<Stats>(initialState: Stats())

        StubRangeURLProtocol.register(host: host) { request in
            let path = request.url?.path ?? ""
            if path.contains("/api/models/") {
                return (200, ["Content-Type": "application/json"], treeData, 0, nil)
            }
            guard path.hasPrefix(prefix) else {
                return (404, [:], Data(), 0, nil)
            }
            let relPath = String(path.dropFirst(prefix.count))
            guard let payload = files[relPath] else {
                return (404, [:], Data(), 0, nil)
            }
            if relPath == encoderPath,
               let rangeHeader = request.value(forHTTPHeaderField: "Range"),
               let range = Self.parseRangeHeader(rangeHeader, total: payload.count)
            {
                stats.withLock {
                    $0.encoderRanges.append(rangeHeader)
                    $0.inFlight += 1
                    $0.peakInFlight = max($0.peakInFlight, $0.inFlight)
                }
                let slice = payload.subdata(in: range)
                return (
                    206,
                    [
                        "Accept-Ranges": "bytes",
                        "Content-Range": "bytes \(range.lowerBound)-\(range.upperBound - 1)/\(payload.count)",
                        "Content-Length": "\(slice.count)",
                        "X-Test-Hold-Complete": "1",
                    ],
                    slice,
                    120,
                    {
                        stats.withLock { $0.inFlight -= 1 }
                    }
                )
            }
            return (200, ["Content-Length": "\(payload.count)"], payload, 0, nil)
        }

        let snapshots = OSAllocatedUnfairLock<[DownloadProgressSnapshot]>(initialState: [])
        let expectedTotal = Int64(files.filter { $0.key != "README.md" }.values.reduce(0) { $0 + $1.count })

        try await FluidSpeechProLoader.downloadMissingFiles(
            to: cacheDir,
            baseURL: "https://\(host)",
            sessionConfiguration: Self.makeStubSessionConfig(),
            rangeThreshold: Int64(chunkSize),
            chunkSize: Int64(chunkSize),
            maxConcurrentRangeStreams: 4,
            maxConcurrentSmallFiles: 4,
            onSnapshot: { snap in
                snapshots.withLock { $0.append(snap) }
            }
        )

        #expect(FluidSpeechProLoader.isCacheReady(at: cacheDir))
        let assembled = try Data(contentsOf: cacheDir.appendingPathComponent(encoderPath))
        #expect(assembled == files[encoderPath])

        let recorded = stats.withLock { $0 }
        #expect(recorded.encoderRanges.count == 5)
        #expect(recorded.peakInFlight >= 2)

        // `.fsp-parts` must be removed once assembly completes.
        #expect(!FileManager.default.fileExists(atPath: FluidSpeechProLoader.partsDirectory(for: cacheDir).path))

        let finalSnap = snapshots.withLock { $0.last }
        #expect(finalSnap != nil)
        #expect(finalSnap?.totalBytes == expectedTotal)
        #expect(finalSnap?.bytesDownloaded == expectedTotal)
    }

    @Test("Resumes from valid .part chunks and replaces truncated .part chunks without re-fetching completed ranges")
    func resumesValidPartChunks() async throws {
        let host = "fsp-resume-\(UUID().uuidString.lowercased()).test"
        let cacheDir = try Self.makeTempDir()
        defer {
            StubRangeURLProtocol.unregister(host: host)
            try? FileManager.default.removeItem(at: cacheDir)
        }

        let chunkSize = 64 * 1024
        let encoderSize = chunkSize * 4 + 1024
        let files = Self.buildFixtureFiles(encoderSize: encoderSize)
        let treeData = try Self.treeJSON(for: files)
        let encoderPath = "Encoder.mlmodelc/weights/weight.bin"
        let encoderData = files[encoderPath]!
        let prefix = "/\(FluidSpeechProLoader.repoPath)/resolve/main/"

        // Pre-seed valid chunks 0 & 1 and a corrupt/truncated chunk 2.
        let filePartsDir = FluidSpeechProLoader.partsDirectory(for: cacheDir)
            .appendingPathComponent(FluidSpeechProLoader.partKey(for: encoderPath), isDirectory: true)
        try FileManager.default.createDirectory(at: filePartsDir, withIntermediateDirectories: true)
        try encoderData.subdata(in: 0..<chunkSize)
            .write(to: filePartsDir.appendingPathComponent("chunk-0.part"))
        try encoderData.subdata(in: chunkSize..<(chunkSize * 2))
            .write(to: filePartsDir.appendingPathComponent("chunk-1.part"))
        try Data([0xDE, 0xAD, 0xBE, 0xEF])
            .write(to: filePartsDir.appendingPathComponent("chunk-2.part"))

        let requestedRanges = OSAllocatedUnfairLock<[String]>(initialState: [])

        StubRangeURLProtocol.register(host: host) { request in
            let path = request.url?.path ?? ""
            if path.contains("/api/models/") {
                return (200, ["Content-Type": "application/json"], treeData, 0, nil)
            }
            let relPath = String(path.dropFirst(prefix.count))
            guard let payload = files[relPath] else {
                return (404, [:], Data(), 0, nil)
            }
            if relPath == encoderPath,
               let rangeHeader = request.value(forHTTPHeaderField: "Range"),
               let range = Self.parseRangeHeader(rangeHeader, total: payload.count)
            {
                requestedRanges.withLock { $0.append(rangeHeader) }
                let slice = payload.subdata(in: range)
                return (
                    206,
                    [
                        "Accept-Ranges": "bytes",
                        "Content-Range": "bytes \(range.lowerBound)-\(range.upperBound - 1)/\(payload.count)",
                        "Content-Length": "\(slice.count)",
                    ],
                    slice,
                    0,
                    nil
                )
            }
            return (200, ["Content-Length": "\(payload.count)"], payload, 0, nil)
        }

        try await FluidSpeechProLoader.downloadMissingFiles(
            to: cacheDir,
            baseURL: "https://\(host)",
            sessionConfiguration: Self.makeStubSessionConfig(),
            rangeThreshold: Int64(chunkSize),
            chunkSize: Int64(chunkSize),
            maxConcurrentRangeStreams: 4,
            maxConcurrentSmallFiles: 4
        )

        let ranges = requestedRanges.withLock { Set($0) }
        // Chunks 0 and 1 must NOT be re-downloaded.
        #expect(!ranges.contains("bytes=0-\(chunkSize - 1)"))
        #expect(!ranges.contains("bytes=\(chunkSize)-\(chunkSize * 2 - 1)"))
        // Chunks 2, 3, and 4 MUST be fetched.
        #expect(ranges.contains("bytes=\(chunkSize * 2)-\(chunkSize * 3 - 1)"))
        #expect(ranges.contains("bytes=\(chunkSize * 3)-\(chunkSize * 4 - 1)"))
        #expect(ranges.contains("bytes=\(chunkSize * 4)-\(encoderSize - 1)"))

        let assembled = try Data(contentsOf: cacheDir.appendingPathComponent(encoderPath))
        #expect(assembled == encoderData)
    }

    @Test("Falls back cleanly to single-stream body when server returns HTTP 200 instead of 206")
    func fallsBackWhenServerIgnoresRange() async throws {
        let host = "fsp-fallback-\(UUID().uuidString.lowercased()).test"
        let cacheDir = try Self.makeTempDir()
        defer {
            StubRangeURLProtocol.unregister(host: host)
            try? FileManager.default.removeItem(at: cacheDir)
        }

        let chunkSize = 64 * 1024
        let encoderSize = chunkSize * 3 + 500
        let files = Self.buildFixtureFiles(encoderSize: encoderSize)
        let treeData = try Self.treeJSON(for: files)
        let encoderPath = "Encoder.mlmodelc/weights/weight.bin"
        let prefix = "/\(FluidSpeechProLoader.repoPath)/resolve/main/"
        let encoderHits = OSAllocatedUnfairLock<Int>(initialState: 0)

        StubRangeURLProtocol.register(host: host) { request in
            let path = request.url?.path ?? ""
            if path.contains("/api/models/") {
                return (200, ["Content-Type": "application/json"], treeData, 0, nil)
            }
            let relPath = String(path.dropFirst(prefix.count))
            guard let payload = files[relPath] else {
                return (404, [:], Data(), 0, nil)
            }
            if relPath == encoderPath {
                encoderHits.withLock { $0 += 1 }
            }
            return (200, ["Content-Length": "\(payload.count)"], payload, 0, nil)
        }

        try await FluidSpeechProLoader.downloadMissingFiles(
            to: cacheDir,
            baseURL: "https://\(host)",
            sessionConfiguration: Self.makeStubSessionConfig(),
            rangeThreshold: Int64(chunkSize),
            chunkSize: Int64(chunkSize)
        )

        #expect(encoderHits.withLock { $0 } == 1)
        let assembled = try Data(contentsOf: cacheDir.appendingPathComponent(encoderPath))
        #expect(assembled == files[encoderPath])
    }

    @Test("Rejects truncated response and leaves no corrupt destination file")
    func rejectsTruncatedResponse() async throws {
        let host = "fsp-trunc-\(UUID().uuidString.lowercased()).test"
        let cacheDir = try Self.makeTempDir()
        defer {
            StubRangeURLProtocol.unregister(host: host)
            try? FileManager.default.removeItem(at: cacheDir)
        }

        let files = Self.buildFixtureFiles(encoderSize: 2048)
        let treeData = try Self.treeJSON(for: files)
        let vocabPath = "parakeet_vocab.json"
        let prefix = "/\(FluidSpeechProLoader.repoPath)/resolve/main/"

        StubRangeURLProtocol.register(host: host) { request in
            let path = request.url?.path ?? ""
            if path.contains("/api/models/") {
                return (200, ["Content-Type": "application/json"], treeData, 0, nil)
            }
            let relPath = String(path.dropFirst(prefix.count))
            guard let payload = files[relPath] else {
                return (404, [:], Data(), 0, nil)
            }
            if relPath == vocabPath {
                let truncated = payload.prefix(3)
                return (200, ["Content-Length": "\(truncated.count)"], Data(truncated), 0, nil)
            }
            return (200, ["Content-Length": "\(payload.count)"], payload, 0, nil)
        }

        await #expect(throws: FluidSpeechProLoader.LoaderError.self) {
            try await FluidSpeechProLoader.downloadMissingFiles(
                to: cacheDir,
                baseURL: "https://\(host)",
                sessionConfiguration: Self.makeStubSessionConfig()
            )
        }
        #expect(!FileManager.default.fileExists(atPath: cacheDir.appendingPathComponent(vocabPath).path))
    }

    @Test("Probe transport failure before headers fails cleanly without deadlocking and marks cache excluded from backup")
    func probeFailureUnblocksHeaderWaitAndExcludesBackup() async throws {
        let host = "fsp-probe-fail-\(UUID().uuidString.lowercased()).test"
        let cacheDir = try Self.makeTempDir()
        defer {
            StubRangeURLProtocol.unregister(host: host)
            try? FileManager.default.removeItem(at: cacheDir)
        }

        let chunkSize = 64 * 1024
        let encoderSize = chunkSize * 2 + 512
        let files = Self.buildFixtureFiles(encoderSize: encoderSize)
        let treeData = try Self.treeJSON(for: files)
        let encoderPath = "Encoder.mlmodelc/weights/weight.bin"
        let prefix = "/\(FluidSpeechProLoader.repoPath)/resolve/main/"

        StubRangeURLProtocol.register(host: host) { request in
            let path = request.url?.path ?? ""
            if path.contains("/api/models/") {
                return (200, ["Content-Type": "application/json"], treeData, 0, nil)
            }
            let relPath = String(path.dropFirst(prefix.count))
            guard let payload = files[relPath] else {
                return (404, [:], Data(), 0, nil)
            }
            if relPath == encoderPath {
                throw URLError(.networkConnectionLost)
            }
            return (200, ["Content-Length": "\(payload.count)"], payload, 0, nil)
        }

        await #expect(throws: URLError.self) {
            try await FluidSpeechProLoader.downloadMissingFiles(
                to: cacheDir,
                baseURL: "https://\(host)",
                sessionConfiguration: Self.makeStubSessionConfig(),
                rangeThreshold: Int64(chunkSize),
                chunkSize: Int64(chunkSize)
            )
        }

        let resourceValues = try cacheDir.resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(resourceValues.isExcludedFromBackup == true)
    }

    @Test("Cancelling download while probe awaits headers unblocks immediately")
    func probeCancellationUnblocksHeaderWait() async throws {
        let host = "fsp-probe-cancel-\(UUID().uuidString.lowercased()).test"
        let cacheDir = try Self.makeTempDir()
        defer {
            StubRangeURLProtocol.unregister(host: host)
            try? FileManager.default.removeItem(at: cacheDir)
        }

        let chunkSize = 64 * 1024
        let encoderSize = chunkSize * 2 + 512
        let files = Self.buildFixtureFiles(encoderSize: encoderSize)
        let treeData = try Self.treeJSON(for: files)
        let encoderPath = "Encoder.mlmodelc/weights/weight.bin"
        let prefix = "/\(FluidSpeechProLoader.repoPath)/resolve/main/"
        let probeStarted = OSAllocatedUnfairLock<Bool>(initialState: false)

        StubRangeURLProtocol.register(host: host) { request in
            let path = request.url?.path ?? ""
            if path.contains("/api/models/") {
                return (200, ["Content-Type": "application/json"], treeData, 0, nil)
            }
            let relPath = String(path.dropFirst(prefix.count))
            guard let payload = files[relPath] else {
                return (404, [:], Data(), 0, nil)
            }
            if relPath == encoderPath {
                probeStarted.withLock { $0 = true }
                // Hold headers back longer than cancellation wait (sendHeadersLater = true).
                return (206, ["Content-Length": "\(chunkSize)"], payload.prefix(chunkSize), 15_000, nil)
            }
            return (200, ["Content-Length": "\(payload.count)"], payload, 0, nil)
        }

        let task = Task {
            try await FluidSpeechProLoader.downloadMissingFiles(
                to: cacheDir,
                baseURL: "https://\(host)",
                sessionConfiguration: Self.makeStubSessionConfig(),
                rangeThreshold: Int64(chunkSize),
                chunkSize: Int64(chunkSize)
            )
        }

        let startedClock = ContinuousClock()
        let waitDeadline = startedClock.now.advanced(by: .seconds(5))
        while !probeStarted.withLock({ $0 }) && startedClock.now < waitDeadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(probeStarted.withLock { $0 })

        let cancelStart = startedClock.now
        task.cancel()
        do {
            try await task.value
            Issue.record("Expected downloadMissingFiles to throw on cancellation")
        } catch {
            // Expected cancellation / URLError(.cancelled).
        }
        let elapsed = cancelStart.duration(to: startedClock.now)
        #expect(elapsed < .seconds(5))
    }
}
