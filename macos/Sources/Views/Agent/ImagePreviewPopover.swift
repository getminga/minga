import AppKit
import MingaProtocol
import SwiftUI

/// Preview popover for an image marker capsule (#5298, #5299).
///
/// Follows the hover popover anatomy: `Radius.lg` corner, `Spacing.lg` / `Spacing.md` inset,
/// border without drop shadow, luminance computed from `ThemeColors`.
/// Preview fits within `320 × 240 pt` and is never upscaled.
public struct ImagePreviewPopover: View {
    public let preview: CGImage?
    public let filename: String
    public let details: String
    public let themeColors: ThemeColors
    public let onOpen: () -> Void
    public let onRemove: (() -> Void)?
    public let focused: Bool
    public let onHoverChanged: ((Bool) -> Void)?

    public init(
        preview: CGImage?,
        filename: String,
        details: String,
        themeColors: ThemeColors,
        onOpen: @escaping () -> Void,
        onRemove: (() -> Void)? = nil,
        focused: Bool = false,
        onHoverChanged: ((Bool) -> Void)? = nil
    ) {
        self.preview = preview
        self.filename = filename
        self.details = details
        self.themeColors = themeColors
        self.onOpen = onOpen
        self.onRemove = onRemove
        self.focused = focused
        self.onHoverChanged = onHoverChanged
    }

    public var body: some View {
        let surface = themeColors.roleColor(.surfaceRaised)
        let border = themeColors.roleColor(.border)
        let primary = themeColors.roleColor(.text)
        let muted = themeColors.roleColor(.textMuted)
        let displayName = (filename as NSString).lastPathComponent

        VStack(alignment: .leading, spacing: Spacing.sm) {
            if let preview {
                let width = min(CGFloat(preview.width), AssetImageDecoder.maxPreviewWidth)
                let height = min(CGFloat(preview.height), AssetImageDecoder.maxPreviewHeight)
                Image(decorative: preview, scale: 1.0)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: width, maxHeight: height)
                    .clipShape(RoundedRectangle(cornerRadius: Radius.sm))
                    .accessibilityLabel("Preview of \(displayName)")
            }

            VStack(alignment: .leading, spacing: Spacing.hairline) {
                Text(displayName)
                    .font(Typography.font(.body, weight: .semibold))
                    .foregroundStyle(primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(details)
                    .font(Typography.font(.caption))
                    .foregroundStyle(muted)
                    .lineLimit(1)
            }

            HStack(spacing: Spacing.md) {
                Button(action: onOpen) {
                    HStack(spacing: Spacing.xs) {
                        Text("Open")
                        Text("↩")
                            .foregroundStyle(muted)
                    }
                    .font(Typography.font(.small, weight: .medium))
                }
                .buttonStyle(.plain)
                .foregroundStyle(primary)
                .accessibilityLabel("Open image")

                if let onRemove {
                    Button(action: onRemove) {
                        HStack(spacing: Spacing.xs) {
                            Text("Remove")
                            Text("x")
                                .foregroundStyle(muted)
                        }
                        .font(Typography.font(.small, weight: .medium))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(primary)
                    .accessibilityLabel("Remove image")
                }
            }
        }
        .padding(.horizontal, Spacing.lg)
        .padding(.vertical, Spacing.md)
        .background(
            RoundedRectangle(cornerRadius: Radius.lg)
                .fill(surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Radius.lg)
                .strokeBorder(focused ? themeColors.roleColor(.focus) : border, lineWidth: Spacing.pixel)
        )
        .onHover { isHovering in
            onHoverChanged?(isHovering)
        }
    }
}

/// Reads `AssetThumbnailCache` directly so an already-open preview popover refreshes when decoding finishes.
public struct LiveImagePreviewPopover: View {
    public let cache: AssetThumbnailCache
    public let windowID: UInt16
    public let objectID: UInt32
    public let fallbackLabel: String
    public let fallbackDetails: String
    public let themeColors: ThemeColors
    public let focused: Bool
    public let onOpen: () -> Void
    public let onRemove: (() -> Void)?
    public let onHoverChanged: ((Bool) -> Void)?

    public init(
        cache: AssetThumbnailCache,
        windowID: UInt16,
        objectID: UInt32,
        fallbackLabel: String,
        fallbackDetails: String,
        themeColors: ThemeColors,
        focused: Bool = false,
        onOpen: @escaping () -> Void,
        onRemove: (() -> Void)? = nil,
        onHoverChanged: ((Bool) -> Void)? = nil
    ) {
        self.cache = cache
        self.windowID = windowID
        self.objectID = objectID
        self.fallbackLabel = fallbackLabel
        self.fallbackDetails = fallbackDetails
        self.themeColors = themeColors
        self.focused = focused
        self.onOpen = onOpen
        self.onRemove = onRemove
        self.onHoverChanged = onHoverChanged
    }

    public var body: some View {
        let meta = cache.metadata(windowID: windowID, objectID: objectID)
        let decoded = meta.flatMap { cache.image(forSHA256: $0.sha256) }
        let filename = meta?.filename ?? fallbackLabel
        let details = meta.map {
            AssetThumbnailCache.formatDetails(image: decoded, mediaType: $0.mediaType, byteSize: $0.byteSize)
        } ?? fallbackDetails

        ImagePreviewPopover(
            preview: decoded?.preview,
            filename: filename,
            details: details,
            themeColors: themeColors,
            onOpen: onOpen,
            onRemove: onRemove,
            focused: focused,
            onHoverChanged: onHoverChanged
        )
    }
}
