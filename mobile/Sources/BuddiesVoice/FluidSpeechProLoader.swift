import CoreML
import CryptoKit
import FluidAudio
import Foundation
import os

/// Downloads and loads `FluidVoice-Labs/fluid-speech-pro-coreml` (Fluid Speech Pro 1.0, CC BY 4.0)
/// through the configured `ModelRegistry.baseURL` (Cloudflare R2 CDN by default) into upstream
/// `FluidAudio.AsrModels` for use with `SlidingWindowAsrManager`.
public enum FluidSpeechProLoader {
    public static let repoPath = "FluidVoice-Labs/fluid-speech-pro-coreml"
    public static let cacheFolderName = "fluid-speech-pro-coreml"

    /// Files at or above this threshold download via parallel HTTP Range chunks with `.part` resume.
    public static let rangeThresholdBytes: Int64 = 16 * 1024 * 1024
    /// Chunk size used for parallel HTTP Range downloads and crash-safe resume checkpoints.
    public static let chunkSizeBytes: Int64 = 16 * 1024 * 1024
    /// Maximum concurrent HTTP Range streams per large file (matches R2 8-stream benchmark).
    public static let maxConcurrentRangeStreams = 8
    /// Maximum concurrent downloads for small files (`< rangeThresholdBytes`).
    public static let maxConcurrentSmallFiles = 6
    /// Maximum attempts per file/chunk on transient HTTP or network failures.
    public static let maxRetryAttempts = 3

    public static let requiredBundles: [String] = [
        "Preprocessor.mlmodelc",
        "Encoder.mlmodelc",
        "Decoder.mlmodelc",
        "JointDecision.mlmodelc",
    ]
    public static let vocabularyFileName = "parakeet_vocab.json"
    public static let partsFolderName = ".fsp-parts"

    public struct RemoteEntry: Decodable, Sendable, Equatable {
        public let type: String
        public let path: String
        public let size: Int?

        public init(type: String, path: String, size: Int?) {
            self.type = type
            self.path = path
            self.size = size
        }
    }

    public struct ByteRangeChunk: Sendable, Equatable {
        public let index: Int
        public let start: Int64
        public let end: Int64

        public var expectedLength: Int64 {
            end - start + 1
        }

        public init(index: Int, start: Int64, end: Int64) {
            self.index = index
            self.start = start
            self.end = end
        }
    }

    public enum LoaderError: LocalizedError, Sendable {
        case invalidURL(String)
        case invalidTreeResponse
        case missingRequiredFile(String)
        case downloadFailed(path: String, statusCode: Int)
        case sizeMismatch(path: String, expected: Int, actual: Int)
        case invalidVocabulary

        public var errorDescription: String? {
            switch self {
            case .invalidURL(let url):
                return "Invalid Fluid Speech Pro model URL: \(url)"
            case .invalidTreeResponse:
                return "Failed to list Fluid Speech Pro model files."
            case .missingRequiredFile(let path):
                return "Missing required Fluid Speech Pro model file: \(path)"
            case .downloadFailed(let path, let code):
                return "Failed to download \(path) (HTTP \(code))."
            case .sizeMismatch(let path, let expected, let actual):
                return "Downloaded \(path) size mismatch (expected \(expected) bytes, got \(actual))."
            case .invalidVocabulary:
                return "Failed to decode Fluid Speech Pro vocabulary."
            }
        }
    }

