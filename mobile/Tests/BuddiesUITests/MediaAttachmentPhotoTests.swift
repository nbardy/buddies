@testable import BuddiesUI
import BuddiesCore
import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

struct MediaAttachmentPhotoTests {
    private func encoded(_ type: UTType) throws -> Data {
        let context = try #require(CGContext(
            data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        let image = try #require(context.makeImage())
        let out = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return out as Data
    }

    @Test("A HEIC photo is sent as JPEG, which every browser shows")
    func heicBecomesJPEG() throws {
        let upload = try #require(MediaAttachmentUpload.photo(try encoded(.heic)))
        #expect(upload.mimeType == "image/jpeg")
        #expect(upload.filename.hasSuffix(".jpg"))
        #expect(upload.data.starts(with: [0xFF, 0xD8]))
    }

    @Test("A PNG photo keeps its bytes")
    func pngPassesThrough() throws {
        let png = try encoded(.png)
        let upload = try #require(MediaAttachmentUpload.photo(png))
        #expect(upload.mimeType == "image/png")
        #expect(upload.data == png)
    }
}
