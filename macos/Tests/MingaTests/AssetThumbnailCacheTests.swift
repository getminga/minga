/// Tests for in-memory image asset thumbnail decoding, cropping, and formatting (#5298).

@testable import MingaUI
import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

@Suite("Asset thumbnail cache")
struct AssetThumbnailCacheTests {
    private static func makePNG(width: Int, height: Int, orientation: Int? = nil) -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1.0)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = context.makeImage()!

        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
        var props: [CFString: Any] = [:]
        if let orientation {
            props[kCGImagePropertyOrientation] = orientation
        }
        CGImageDestinationAddImage(destination, image, props as CFDictionary)
        CGImageDestinationFinalize(destination)
        return data as Data
    }

    @Test("decodes square centre-cropped thumbnail and never upscales preview")
    func decodesWithoutUpscaling() {
        let data = Self.makePNG(width: 120, height: 60)
        let decoded = AssetImageDecoder.decode(data: data, thumbnailSize: 24)
        #expect(decoded != nil)
        #expect(decoded?.pixelWidth == 120)
        #expect(decoded?.pixelHeight == 60)
        #expect(decoded?.thumbnail.width == 24)
        #expect(decoded?.thumbnail.height == 24)
        // Preview must not upscale beyond natural dimensions.
        #expect(decoded?.preview.width == 120)
        #expect(decoded?.preview.height == 60)
    }

    @Test("downscales large previews to fit 320 x 240")
    func downscalesLargePreview() {
        let data = Self.makePNG(width: 1280, height: 720)
        let decoded = AssetImageDecoder.decode(data: data, thumbnailSize: 24)
        #expect(decoded != nil)
        #expect(decoded!.preview.width <= 320)
        #expect(decoded!.preview.height <= 240)
    }

    @Test("applies EXIF orientation 6 (90 deg rotation)")
    func appliesExifOrientation() {
        let data = Self.makePNG(width: 100, height: 40, orientation: 6)
        let decoded = AssetImageDecoder.decode(data: data, thumbnailSize: 24)
        #expect(decoded != nil)
        #expect(decoded?.pixelWidth == 40)
        #expect(decoded?.pixelHeight == 100)
    }

    @Test("formats popover detail string")
    func formatsDetails() {
        let data = Self.makePNG(width: 1280, height: 720)
        let decoded = AssetImageDecoder.decode(data: data)
        let text = AssetThumbnailCache.formatDetails(image: decoded, mediaType: "image/png", byteSize: 421_888)
        #expect(text == "1280 × 720 · PNG · 412 KB")
    }

    @Test("restarted and overlapping chunks reassemble by interval instead of byte count")
    @MainActor
    func reassemblesChunksByInterval() async throws {
        let data = Self.makePNG(width: 48, height: 32)
        let split = data.count / 2
        let sha = String(repeating: "f", count: 64)
        let cache = AssetThumbnailCache()

        // First half arrives, then a restarted stream sends offset 0 again with duplicate overlap.
        cache.putChunk(sha256: sha, totalBytes: UInt32(data.count), offset: 0, mediaType: "image/png", data: data.prefix(split))
        cache.putChunk(sha256: sha, totalBytes: UInt32(data.count), offset: 0, mediaType: "image/png", data: data.prefix(split))

        // Wait briefly: must NOT have decoded prematurely from double-counted first half.
        try await Task.sleep(for: .milliseconds(50))
        #expect(cache.image(forSHA256: sha) == nil)

        // Second half completes the full range 0..<data.count.
        cache.putChunk(sha256: sha, totalBytes: UInt32(data.count), offset: UInt32(split), mediaType: "image/png", data: data.suffix(from: split))

        for _ in 0..<40 {
            if cache.image(forSHA256: sha) != nil { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let decoded = cache.image(forSHA256: sha)
        #expect(decoded?.pixelWidth == 48)
        #expect(decoded?.pixelHeight == 32)
    }
}
