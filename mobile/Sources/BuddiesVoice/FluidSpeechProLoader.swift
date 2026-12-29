import CoreML
import FluidAudio
import Foundation
import os

/// Downloads and loads `FluidVoice-Labs/fluid-speech-pro-coreml` (Fluid Speech Pro 1.0, CC BY 4.0)
/// through the configured `ModelRegistry.baseURL` (Cloudflare R2 CDN by default) into upstream
/// `FluidAudio.AsrModels` for use with `SlidingWindowAsrManager`.
public enum FluidSpeechProLoader {
    public static let repoPath = "FluidVoice-Labs/fluid-speech-pro-coreml"
    public static let cacheFolderName = "fluid-speech-pro-coreml"

    public static let requiredBundles: [String] = [
        "Preprocessor.mlmodelc",
        "Encoder.mlmodelc",
        "Decoder.mlmodelc",
        "JointDecision.mlmodelc",
    ]
    public static let vocabularyFileName = "parakeet_vocab.json"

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
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> AsrModels {
        VoiceModelRegistry.configureDefaultMirrorIfNeeded()
        let cacheDir = try directory ?? defaultCacheDirectory()
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)

        if !isCacheReady(at: cacheDir) {
            onProgress?(0.0)
            try await downloadMissingFiles(to: cacheDir, onProgress: onProgress)
        }

        // Transition UI to CoreML compilation / loading state.
        onProgress?(1.0)
        return try await loadLocal(from: cacheDir)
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

    // MARK: - Private Download Pipeline

    private static func downloadMissingFiles(
        to cacheDir: URL,
        onProgress: (@Sendable (Double) -> Void)?
    ) async throws {
        let baseURL = ModelRegistry.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let treeURLString = "\(baseURL)/api/models/\(repoPath)/tree/main?recursive=true"
        guard let treeURL = URL(string: treeURLString) else {
            throw LoaderError.invalidURL(treeURLString)
        }

        let (treeData, treeResponse) = try await URLSession.shared.data(from: treeURL)
        guard let http = treeResponse as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw LoaderError.invalidTreeResponse
        }
        let entries = try JSONDecoder().decode([RemoteEntry].self, from: treeData)
        let files = selectRequiredFiles(from: entries)
        guard !files.isEmpty else {
            throw LoaderError.invalidTreeResponse
        }

        let totalBytes = files.reduce(Int64(0)) { $0 + Int64(max(0, $1.size ?? 0)) }
        let tracker = ByteProgressTracker(totalBytes: totalBytes, onProgress: onProgress)

        let fm = FileManager.default
        var pending: [RemoteEntry] = []
        for entry in files {
            let dest = cacheDir.appendingPathComponent(entry.path)
            let expected = entry.size ?? -1
            if fm.fileExists(atPath: dest.path),
               let attrs = try? fm.attributesOfItem(atPath: dest.path),
               let localSize = attrs[.size] as? Int,
               (expected < 0 || localSize == expected) {
                tracker.addCompleted(Int64(max(0, expected > 0 ? expected : localSize)))
            } else {
                pending.append(entry)
            }
        }

        // Download remaining files sequentially (large 613 MB encoder saturates R2 edge bandwidth,
        // while tiny metadata files take ~20ms each on HTTP/2 connection reuse).
        for entry in pending {
            try Task.checkCancellation()
            try await downloadSingleFile(
                entry: entry,
                baseURL: baseURL,
                cacheDir: cacheDir,
                tracker: tracker
            )
        }