    /// Creates the default URLSession configuration tuned for parallel CDN model downloads.
    public static func defaultSessionConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.default
        config.httpMaximumConnectionsPerHost = max(maxConcurrentRangeStreams, maxConcurrentSmallFiles)
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 600
        config.waitsForConnectivity = true
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return config
    }

    /// Shared multiplexed download client reused across all Fluid Speech Pro files & chunks.
    private static let sharedClient = MultiplexedDownloadClient(configuration: defaultSessionConfiguration())

    /// Default local cache directory matching FluidAudio's ASR models root.
    public static func defaultCacheDirectory() throws -> URL {
        guard let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else {
            throw LoaderError.missingRequiredFile(cacheFolderName)
        }
        return appSupport
            .appendingPathComponent("FluidAudio/Models", isDirectory: true)
            .appendingPathComponent(cacheFolderName, isDirectory: true)
    }

    /// Directory holding resumable per-chunk `.part` files inside `cacheDir`.
    public static func partsDirectory(for cacheDir: URL) -> URL {
        cacheDir.appendingPathComponent(partsFolderName, isDirectory: true)
    }

    /// Stable, filesystem-safe key for a remote file path's resumable chunk folder.
    public static func partKey(for relativePath: String) -> String {
        let digest = SHA256.hash(data: Data(relativePath.utf8))
        return digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    /// Splits a file of `totalSize` bytes into inclusive byte-range chunks.
    public static func planByteRanges(
        totalSize: Int64,
        chunkSize: Int64 = chunkSizeBytes
    ) -> [ByteRangeChunk] {
        guard totalSize > 0, chunkSize > 0 else { return [] }
        var chunks: [ByteRangeChunk] = []
        var offset: Int64 = 0
        var index = 0
        while offset < totalSize {
            let end = min(totalSize - 1, offset + chunkSize - 1)
            chunks.append(ByteRangeChunk(index: index, start: offset, end: end))
            offset = end + 1
            index += 1
        }
        return chunks
    }

    /// Filters a HuggingFace/R2 recursive tree listing to only the required CoreML bundles & vocab.
    public static func selectRequiredFiles(from entries: [RemoteEntry]) -> [RemoteEntry] {
        entries.filter { entry in
            guard entry.type == "file", isSafeRelativePath(entry.path) else { return false }
            if entry.path == vocabularyFileName {
                return true
            }
            return requiredBundles.contains { bundle in
                entry.path.hasPrefix(bundle + "/")
            }
        }
    }

    /// Validates that a remote path stays strictly within the model cache folder.
    public static func isSafeRelativePath(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\\") else { return false }
        return path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
            !$0.isEmpty && $0 != "." && $0 != ".."
        }
    }

    /// Checks whether all required `.mlmodelc` bundles and vocabulary exist on disk.
    public static func isCacheReady(at directory: URL) -> Bool {
        let fm = FileManager.default
        let vocabURL = directory.appendingPathComponent(vocabularyFileName)
        guard fm.fileExists(atPath: vocabURL.path) else { return false }
        for bundle in requiredBundles {
            let bundleDir = directory.appendingPathComponent(bundle, isDirectory: true)
            let marker = bundleDir.appendingPathComponent("coremldata.bin")
            let weights = bundleDir.appendingPathComponent("weights/weight.bin")
            guard fm.fileExists(atPath: marker.path), fm.fileExists(atPath: weights.path) else {
                return false
            }
        }
        return true
    }

    /// Decodes `parakeet_vocab.json` (`{ "0": "<unk>", ... }`) into `[Int: String]`.
    public static func decodeVocabulary(from data: Data) throws -> [Int: String] {
        let raw = try JSONDecoder().decode([String: String].self, from: data)
        var vocab: [Int: String] = [:]
        vocab.reserveCapacity(raw.count)
        for (key, token) in raw {
            if let id = Int(key) {
                vocab[id] = token
            }
        }
        guard vocab.count >= 1000 else {
            throw LoaderError.invalidVocabulary
        }
        return vocab
    }

    /// Downloads (if missing/incomplete) and loads Fluid Speech Pro into `AsrModels`.
    /// Progress callback reports `0.0...0.99` during download and `1.0` once CoreML compilation begins.
    public static func downloadAndLoad(
        to directory: URL? = nil,
        onProgress: (@Sendable (Double) -> Void)? = nil,
        onSnapshot: (@Sendable (DownloadProgressSnapshot) -> Void)? = nil
    ) async throws -> AsrModels {
        VoiceModelRegistry.configureDefaultMirrorIfNeeded()
        let cacheDir = try directory ?? defaultCacheDirectory()
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)

        if !isCacheReady(at: cacheDir) {
            onProgress?(0.0)
            try await downloadMissingFiles(
                to: cacheDir,
                onProgress: onProgress,
                onSnapshot: onSnapshot
            )
        }

        // Transition UI to CoreML compilation / loading state.
        onProgress?(1.0)
        onSnapshot?(DownloadProgressSnapshot(
            fraction: 1.0,
            bytesDownloaded: 0,
            totalBytes: 0,
            bytesPerSecond: nil,
            isCompiling: true
        ))
        return try await loadLocal(from: cacheDir)
    }

    /// Downloads any missing/incomplete model files into `cacheDir` using a single shared URLSession,
    /// concurrent small-file transfers, and parallel HTTP Range chunked downloads with resume support.
    public static func downloadMissingFiles(
        to cacheDir: URL,
        baseURL: String? = nil,
        sessionConfiguration: URLSessionConfiguration? = nil,
        rangeThreshold: Int64 = rangeThresholdBytes,
        chunkSize: Int64 = chunkSizeBytes,
        maxConcurrentRangeStreams: Int = maxConcurrentRangeStreams,
        maxConcurrentSmallFiles: Int = maxConcurrentSmallFiles,
        onProgress: (@Sendable (Double) -> Void)? = nil,
        onSnapshot: (@Sendable (DownloadProgressSnapshot) -> Void)? = nil
    ) async throws {
        var mutableCacheDir = cacheDir
        try FileManager.default.createDirectory(at: mutableCacheDir, withIntermediateDirectories: true)
        // Re-downloadable 652 MB CoreML weights must stay out of iCloud device backups.
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        try? mutableCacheDir.setResourceValues(resourceValues)

        let resolvedBase = (baseURL ?? ModelRegistry.baseURL)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let treeURLString = "\(resolvedBase)/api/models/\(repoPath)/tree/main?recursive=true"
        guard let treeURL = URL(string: treeURLString) else {
            throw LoaderError.invalidURL(treeURLString)
        }

        let client: MultiplexedDownloadClient
        let ownsClient: Bool
        if let sessionConfiguration {
            client = MultiplexedDownloadClient(configuration: sessionConfiguration)
            ownsClient = true
        } else {
            client = sharedClient
            ownsClient = false
        }
        defer {
            if ownsClient {
                client.finishAndInvalidate()
            }
        }

        let (treeData, treeResponse) = try await client.data(for: URLRequest(url: treeURL))
        guard let http = treeResponse as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw LoaderError.invalidTreeResponse
        }
        let entries = try JSONDecoder().decode([RemoteEntry].self, from: treeData)
        let files = selectRequiredFiles(from: entries)
        guard !files.isEmpty else {
            throw LoaderError.invalidTreeResponse
        }

        let totalBytes = files.reduce(Int64(0)) { $0 + Int64(max(0, $1.size ?? 0)) }
        let tracker = ByteProgressTracker(
            totalBytes: totalBytes,
            onProgress: onProgress,
            onSnapshot: onSnapshot
        )

        let fm = FileManager.default
        var smallPending: [RemoteEntry] = []
        var largePending: [RemoteEntry] = []

        for entry in files {
            let dest = cacheDir.appendingPathComponent(entry.path)
            let expected = entry.size ?? -1
            if fm.fileExists(atPath: dest.path),
               let attrs = try? fm.attributesOfItem(atPath: dest.path),
               let localSize = attrs[.size] as? Int,
               (expected < 0 || localSize == expected) {
                tracker.addCompleted(Int64(max(0, expected > 0 ? expected : localSize)))
            } else if Int64(expected) >= rangeThreshold && expected > 0 {
                largePending.append(entry)
            } else {
                smallPending.append(entry)
            }
        }

        // Download small files concurrently (up to `maxConcurrentSmallFiles`).
        if !smallPending.isEmpty {
            try await withBoundedTaskGroup(
                items: smallPending,
                maxConcurrency: max(1, maxConcurrentSmallFiles)
            ) { entry in
                try await downloadSmallFile(
                    entry: entry,
                    baseURL: resolvedBase,
                    cacheDir: cacheDir,
                    client: client,
                    tracker: tracker
                )
            }
        }

        // Download large files via parallel HTTP Range chunks with resumable `.part` caching.
        for entry in largePending {
            try Task.checkCancellation()
            try await downloadLargeFileWithRanges(
                entry: entry,
                baseURL: resolvedBase,
                cacheDir: cacheDir,
                client: client,
                tracker: tracker,
                chunkSize: max(1, chunkSize),
                maxConcurrentStreams: max(1, maxConcurrentRangeStreams)
            )
        }

        guard isCacheReady(at: cacheDir) else {
            throw LoaderError.missingRequiredFile(cacheFolderName)
        }

        // Clean up empty `.fsp-parts` staging directory once every file is verified in place.
        let partsRoot = partsDirectory(for: cacheDir)
        if let contents = try? fm.contentsOfDirectory(atPath: partsRoot.path), contents.isEmpty {
            try? fm.removeItem(at: partsRoot)
        }

        tracker.emitFinal()
    }

    /// Loads already-downloaded Fluid Speech Pro CoreML bundles into `AsrModels`.
    public static func loadLocal(from directory: URL) async throws -> AsrModels {
        let vocabURL = directory.appendingPathComponent(vocabularyFileName)
        guard FileManager.default.fileExists(atPath: vocabURL.path) else {
            throw LoaderError.missingRequiredFile(vocabularyFileName)
        }
        let vocabData = try Data(contentsOf: vocabURL)
        let vocabulary = try decodeVocabulary(from: vocabData)

        let baseConfig = MLModelConfiguration()
        baseConfig.computeUnits = .cpuAndNeuralEngine

        let cpuConfig = MLModelConfiguration()
        cpuConfig.computeUnits = .cpuOnly

        let aneConfig = MLModelConfiguration()
        aneConfig.computeUnits = .cpuAndNeuralEngine

        // Pin preprocessor to CPU and Encoder/Decoder/Joint to CPU+ANE, matching
        // FluidAudio's default iOS/macOS background-safe Parakeet placement.
        let preprocessor = try await MLModel.load(
            contentsOf: directory.appendingPathComponent("Preprocessor.mlmodelc", isDirectory: true),
            configuration: cpuConfig
        )
        let encoder = try await MLModel.load(
            contentsOf: directory.appendingPathComponent("Encoder.mlmodelc", isDirectory: true),
            configuration: aneConfig
        )
        let decoder = try await MLModel.load(
            contentsOf: directory.appendingPathComponent("Decoder.mlmodelc", isDirectory: true),
            configuration: aneConfig
        )
        let joint = try await MLModel.load(
            contentsOf: directory.appendingPathComponent("JointDecision.mlmodelc", isDirectory: true),
            configuration: aneConfig
        )

        return AsrModels(
            encoder: encoder,
            preprocessor: preprocessor,
            decoder: decoder,
            joint: joint,
            configuration: baseConfig,
            vocabulary: vocabulary,
            version: .ultra
        )
    }

    // MARK: - Private Download Helpers

    private static func resolveFileURL(baseURL: String, entryPath: String) throws -> URL {
        let encodedPath = entryPath
            .split(separator: "/")
            .map { segment in
                String(segment).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String(segment)
            }
            .joined(separator: "/")
        let urlString = "\(baseURL)/\(repoPath)/resolve/main/\(encodedPath)"
        guard let url = URL(string: urlString) else {
            throw LoaderError.invalidURL(urlString)
        }
        return url
    }

    private static func downloadSmallFile(
        entry: RemoteEntry,
        baseURL: String,
        cacheDir: URL,
        client: MultiplexedDownloadClient,
        tracker: ByteProgressTracker
    ) async throws {
        let url = try resolveFileURL(baseURL: baseURL, entryPath: entry.path)
        let dest = cacheDir.appendingPathComponent(entry.path)
        let parent = dest.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)

        let expectedSize = entry.size ?? -1
        let tempURL = dest.appendingPathExtension("tmp-\(UUID().uuidString)")
        let progressKey = "file:\(entry.path)"
        defer {
            tracker.clearInFlight(key: progressKey)
            try? FileManager.default.removeItem(at: tempURL)
        }

        let written = try await withRetry(maxAttempts: maxRetryAttempts) {
            try? FileManager.default.removeItem(at: tempURL)
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            let result = try await client.downloadToFile(
                request: request,
                destination: tempURL,
                path: entry.path,
                onHeaders: nil,
                onBytesWritten: { bytes in
                    tracker.setInFlight(key: progressKey, bytes: bytes)
                }
            )
            guard (200..<300).contains(result.statusCode) else {
                throw LoaderError.downloadFailed(path: entry.path, statusCode: result.statusCode)
            }
            if expectedSize > 0 && result.bytesWritten != Int64(expectedSize) {
                throw LoaderError.sizeMismatch(
                    path: entry.path,
                    expected: expectedSize,
                    actual: Int(result.bytesWritten)
                )
            }
            return result.bytesWritten
        }

        try replaceItemAtomically(at: dest, with: tempURL)
        tracker.finishKey(key: progressKey, completedBytes: expectedSize > 0 ? Int64(expectedSize) : written)
    }

    private static func downloadLargeFileWithRanges(
        entry: RemoteEntry,
        baseURL: String,
        cacheDir: URL,
        client: MultiplexedDownloadClient,
        tracker: ByteProgressTracker,
        chunkSize: Int64,
        maxConcurrentStreams: Int
    ) async throws {
        let fm = FileManager.default
        let url = try resolveFileURL(baseURL: baseURL, entryPath: entry.path)
        let dest = cacheDir.appendingPathComponent(entry.path)
        let parent = dest.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)

        guard let rawExpected = entry.size, rawExpected > 0 else {
            try await downloadSmallFile(
                entry: entry,
                baseURL: baseURL,
                cacheDir: cacheDir,
                client: client,
                tracker: tracker
            )
            return
        }
        let totalSize = Int64(rawExpected)
        let chunks = planByteRanges(totalSize: totalSize, chunkSize: chunkSize)
        guard chunks.count > 1 else {
            try await downloadSmallFile(
                entry: entry,
                baseURL: baseURL,
                cacheDir: cacheDir,
                client: client,
                tracker: tracker
            )
            return
        }

        let filePartsDir = partsDirectory(for: cacheDir)
            .appendingPathComponent(partKey(for: entry.path), isDirectory: true)
        try fm.createDirectory(at: filePartsDir, withIntermediateDirectories: true)

        func partURL(for chunk: ByteRangeChunk) -> URL {
            filePartsDir.appendingPathComponent("chunk-\(chunk.index).part")
        }

        var missingChunks: [ByteRangeChunk] = []
        for chunk in chunks {
            let pURL = partURL(for: chunk)
            if fm.fileExists(atPath: pURL.path),
               let attrs = try? fm.attributesOfItem(atPath: pURL.path),
               let existingSize = attrs[.size] as? Int64,
               existingSize == chunk.expectedLength {
                tracker.addCompleted(existingSize)
            } else {
                // Remove stale/truncated `.part` so we never assemble corrupted bytes.
                try? fm.removeItem(at: pURL)
                missingChunks.append(chunk)
            }
        }

        if !missingChunks.isEmpty {
            let probeChunk = missingChunks[0]
            let probeTemp = filePartsDir.appendingPathComponent("chunk-\(probeChunk.index).tmp-\(UUID().uuidString)")
            let probeKey = "chunk:\(entry.path):\(probeChunk.index)"
            let headerBox = HeaderProbeBox()

            let probeTask = Task<Int64, Error> {
                defer { tracker.clearInFlight(key: probeKey) }
                var request = URLRequest(url: url)
                request.httpMethod = "GET"
                request.setValue("bytes=\(probeChunk.start)-\(probeChunk.end)", forHTTPHeaderField: "Range")
                do {
                    let result = try await client.downloadToFile(
                        request: request,
                        destination: probeTemp,
                        path: entry.path,
                        onHeaders: { response in
                            headerBox.resolve(with: .success(response.statusCode))
                        },
                        onBytesWritten: { bytes in
                            tracker.setInFlight(key: probeKey, bytes: bytes)
                        }
                    )
                    headerBox.resolve(with: .success(result.statusCode))
                    return result.bytesWritten
                } catch {
                    // Unblock headerBox.wait() when transport fails or cancels before headers arrive.
                    headerBox.resolve(with: .failure(error))
                    throw error
                }
            }

            let probeStatusCode: Int
            do {
                probeStatusCode = try await withTaskCancellationHandler {
                    try await headerBox.wait()
                } onCancel: {
                    probeTask.cancel()
                    headerBox.resolve(with: .failure(CancellationError()))
                }
            } catch {
                probeTask.cancel()
                _ = try? await probeTask.value
                try? fm.removeItem(at: probeTemp)
                throw error
            }

            if probeStatusCode == 206 {
                // Server supports byte ranges: keep probe chunk streaming while fanning out the rest.
                let remainingChunks = Array(missingChunks.dropFirst())
                let probeFinalURL = partURL(for: probeChunk)

                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask {
                        do {
                            let bytesWritten = try await probeTask.value
                            guard bytesWritten == probeChunk.expectedLength else {
                                try? FileManager.default.removeItem(at: probeTemp)
                                throw LoaderError.sizeMismatch(
                                    path: entry.path,
                                    expected: Int(probeChunk.expectedLength),
                                    actual: Int(bytesWritten)
                                )
                            }
                            try replaceItemAtomically(at: probeFinalURL, with: probeTemp)
                            tracker.finishKey(key: probeKey, completedBytes: probeChunk.expectedLength)
                        } catch {
                            try? FileManager.default.removeItem(at: probeTemp)
                            try Task.checkCancellation()
                            // Retry probe chunk cleanly if it failed transiently mid-stream.
                            try await downloadSingleChunkWithRetry(
                                chunk: probeChunk,
                                url: url,
                                entryPath: entry.path,
                                destination: probeFinalURL,
                                client: client,
                                tracker: tracker
                            )
                        }
                    }

                    if !remainingChunks.isEmpty {
                        group.addTask {
                            try await withBoundedTaskGroup(
                                items: remainingChunks,
                                maxConcurrency: max(1, maxConcurrentStreams - 1)
                            ) { chunk in
                                let chunkDest = filePartsDir.appendingPathComponent("chunk-\(chunk.index).part")
                                try await downloadSingleChunkWithRetry(
                                    chunk: chunk,
                                    url: url,
                                    entryPath: entry.path,
                                    destination: chunkDest,
                                    client: client,
                                    tracker: tracker
                                )
                            }
                        }
                    }

                    try await group.waitForAll()
                }
            } else if probeStatusCode == 200 {
                // Server ignored Range header; reuse this streaming response as the full file.
                let bytesWritten = try await probeTask.value
                guard bytesWritten == totalSize else {
                    try? fm.removeItem(at: probeTemp)
                    throw LoaderError.sizeMismatch(
                        path: entry.path,
                        expected: Int(totalSize),
                        actual: Int(bytesWritten)
                    )
                }
                try replaceItemAtomically(at: dest, with: probeTemp)
                try? fm.removeItem(at: filePartsDir)
                tracker.finishKey(key: probeKey, completedBytes: totalSize)
                return
            } else {
                probeTask.cancel()
                _ = try? await probeTask.value
                try? fm.removeItem(at: probeTemp)
                throw LoaderError.downloadFailed(path: entry.path, statusCode: probeStatusCode)
            }
        }

        // Assemble all verified `.part` chunks into a staging file, validate exact total size, then move into place.
        let assemblingURL = dest.appendingPathExtension("assembling-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: assemblingURL) }

        fm.createFile(atPath: assemblingURL.path, contents: nil)
        let outHandle = try FileHandle(forWritingTo: assemblingURL)
        defer { try? outHandle.close() }

        var assembledBytes: Int64 = 0
        for chunk in chunks {
            try Task.checkCancellation()
            let pURL = partURL(for: chunk)
            guard fm.fileExists(atPath: pURL.path) else {
                throw LoaderError.missingRequiredFile("\(entry.path)#chunk-\(chunk.index)")
            }
            let inHandle = try FileHandle(forReadingFrom: pURL)
            defer { try? inHandle.close() }
            while let data = try inHandle.read(upToCount: 512 * 1024), !data.isEmpty {
                try outHandle.write(contentsOf: data)
                assembledBytes += Int64(data.count)
            }
        }
        try outHandle.close()

        guard assembledBytes == totalSize else {
            throw LoaderError.sizeMismatch(
                path: entry.path,
                expected: Int(totalSize),
                actual: Int(assembledBytes)
            )
        }

        try replaceItemAtomically(at: dest, with: assemblingURL)
        try? fm.removeItem(at: filePartsDir)
    }

    private static func downloadSingleChunkWithRetry(
        chunk: ByteRangeChunk,
        url: URL,
        entryPath: String,
        destination: URL,
        client: MultiplexedDownloadClient,
        tracker: ByteProgressTracker
    ) async throws {
        let fm = FileManager.default
        let progressKey = "chunk:\(entryPath):\(chunk.index)"
        let tempURL = destination.appendingPathExtension("tmp-\(UUID().uuidString)")
        defer {
            tracker.clearInFlight(key: progressKey)
            try? fm.removeItem(at: tempURL)
        }

        try await withRetry(maxAttempts: maxRetryAttempts) {
            try? fm.removeItem(at: tempURL)
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.setValue("bytes=\(chunk.start)-\(chunk.end)", forHTTPHeaderField: "Range")
            let result = try await client.downloadToFile(
                request: request,
                destination: tempURL,
                path: entryPath,
                onHeaders: nil,
                onBytesWritten: { bytes in
                    tracker.setInFlight(key: progressKey, bytes: bytes)
                }
            )
            guard result.statusCode == 206 || result.statusCode == 200 else {
                throw LoaderError.downloadFailed(path: entryPath, statusCode: result.statusCode)
            }
            guard result.bytesWritten == chunk.expectedLength else {
                throw LoaderError.sizeMismatch(
                    path: entryPath,
                    expected: Int(chunk.expectedLength),
                    actual: Int(result.bytesWritten)
                )
            }
            try replaceItemAtomically(at: destination, with: tempURL)
        }

        tracker.finishKey(key: progressKey, completedBytes: chunk.expectedLength)
    }

    private static func replaceItemAtomically(at dest: URL, with source: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: dest.path) {
            _ = try fm.replaceItemAt(dest, withItemAt: source)
        } else {
            try fm.moveItem(at: source, to: dest)
        }
    }

    private static func isRetryable(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        if let loaderError = error as? LoaderError {
            switch loaderError {
            case .downloadFailed(_, let code):
                return code == 429 || (500..<600).contains(code)
            case .sizeMismatch:
                return true
            default:
                return false
            }
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .cancelled, .badURL, .unsupportedURL:
                return false
            default:
                return true
            }
        }
        return false
    }

    private static func withRetry<T: Sendable>(
        maxAttempts: Int,
        operation: () async throws -> T
    ) async throws -> T {
        var lastError: Error?
        for attempt in 1...max(1, maxAttempts) {
            try Task.checkCancellation()
            do {
                return try await operation()
            } catch {
                lastError = error
                guard attempt < maxAttempts, isRetryable(error) else {
                    throw error
                }
                let delayMs = Int64(400 * (1 << (attempt - 1)))
                try await Task.sleep(for: .milliseconds(delayMs))
            }
        }
        throw lastError ?? LoaderError.invalidTreeResponse
    }

    private static func withBoundedTaskGroup<Item: Sendable>(
        items: [Item],
        maxConcurrency: Int,
        operation: @escaping @Sendable (Item) async throws -> Void
    ) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            var iterator = items.makeIterator()
            var active = 0
            while active < maxConcurrency, let next = iterator.next() {
                group.addTask { try await operation(next) }
                active += 1
            }
            while try await group.next() != nil {
                if let next = iterator.next() {
                    group.addTask { try await operation(next) }
                }
            }
        }
    }
}

