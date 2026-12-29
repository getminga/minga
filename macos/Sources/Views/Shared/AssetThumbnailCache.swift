import AppKit
import CoreGraphics
import Foundation
import ImageIO
import Observation

/// Content-addressed image metadata bound to one inline object inside a window (#5298, #5299).
public struct InlineObjectAssetMetadata: Equatable, Sendable {
    public let objectID: UInt32
    public let sha256: String
    public let mediaType: String
    public let byteSize: UInt32
    public let filename: String

    public init(objectID: UInt32, sha256: String, mediaType: String, byteSize: UInt32, filename: String) {
        self.objectID = objectID
        self.sha256 = sha256
        self.mediaType = mediaType
        self.byteSize = byteSize
        self.filename = filename
    }
}

/// Which message surface a `gui_message_images` (`0xC3`) snapshot belongs to (#5299).
nonisolated public enum MessageImageSurface: UInt8, Hashable, Sendable {
    case transcript = 0
    case queue = 1
}

/// One inline image span inside a sent transcript message or queued message (#5299).
nonisolated public struct MessageImageAttachment: Equatable, Sendable {
    public let startByte: UInt32
    public let endByte: UInt32
    public let label: String
    public let filename: String
    public let mediaType: String
    public let byteSize: UInt32
    public let sha256: String
    public let available: Bool

    public init(
        startByte: UInt32,
        endByte: UInt32,
        label: String,
        filename: String,
        mediaType: String,
        byteSize: UInt32,
        sha256: String,
        available: Bool
    ) {
        self.startByte = startByte
        self.endByte = endByte
        self.label = label
        self.filename = filename
        self.mediaType = mediaType
        self.byteSize = byteSize
        self.sha256 = sha256
        self.available = available
    }
}

/// Decoded image thumbnails and natural dimensions kept strictly in memory (#5298, #5299).
nonisolated public struct DecodedAssetImage: @unchecked Sendable {
    public let thumbnail: CGImage
    public let preview: CGImage
    public let pixelWidth: Int
    public let pixelHeight: Int

    public init(thumbnail: CGImage, preview: CGImage, pixelWidth: Int, pixelHeight: Int) {
        self.thumbnail = thumbnail
        self.preview = preview
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }
}

/// Pure off-main-thread decoder for attached image assets using ImageIO.
///
/// Applies EXIF orientation, takes the first frame for animated GIFs, centre-crops
/// a square thumbnail for the capsule icon slot, and downscales a preview image
/// fitted within `320 × 240 pt` (never upscaled).
nonisolated public enum AssetImageDecoder {
    public static let maxPreviewWidth: CGFloat = 320
    public static let maxPreviewHeight: CGFloat = 240
    public static let thumbnailPixels: Int = 24

    public static func decode(
        data: Data,
        thumbnailSize: Int = thumbnailPixels,
        maxPreviewSize: CGSize = CGSize(width: maxPreviewWidth, height: maxPreviewHeight)
    ) -> DecodedAssetImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0 else {
            return nil
        }

        // Always read frame 0 (first frame of a GIF) with EXIF orientation applied.
        guard let full = orientedImage(from: source, index: 0) else {
            return nil
        }

        let width = full.width
        let height = full.height
        guard width > 0, height > 0 else { return nil }

        guard let thumbnail = centerCroppedSquare(from: full, size: max(thumbnailSize, 1)),
              let preview = downscaledPreview(from: full, maxSize: maxPreviewSize) else {
            return nil
        }

        return DecodedAssetImage(
            thumbnail: thumbnail,
            preview: preview,
            pixelWidth: width,
            pixelHeight: height
        )
    }

    private static func orientedImage(from source: CGImageSource, index: Int) -> CGImage? {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
        let pixelWidth = (properties?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let pixelHeight = (properties?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        if pixelWidth > 0, pixelHeight > 0 {
            let maxDimension = max(pixelWidth, pixelHeight)
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxDimension,
                kCGImageSourceShouldCacheImmediately: true,
            ]
            if let transformed = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary) {
                return transformed
            }
        }
        return CGImageSourceCreateImageAtIndex(source, index, nil)
    }

    private static func centerCroppedSquare(from image: CGImage, size: Int) -> CGImage? {
        let side = min(image.width, image.height)
        guard side > 0 else { return nil }
        let cropX = (image.width - side) / 2
        let cropY = (image.height - side) / 2
        let cropRect = CGRect(x: cropX, y: cropY, width: side, height: side)
        guard let cropped = image.cropping(to: cropRect) else { return nil }
        guard let context = CGContext(
            data: nil,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        context.interpolationQuality = .high
        context.draw(cropped, in: CGRect(x: 0, y: 0, width: size, height: size))
        return context.makeImage()
    }

    private static func downscaledPreview(from image: CGImage, maxSize: CGSize) -> CGImage? {
        let srcW = CGFloat(image.width)
        let srcH = CGFloat(image.height)
        // Never upscale: if already within bounds, keep original dimensions.
        let scale = min(1.0, min(maxSize.width / srcW, maxSize.height / srcH))
        let dstW = max(Int((srcW * scale).rounded()), 1)
        let dstH = max(Int((srcH * scale).rounded()), 1)
        if dstW == image.width, dstH == image.height {
            return image
        }
        guard let context = CGContext(
            data: nil,
            width: dstW,
            height: dstH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: dstW, height: dstH))
        return context.makeImage()
    }
}

