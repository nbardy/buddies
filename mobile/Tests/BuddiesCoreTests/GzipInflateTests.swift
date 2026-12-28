import BuddiesCore
import Foundation
import Testing

@Suite("GzipInflate")
struct GzipInflateTests {
    @Test("isGzipped detects RFC-1952 magic bytes only")
    func isGzippedDetection() {
        #expect(GzipInflate.isGzipped(Data([0x1f, 0x8b, 0x08])) == true)
        #expect(GzipInflate.isGzipped(Data([0x1f, 0x8b])) == true)
        #expect(GzipInflate.isGzipped(Data([0x1f])) == false)
        #expect(GzipInflate.isGzipped(Data()) == false)
        #expect(GzipInflate.isGzipped(Data("{\"type\":\"hello\"}".utf8)) == false)
    }

    @Test("gzip and gunzip round-trip empty, small, and 200KB JSON payloads")
    func roundTripPayloads() throws {
        // Empty payload
        let emptyCompressed = try GzipInflate.gzip(Data())
        #expect(GzipInflate.isGzipped(emptyCompressed))
        #expect(try GzipInflate.gunzip(emptyCompressed) == Data())

        // Small payload
        let small = Data("Hello, Buddies native iOS!".utf8)
        let smallCompressed = try GzipInflate.gzip(small)
        #expect(GzipInflate.isGzipped(smallCompressed))
        #expect(try GzipInflate.gunzip(smallCompressed) == small)

        // Large (~200KB) JSON payload
        let item = #"{"id":"conv_0001","label":"Refactor WebSocket transport","provider":"claude","cwd":"/Users/dev/git/buddies"}"#
        let repeated = Array(repeating: item, count: 2_000).joined(separator: ",")
        let largeJSON = Data("[\(repeated)]".utf8)
        #expect(largeJSON.count > 200_000)

        let largeCompressed = try GzipInflate.gzip(largeJSON)
        #expect(GzipInflate.isGzipped(largeCompressed))
        #expect(largeCompressed.count < largeJSON.count / 5)
        #expect(try GzipInflate.gunzip(largeCompressed) == largeJSON)
    }

    @Test("gunzip concatenates multi-member gzip streams")
    func multiMemberGzipStream() throws {
        let part1 = Data("First member payload. ".utf8)
        let part2 = Data("Second member payload.".utf8)
        let combinedCompressed = try GzipInflate.gzip(part1) + GzipInflate.gzip(part2)

        let decompressed = try GzipInflate.gunzip(combinedCompressed)
        #expect(decompressed == part1 + part2)
    }

    @Test("gunzip rejects invalid header and empty input")
    func invalidHeaderError() {
        #expect(throws: GzipError.invalidHeader) {
            _ = try GzipInflate.gunzip(Data("not gzipped".utf8))
        }
        #expect(throws: GzipError.invalidHeader) {
            _ = try GzipInflate.gunzip(Data())
        }
    }

    @Test("gunzip throws truncatedStream on cut-off gzip payload")
    func truncatedStreamError() throws {
        let original = Data(String(repeating: "abcdef0123456789", count: 500).utf8)
        let compressed = try GzipInflate.gzip(original)
        let truncated = compressed.prefix(max(4, compressed.count / 2))

        #expect(throws: GzipError.truncatedStream) {
            _ = try GzipInflate.gunzip(Data(truncated))
        }
    }

    @Test("gunzip enforces outputLimitExceeded zip-bomb cap")
    func outputLimitCap() throws {
        let payload = Data(repeating: 0x41, count: 100_000)
        let compressed = try GzipInflate.gzip(payload)
        #expect(compressed.count < 1_000)

        #expect(throws: GzipError.outputLimitExceeded(limit: 4_096)) {
            _ = try GzipInflate.gunzip(compressed, maxOutputBytes: 4_096)
        }
        #expect(throws: GzipError.outputLimitExceeded(limit: -1)) {
            _ = try GzipInflate.gunzip(compressed, maxOutputBytes: -1)
        }
    }
}