// MARK: - Progress Tracking

private final class ByteProgressTracker: Sendable {
    private struct Sample {
        let timestamp: TimeInterval
        let bytes: Int64
    }

    private struct State {
        var completedBytes: Int64 = 0
        var inFlightByKey: [String: Int64] = [:]
        var samples: [Sample] = []
        var lastReportedFraction: Double = -1
        var lastReportedTime: TimeInterval = 0
    }

    private let totalBytes: Int64
    private let onProgress: (@Sendable (Double) -> Void)?
    private let onSnapshot: (@Sendable (DownloadProgressSnapshot) -> Void)?
    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    init(
        totalBytes: Int64,
        onProgress: (@Sendable (Double) -> Void)?,
        onSnapshot: (@Sendable (DownloadProgressSnapshot) -> Void)?
    ) {
        self.totalBytes = totalBytes
        self.onProgress = onProgress
        self.onSnapshot = onSnapshot
    }

    func addCompleted(_ bytes: Int64) {
        let emission = lock.withLock { state -> (Double, DownloadProgressSnapshot)? in
            state.completedBytes += max(0, bytes)
            return maybeEmit(&state, force: false)
        }
        dispatch(emission)
    }

    func setInFlight(key: String, bytes: Int64) {
        let emission = lock.withLock { state -> (Double, DownloadProgressSnapshot)? in
            state.inFlightByKey[key] = max(0, bytes)
            return maybeEmit(&state, force: false)
        }
        dispatch(emission)
    }