/// Content-addressed in-memory cache for image assets streamed over `asset_put` / `asset_release` (#5298, #5299).
///
/// Reassembles chunks in memory without writing full images to disk, decodes thumbnails
/// off the main thread with ImageIO, discards raw encoded bytes once decoded, and releases
/// cached entries when the BEAM sends `asset_release`.
@MainActor
@Observable
public final class AssetThumbnailCache {
    public struct ObjectKey: Hashable, Sendable {
        public let windowID: UInt16
        public let objectID: UInt32

        public init(windowID: UInt16, objectID: UInt32) {
            self.windowID = windowID
            self.objectID = objectID
        }
    }

    private struct PendingAssembly {
        let totalBytes: Int
        let mediaType: String
        var buffer: Data
        var receivedRanges: [Range<Int>]

        var isComplete: Bool {
            totalBytes == 0 || receivedRanges == [0..<totalBytes]
        }

        mutating func insertRange(_ newRange: Range<Int>) {
            guard !newRange.isEmpty else { return }
            var merged: [Range<Int>] = []
            var pendingRange = newRange
            var inserted = false

            for existing in receivedRanges {
                if existing.upperBound < pendingRange.lowerBound {
                    merged.append(existing)
                } else if pendingRange.upperBound < existing.lowerBound {
                    if !inserted {
                        merged.append(pendingRange)
                        inserted = true
                    }
                    merged.append(existing)
                } else {
                    pendingRange = min(existing.lowerBound, pendingRange.lowerBound)..<max(existing.upperBound, pendingRange.upperBound)
                }
            }
            if !inserted {
                merged.append(pendingRange)
            }
            receivedRanges = merged
        }
    }

    private var pending: [String: PendingAssembly] = [:]
    private var decoded: [String: DecodedAssetImage] = [:]
    private var bindings: [ObjectKey: InlineObjectAssetMetadata] = [:]
    private var messageImagesBySurface: [MessageImageSurface: [UInt64: [MessageImageAttachment]]] = [:]
    private var activeGenerations: [String: UInt64] = [:]
    private var nextGeneration: UInt64 = 1
    /// True while any asset still has chunks awaiting completion or an active background decode.
    public var hasPendingDecodes: Bool { !pending.isEmpty || !activeGenerations.isEmpty }

    /// Optional callback invoked when a thumbnail becomes available (for Metal redraws).
    @ObservationIgnored public var onThumbnailReady: (() -> Void)?

    private let decodeQueue = DispatchQueue(label: "minga.asset-thumbnail-decode", qos: .userInitiated)

    public init() {}