        guard isCacheReady(at: cacheDir) else {
            throw LoaderError.missingRequiredFile(cacheFolderName)
        }
    }

    private static func downloadSingleFile(
        entry: RemoteEntry,
        baseURL: String,
        cacheDir: URL,
        tracker: ByteProgressTracker
    ) async throws {
        let encodedPath = entry.path
            .split(separator: "/")
            .map { segment in
                String(segment).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String(segment)
            }
            .joined(separator: "/")
        let urlString = "\(baseURL)/\(repoPath)/resolve/main/\(encodedPath)"
        guard let url = URL(string: urlString) else {
            throw LoaderError.invalidURL(urlString)
        }

        let dest = cacheDir.appendingPathComponent(entry.path)
        let parent = dest.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)

        let expectedSize = entry.size ?? -1
        let delegate = StreamingDownloadDelegate { bytesWritten in
            tracker.updateInFlight(bytesWritten)
        }
        let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        let tempURL = try await delegate.download(url: url, using: session, path: entry.path)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        if expectedSize > 0 {
            let attrs = try FileManager.default.attributesOfItem(atPath: tempURL.path)
            let actualSize = (attrs[.size] as? Int) ?? 0
            guard actualSize == expectedSize else {
                throw LoaderError.sizeMismatch(path: entry.path, expected: expectedSize, actual: actualSize)
            }
        }

        if FileManager.default.fileExists(atPath: dest.path) {
            try FileManager.default.removeItem(at: dest)
        }
        try FileManager.default.moveItem(at: tempURL, to: dest)
        tracker.finishFile(bytes: Int64(max(0, expectedSize)))
    }
}

private final class ByteProgressTracker: Sendable {
    private struct State {
        var completedBytes: Int64 = 0
        var inFlightBytes: Int64 = 0
        var lastReported: Double = -1
    }

    private let totalBytes: Int64
    private let onProgress: (@Sendable (Double) -> Void)?
    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    init(totalBytes: Int64, onProgress: (@Sendable (Double) -> Void)?) {
        self.totalBytes = totalBytes
        self.onProgress = onProgress
    }

    func addCompleted(_ bytes: Int64) {
        let fraction = lock.withLock { state -> Double? in
            state.completedBytes += bytes
            return nextEmission(&state)
        }
        if let fraction { onProgress?(fraction) }
    }

    func updateInFlight(_ bytes: Int64) {
        let fraction = lock.withLock { state -> Double? in
            state.inFlightBytes = bytes
            return nextEmission(&state)
        }
        if let fraction { onProgress?(fraction) }
    }

    func finishFile(bytes: Int64) {
        let fraction = lock.withLock { state -> Double? in
            state.completedBytes += max(bytes, state.inFlightBytes)
            state.inFlightBytes = 0
            return nextEmission(&state)
        }
        if let fraction { onProgress?(fraction) }
    }

    private func nextEmission(_ state: inout State) -> Double? {
        guard totalBytes > 0 else { return nil }
        let ratio = Double(state.completedBytes + state.inFlightBytes) / Double(totalBytes)
        let clamped = min(max(ratio, 0.0), 0.99)
        guard abs(clamped - state.lastReported) >= 0.005 || state.lastReported < 0 else {
            return nil
        }
        state.lastReported = clamped
        return clamped
    }
}

private final class StreamingDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let onBytes: @Sendable (Int64) -> Void
    private let lock = OSAllocatedUnfairLock<CheckedContinuation<URL, Error>?>(initialState: nil)
    private var requestPath: String = ""
    private var movedTempURL: URL?

    init(onBytes: @escaping @Sendable (Int64) -> Void) {
        self.onBytes = onBytes
    }

    func download(url: URL, using session: URLSession, path: String) async throws -> URL {
        self.requestPath = path
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.withLock { $0 = continuation }
                let task = session.downloadTask(with: url)
                task.resume()
            }
        } onCancel: {
            session.invalidateAndCancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        onBytes(totalBytesWritten)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        if let http = downloadTask.response as? HTTPURLResponse,
           !(200..<300).contains(http.statusCode) {
            finish(with: .failure(FluidSpeechProLoader.LoaderError.downloadFailed(
                path: requestPath,
                statusCode: http.statusCode
            )))
            return
        }

        let staging = FileManager.default.temporaryDirectory
            .appendingPathComponent("fsp-\(UUID().uuidString).tmp")
        do {
            try FileManager.default.moveItem(at: location, to: staging)
            movedTempURL = staging
            finish(with: .success(staging))
        } catch {
            finish(with: .failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            finish(with: .failure(error))
        }
    }

    private func finish(with result: Result<URL, Error>) {
        let continuation = lock.withLock { cont -> CheckedContinuation<URL, Error>? in
            let current = cont
            cont = nil
            return current
        }
        continuation?.resume(with: result)
    }
}