    func clearInFlight(key: String) {
        let emission = lock.withLock { state -> (Double, DownloadProgressSnapshot)? in
            state.inFlightByKey.removeValue(forKey: key)
            return nil
        }
        dispatch(emission)
    }

    func finishKey(key: String, completedBytes: Int64) {
        let emission = lock.withLock { state -> (Double, DownloadProgressSnapshot)? in
            state.inFlightByKey.removeValue(forKey: key)
            state.completedBytes += max(0, completedBytes)
            return maybeEmit(&state, force: true)
        }
        dispatch(emission)
    }

    func emitFinal() {
        let emission = lock.withLock { state -> (Double, DownloadProgressSnapshot)? in
            state.inFlightByKey.removeAll()
            let now = ProcessInfo.processInfo.systemUptime
            let downloaded = totalBytes > 0 ? totalBytes : state.completedBytes
            let speed = computeSpeed(state: &state, now: now, downloaded: downloaded)
            let snapshot = DownloadProgressSnapshot(
                fraction: 0.99,
                bytesDownloaded: downloaded,
                totalBytes: totalBytes > 0 ? totalBytes : downloaded,
                bytesPerSecond: speed,
                isCompiling: false
            )
            return (0.99, snapshot)
        }
        dispatch(emission)
    }

    private func dispatch(_ emission: (Double, DownloadProgressSnapshot)?) {
        guard let (fraction, snapshot) = emission else { return }
        onProgress?(fraction)
        onSnapshot?(snapshot)
    }

