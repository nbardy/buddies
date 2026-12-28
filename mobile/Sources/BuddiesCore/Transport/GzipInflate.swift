import Foundation
import zlib

/// Errors thrown during gzip compression or decompression.
public enum GzipError: Error, LocalizedError, Sendable, Equatable {
    case invalidHeader
    case decompressionFailed(code: Int32, message: String)
    case compressionFailed(code: Int32, message: String)
    case outputLimitExceeded(limit: Int)
    case truncatedStream

    public var errorDescription: String? {
        switch self {
        case .invalidHeader:
            return "Input data does not begin with a valid gzip header."
        case .decompressionFailed(let code, let message):
            return "Gzip decompression failed (\(code)): \(message)"
        case .compressionFailed(let code, let message):
            return "Gzip compression failed (\(code)): \(message)"
        case .outputLimitExceeded(let limit):
            return "Decompressed gzip payload exceeded limit of \(limit) bytes."
        case .truncatedStream:
            return "Gzip stream ended unexpectedly before completion."
        }
    }
}

/// RFC-1952 gzip compression and decompression backed by system `zlib`.
public enum GzipInflate {
    /// Default 64 MiB safety cap to prevent zip-bomb OOM crashes.
    public static let defaultMaxOutputBytes = 64 * 1024 * 1024
    private static let chunkSize = 64 * 1024

    /// Checks whether `data` starts with the RFC-1952 gzip magic bytes (`0x1f, 0x8b`).
    public static func isGzipped(_ data: Data) -> Bool {
        guard data.count >= 2 else { return false }
        let start = data.startIndex
        return data[start] == 0x1f && data[data.index(after: start)] == 0x8b
    }

    /// Decompresses a gzip stream with an upper bound on output bytes.
    public static func gunzip(
        _ data: Data,
        maxOutputBytes: Int = defaultMaxOutputBytes
    ) throws -> Data {
        guard isGzipped(data) else {
            throw GzipError.invalidHeader
        }
        guard maxOutputBytes >= 0 else {
            throw GzipError.outputLimitExceeded(limit: maxOutputBytes)
        }

        var stream = z_stream()
        let initStatus = inflateInit2_(
            &stream,
            15 + 32, // 15-bit window + automatic gzip/zlib header detection
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard initStatus == Z_OK else {
            throw GzipError.decompressionFailed(code: initStatus, message: zlibMessage(from: stream))
        }
        defer {
            inflateEnd(&stream)
        }

        var output = Data()
        var scratch = [UInt8](repeating: 0, count: chunkSize)

        try data.withUnsafeBytes { rawInput in
            guard let basePtr = rawInput.bindMemory(to: Bytef.self).baseAddress else {
                throw GzipError.invalidHeader
            }

            var inputOffset = 0
            let totalInput = rawInput.count

            while true {
                if stream.avail_in == 0 && inputOffset < totalInput {
                    let remaining = totalInput - inputOffset
                    let feed = min(remaining, Int(uInt.max))
                    stream.next_in = UnsafeMutablePointer(mutating: basePtr.advanced(by: inputOffset))
                    stream.avail_in = uInt(feed)
                    inputOffset += feed
                }

                let status: Int32 = try scratch.withUnsafeMutableBufferPointer { buffer in
                    stream.next_out = buffer.baseAddress
                    stream.avail_out = uInt(buffer.count)

                    let code = inflate(&stream, Z_NO_FLUSH)
                    let produced = buffer.count - Int(stream.avail_out)
                    if produced > 0 {
                        if produced > maxOutputBytes - output.count {
                            throw GzipError.outputLimitExceeded(limit: maxOutputBytes)
                        }
                        output.append(buffer.baseAddress!, count: produced)
                    }
                    return code
                }

                if status == Z_STREAM_END {
                    // Handle concatenated gzip members if additional gzipped bytes remain.
                    let hasMoreInput = stream.avail_in > 0 || inputOffset < totalInput
                    if hasMoreInput {
                        let resetStatus = inflateReset(&stream)
                        guard resetStatus == Z_OK else {
                            throw GzipError.decompressionFailed(code: resetStatus, message: zlibMessage(from: stream))
                        }
                        continue
                    }
                    break
                } else if status == Z_OK {
                    continue
                } else if status == Z_BUF_ERROR {
                    if stream.avail_in == 0 && inputOffset >= totalInput {
                        throw GzipError.truncatedStream
                    }
                    // Guard against infinite spin if zlib makes no forward progress on a corrupt stream.
                    throw GzipError.decompressionFailed(code: status, message: zlibMessage(from: stream))
                } else {
                    throw GzipError.decompressionFailed(code: status, message: zlibMessage(from: stream))
                }
            }
        }

        return output
    }

    /// Compresses `data` into RFC-1952 gzip format.
    public static func gzip(_ data: Data) throws -> Data {
        var stream = z_stream()
        let initStatus = deflateInit2_(
            &stream,
            Z_DEFAULT_COMPRESSION,
            Z_DEFLATED,
            15 + 16, // 15-bit window + gzip wrapper
            8,
            Z_DEFAULT_STRATEGY,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard initStatus == Z_OK else {
            throw GzipError.compressionFailed(code: initStatus, message: zlibMessage(from: stream))
        }
        defer {
            deflateEnd(&stream)
        }

        var output = Data()
        var scratch = [UInt8](repeating: 0, count: chunkSize)

        try data.withUnsafeBytes { rawInput in
            let basePtr = rawInput.bindMemory(to: Bytef.self).baseAddress
            var inputOffset = 0
            let totalInput = rawInput.count

            while true {
                if stream.avail_in == 0 && inputOffset < totalInput, let basePtr {
                    let remaining = totalInput - inputOffset
                    let feed = min(remaining, Int(uInt.max))
                    stream.next_in = UnsafeMutablePointer(mutating: basePtr.advanced(by: inputOffset))
                    stream.avail_in = uInt(feed)
                    inputOffset += feed
                }

                let flush: Int32 = (inputOffset >= totalInput) ? Z_FINISH : Z_NO_FLUSH
                let status: Int32 = scratch.withUnsafeMutableBufferPointer { buffer in
                    stream.next_out = buffer.baseAddress
                    stream.avail_out = uInt(buffer.count)

                    let code = deflate(&stream, flush)
                    let produced = buffer.count - Int(stream.avail_out)
                    if produced > 0 {
                        output.append(buffer.baseAddress!, count: produced)
                    }
                    return code
                }

                if status == Z_STREAM_END {
                    break
                } else if status == Z_OK || status == Z_BUF_ERROR {
                    continue
                } else {
                    throw GzipError.compressionFailed(code: status, message: zlibMessage(from: stream))
                }
            }
        }

        return output
    }

    private static func zlibMessage(from stream: z_stream) -> String {
        guard let msg = stream.msg else { return "unknown zlib error" }
        return String(cString: msg)
    }
}
