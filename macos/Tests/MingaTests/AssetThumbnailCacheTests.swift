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

    @Test("strips terminal brackets from inline image captions")
    func stripsBracketsFromCaption() {
        #expect(ImageCapsuleStyle.caption(for: "[Image 1]") == "Image 1")
        #expect(ImageCapsuleStyle.caption(for: "󰋩 [Image 2]") == "Image 2")
        #expect(ImageCapsuleStyle.caption(for: "Image 3") == "Image 3")
    }

    @Test("splits sent and queued message text by UTF-8 byte spans including multibyte characters")
    func splitsMessageTextByByteSpans() {
        // "Café " is 6 UTF-8 bytes (é is 2 bytes). "[Image 1]" is 9 bytes (6..<15).
        // " and " is 5 bytes (15..<20). "[Image 2]" is 9 bytes (20..<29).
        let text = "Café [Image 1] and [Image 2] done"
        let img1 = MessageImageAttachment(
            startByte: 6, endByte: 15, label: "[Image 1]", filename: "before.png",
            mediaType: "image/png", byteSize: 1024, sha256: String(repeating: "a", count: 64), available: true
        )
        let img2 = MessageImageAttachment(
            startByte: 20, endByte: 29, label: "[Image 2]", filename: "after.png",
            mediaType: "image/png", byteSize: 2048, sha256: "", available: false
        )

        let segments = MessageImageSegments.split(text: text, images: [img2, img1])
        #expect(segments == [
            .text("Café "),
            .image(img1),
            .text(" and "),
            .image(img2),
            .text(" done"),
        ])
    }

    @Test("ignores out-of-range or non-boundary byte spans without crashing")
    func ignoresMalformedSpans() {
        let text = "é [Image 1]"
        let badMidUTF8 = MessageImageAttachment(
            startByte: 1, endByte: 3, label: "[Image 0]", filename: "bad.png",
            mediaType: "image/png", byteSize: 10, sha256: "abc", available: true
        )
        let good = MessageImageAttachment(
            startByte: 3, endByte: 12, label: "[Image 1]", filename: "ok.png",
            mediaType: "image/png", byteSize: 10, sha256: "def", available: true
        )
        let pastEnd = MessageImageAttachment(
            startByte: 12, endByte: 99, label: "[Image 2]", filename: "oob.png",
            mediaType: "image/png", byteSize: 10, sha256: "ghi", available: true
        )
        let absentOffPreview = MessageImageAttachment(
            startByte: 0, endByte: 0, label: "[Image 3]", filename: "line5.png",
            mediaType: "image/png", byteSize: 10, sha256: "jkl", available: true
        )

        let segments = MessageImageSegments.split(text: text, images: [absentOffPreview, badMidUTF8, good, pastEnd])
        #expect(segments == [.text("é "), .image(good)])
    }

    @Test("stores, replaces, and clears per-surface message image spans")
    @MainActor
    func storesMessageImagesPerSurface() {
        let cache = AssetThumbnailCache()
        let img = MessageImageAttachment(
            startByte: 0, endByte: 9, label: "[Image 1]", filename: "shot.png",
            mediaType: "image/png", byteSize: 512, sha256: String(repeating: "c", count: 64), available: true
        )

        cache.setMessageImages(surface: .transcript, entries: [(messageID: 42, images: [img])])
        cache.setMessageImages(surface: .queue, entries: [(messageID: 7, images: [img])])

        #expect(cache.messageImages(surface: .transcript, messageID: 42) == [img])
        #expect(cache.messageImages(surface: .queue, messageID: 7) == [img])
        #expect(cache.messageImages(surface: .transcript, messageID: 7).isEmpty)

        cache.setMessageImages(surface: .transcript, entries: [])
        #expect(cache.messageImages(surface: .transcript, messageID: 42).isEmpty)
        #expect(cache.messageImages(surface: .queue, messageID: 7) == [img])

        cache.reset()
        #expect(cache.messageImages(surface: .queue, messageID: 7).isEmpty)
    }
}