    private func maybeEmit(_ state: inout State, force: Bool) -> (Double, DownloadProgressSnapshot)? {
        guard totalBytes > 0 else { return nil }
        let now = ProcessInfo.processInfo.systemUptime
        let inFlight = state.inFlightByKey.values.reduce(Int64(0), +)
        let downloaded = min(totalBytes, state.completedBytes + inFlight)
        let ratio = min(max(Double(downloaded) / Double(totalBytes), 0.0), 0.99)

        let speed = computeSpeed(state: &state, now: now, downloaded: downloaded)
        let fractionChanged = abs(ratio - state.lastReportedFraction) >= 0.005
        let timeElapsed = (now - state.lastReportedTime) >= 0.1
        guard force || state.lastReportedFraction < 0 || fractionChanged || timeElapsed else {
            return nil
        }

        state.lastReportedFraction = ratio
        state.lastReportedTime = now
        let snapshot = DownloadProgressSnapshot(
            fraction: ratio,
            bytesDownloaded: downloaded,
            totalBytes: totalBytes,
            bytesPerSecond: speed,
            isCompiling: false
        )
        return (ratio, snapshot)
    }

    private func computeSpeed(state: inout State, now: TimeInterval, downloaded: Int64) -> Double? {
        state.samples.append(Sample(timestamp: now, bytes: downloaded))
        let cutoff = now - 2.0
        if let firstValid = state.samples.firstIndex(where: { $0.timestamp >= cutoff }), firstValid > 0 {
            state.samples.removeFirst(firstValid)
        }
        guard let earliest = state.samples.first else { return nil }
        let dt = now - earliest.timestamp
        guard dt >= 0.05 else { return nil }
        let deltaBytes = downloaded - earliest.bytes
        guard deltaBytes >= 0 else { return nil }
        return Double(deltaBytes) / dt
    }
}