    /// Handles one `asset_put` chunk. Once all bytes arrive, dispatches off-main-thread decoding
    /// and discards the assembled source buffer after decoding finishes.
    public func putChunk(sha256: String, totalBytes: UInt32, offset: UInt32, mediaType: String, data: Data) {
        let total = Int(totalBytes)
        let start = Int(offset)
        guard !sha256.isEmpty, total >= 0, start >= 0 else { return }
        if decoded[sha256] != nil { return }

        var assembly: PendingAssembly
        if start == 0 || pending[sha256] == nil || pending[sha256]?.totalBytes != total {
            assembly = PendingAssembly(
                totalBytes: total,
                mediaType: mediaType,
                buffer: Data(repeating: 0, count: total),
                receivedRanges: []
            )
        } else if let existing = pending[sha256] {
            assembly = existing
        } else {
            return
        }

        let end = start + data.count
        guard end <= assembly.totalBytes else { return }
        if !data.isEmpty {
            assembly.buffer.replaceSubrange(start..<end, with: data)
            assembly.insertRange(start..<end)
        }
        pending[sha256] = assembly

        guard assembly.isComplete else { return }
        let completedData = assembly.buffer
        pending[sha256] = nil

        let generation = nextGeneration
        nextGeneration &+= 1
        activeGenerations[sha256] = generation

        decodeQueue.async { [weak self] in
            let image = AssetImageDecoder.decode(data: completedData)
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard self.activeGenerations[sha256] == generation else { return }
                self.activeGenerations[sha256] = nil
                guard let image else { return }
                self.decoded[sha256] = image
                self.onThumbnailReady?()
            }
        }
    }

    /// Drops an asset and any in-flight chunks or decode results for `sha256`.
    public func release(sha256: String) {
        pending[sha256] = nil
        activeGenerations[sha256] = nil
        if decoded.removeValue(forKey: sha256) != nil {
            onThumbnailReady?()
        }
    }

    /// Drops all cached assets and bindings, as on frontend reconnect.
    public func reset() {
        pending.removeAll()
        activeGenerations.removeAll()
        decoded.removeAll()
        bindings.removeAll()
        messageImagesBySurface.removeAll()
    }

    /// Replaces the inline image metadata for every message on `surface` (`0` transcript, `1` queue).
    public func setMessageImages(
        surface: MessageImageSurface,
        entries: [(messageID: UInt64, images: [MessageImageAttachment])]
    ) {
        var table: [UInt64: [MessageImageAttachment]] = [:]
        table.reserveCapacity(entries.count)
        for entry in entries where !entry.images.isEmpty {
            table[entry.messageID] = entry.images
        }
        messageImagesBySurface[surface] = table
    }

    /// Returns the ordered inline image spans for one message on `surface`, or empty if none.
    public func messageImages(surface: MessageImageSurface, messageID: UInt64) -> [MessageImageAttachment] {
        messageImagesBySurface[surface]?[messageID] ?? []
    }

    /// Replaces the inline-object asset bindings for one window.
    public func setBindings(windowID: UInt16, entries: [InlineObjectAssetMetadata]) {
        bindings = bindings.filter { $0.key.windowID != windowID }
        for entry in entries {
            bindings[ObjectKey(windowID: windowID, objectID: entry.objectID)] = entry
        }
    }

    /// Returns the asset metadata bound to `(windowID, objectID)`, if any.
    public func metadata(windowID: UInt16, objectID: UInt32) -> InlineObjectAssetMetadata? {
        bindings[ObjectKey(windowID: windowID, objectID: objectID)]
    }

    /// Returns the decoded image for `sha256`, if ready.
    public func image(forSHA256 sha256: String) -> DecodedAssetImage? {
        decoded[sha256]
    }

    /// Returns the decoded image for an inline object, if bound and decoded.
    public func image(windowID: UInt16, objectID: UInt32) -> DecodedAssetImage? {
        guard let meta = metadata(windowID: windowID, objectID: objectID) else { return nil }
        return decoded[meta.sha256]
    }

    /// Formats the detail line shown in the preview popover: `"1280 × 720 · PNG · 412 KB"`.
    nonisolated public static func formatDetails(image: DecodedAssetImage?, mediaType: String, byteSize: UInt32) -> String {
        var parts: [String] = []
        if let image {
            parts.append("\(image.pixelWidth) × \(image.pixelHeight)")
        }
        let format = formatLabel(for: mediaType)
        if !format.isEmpty {
            parts.append(format)
        }
        parts.append(formatSize(byteSize))
        return parts.joined(separator: " · ")
    }

    nonisolated private static func formatLabel(for mediaType: String) -> String {
        switch mediaType.lowercased() {
        case "image/png": "PNG"
        case "image/jpeg", "image/jpg": "JPEG"
        case "image/gif": "GIF"
        case "image/webp": "WebP"
        default: mediaType.split(separator: "/").last.map { $0.uppercased() } ?? ""
        }
    }

    nonisolated private static func formatSize(_ bytes: UInt32) -> String {
        if bytes < 1024 {
            return "\(bytes) B"
        }
        let kb = Double(bytes) / 1024.0
        if kb < 1024.0 {
            return "\(Int(kb.rounded())) KB"
        }
        let mb = kb / 1024.0
        return String(format: "%.1f MB", mb)
    }
}