// MARK: - Header Probe Synchronization

private final class HeaderProbeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Int, Error>?
    private var continuation: CheckedContinuation<Int, Error>?

    func resolve(with outcome: Result<Int, Error>) {
        let cont: CheckedContinuation<Int, Error>?
        lock.lock()
        if result == nil {
            result = outcome
            cont = continuation
            continuation = nil
        } else {
            cont = nil
        }
        lock.unlock()
        cont?.resume(with: outcome)
    }

    func wait() async throws -> Int {
        try await withCheckedThrowingContinuation { cont in
            lock.lock()
            if let result {
                lock.unlock()
                cont.resume(with: result)
            } else {
                continuation = cont
                lock.unlock()
            }
        }
    }
}

// MARK: - Multiplexed Shared URLSession Client

private final class MultiplexedDownloadClient: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    struct TransferResult: Sendable {
        let statusCode: Int
        let bytesWritten: Int64
    }

    private final class ActiveTransfer: @unchecked Sendable {
        let destination: URL
        let path: String
        let onHeaders: (@Sendable (HTTPURLResponse) -> Void)?
        let onBytesWritten: (@Sendable (Int64) -> Void)?
        let continuation: CheckedContinuation<TransferResult, Error>
        var response: HTTPURLResponse?
        var fileHandle: FileHandle?
        var bytesWritten: Int64 = 0
        var writeError: Error?
        var settled = false

        init(
            destination: URL,
            path: String,
            onHeaders: (@Sendable (HTTPURLResponse) -> Void)?,
            onBytesWritten: (@Sendable (Int64) -> Void)?,
            continuation: CheckedContinuation<TransferResult, Error>
        ) {
            self.destination = destination
            self.path = path
            self.onHeaders = onHeaders
            self.onBytesWritten = onBytesWritten
            self.continuation = continuation
        }
    }

    private let lock = NSLock()
    private var transfers: [Int: ActiveTransfer] = [:]
    private let delegateQueue: OperationQueue
    private var session: URLSession!

    init(configuration: URLSessionConfiguration) {
        let queue = OperationQueue()
        queue.name = "com.buddies.voice.fsp-downloads"
        queue.maxConcurrentOperationCount = 1
        self.delegateQueue = queue
        super.init()
        self.session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await session.data(for: request)
    }

    func finishAndInvalidate() {
        session.finishTasksAndInvalidate()
    }

    func downloadToFile(
        request: URLRequest,
        destination: URL,
        path: String,
        onHeaders: (@Sendable (HTTPURLResponse) -> Void)?,
        onBytesWritten: (@Sendable (Int64) -> Void)?
    ) async throws -> TransferResult {
        let task = session.dataTask(with: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let transfer = ActiveTransfer(
                    destination: destination,
                    path: path,
                    onHeaders: onHeaders,
                    onBytesWritten: onBytesWritten,
                    continuation: continuation
                )
                lock.lock()
                transfers[task.taskIdentifier] = transfer
                lock.unlock()
                if Task.isCancelled {
                    task.cancel()
                } else {
                    task.resume()
                }
            }
        } onCancel: {
            task.cancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let transfer = transfer(for: dataTask.taskIdentifier) else {
            completionHandler(.cancel)
            return
        }
        guard let http = response as? HTTPURLResponse else {
            transfer.writeError = FluidSpeechProLoader.LoaderError.downloadFailed(path: transfer.path, statusCode: -1)
            completionHandler(.cancel)
            return
        }

        transfer.response = http
        transfer.onHeaders?(http)

        guard http.statusCode == 200 || http.statusCode == 206 else {
            transfer.writeError = FluidSpeechProLoader.LoaderError.downloadFailed(
                path: transfer.path,
                statusCode: http.statusCode
            )
            completionHandler(.cancel)
            return
        }

        let fm = FileManager.default
        try? fm.removeItem(at: transfer.destination)
        fm.createFile(atPath: transfer.destination.path, contents: nil)
        do {
            transfer.fileHandle = try FileHandle(forWritingTo: transfer.destination)
            completionHandler(.allow)
        } catch {
            transfer.writeError = error
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let transfer = transfer(for: dataTask.taskIdentifier),
              transfer.writeError == nil,
              let handle = transfer.fileHandle else {
            return
        }
        do {
            try handle.write(contentsOf: data)
            transfer.bytesWritten += Int64(data.count)
            transfer.onBytesWritten?(transfer.bytesWritten)
        } catch {
            transfer.writeError = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let transfer = removeTransfer(for: task.taskIdentifier) else { return }
        if let handle = transfer.fileHandle {
            try? handle.close()
            transfer.fileHandle = nil
        }

        guard !transfer.settled else { return }
        transfer.settled = true

        if let writeError = transfer.writeError {
            try? FileManager.default.removeItem(at: transfer.destination)
            transfer.continuation.resume(throwing: writeError)
            return
        }
        if let error {
            try? FileManager.default.removeItem(at: transfer.destination)
            transfer.continuation.resume(throwing: error)
            return
        }
        guard let http = transfer.response else {
            try? FileManager.default.removeItem(at: transfer.destination)
            transfer.continuation.resume(
                throwing: FluidSpeechProLoader.LoaderError.downloadFailed(path: transfer.path, statusCode: -1)
            )
            return
        }
        transfer.continuation.resume(
            returning: TransferResult(statusCode: http.statusCode, bytesWritten: transfer.bytesWritten)
        )
    }

    private func transfer(for taskIdentifier: Int) -> ActiveTransfer? {
        lock.lock()
        defer { lock.unlock() }
        return transfers[taskIdentifier]
    }

    private func removeTransfer(for taskIdentifier: Int) -> ActiveTransfer? {
        lock.lock()
        defer { lock.unlock() }
        return transfers.removeValue(forKey: taskIdentifier)
    }
}
