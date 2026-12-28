import MingaProtocol
import SwiftUI

/// Shared colour function for inline image capsules, matching `CoreTextMetalRenderer+InlineObjects`
/// and `design/boards/Composer_Image.dc.html` (#5298, #5299).
public enum ImageCapsuleStyle {
    /// Returns the rest (30%) or hover (48%) overlay opacity of `text_muted` over `surface`.
    public static func overlayOpacity(hovered: Bool) -> Double {
        hovered ? 0.48 : 0.30
    }
}

/// Inline image capsule used in sent transcript messages and queued messages (#5299),
/// sharing colors, thumbnail cache, and preview popover with the composer (#5298).
public struct ImageAttachmentCapsule: View {
    public let label: String
    public let filename: String
    public let mediaType: String
    public let byteSize: UInt32
    public let sha256: String
    public let available: Bool
    public let themeColors: ThemeColors
    public let cache: AssetThumbnailCache
    public let onOpen: () -> Void

    @State private var hovered = false
    @State private var showingPopover = false
    @State private var hoverTask: Task<Void, Never>?

    public init(
        label: String,
        filename: String,
        mediaType: String,
        byteSize: UInt32,
        sha256: String,
        available: Bool,
        themeColors: ThemeColors,
        cache: AssetThumbnailCache,
        onOpen: @escaping () -> Void
    ) {
        self.label = label
        self.filename = filename
        self.mediaType = mediaType
        self.byteSize = byteSize
        self.sha256 = sha256
        self.available = available
        self.themeColors = themeColors
        self.cache = cache
        self.onOpen = onOpen
    }

    public var body: some View {
        let decoded = available ? cache.image(forSHA256: sha256) : nil
        let fg = themeColors.roleColor(available ? .text : .textMuted)
        let muted = themeColors.roleColor(.textMuted)

        HStack(spacing: Spacing.xs) {
            if let decoded {
                Image(decorative: decoded.thumbnail, scale: 2.0)
                    .resizable()
                    .frame(width: Typography.Step.body.rawValue, height: Typography.Step.body.rawValue)
                    .clipShape(RoundedRectangle(cornerRadius: Radius.sm))
            } else {
                Image(systemName: available ? "photo" : "exclamationmark.triangle")
                    .font(Typography.font(.caption))
                    .foregroundStyle(muted)
                    .frame(width: Typography.Step.body.rawValue, height: Typography.Step.body.rawValue)
            }

            Text(available ? label : "\(label) (no longer available)")
                .font(Typography.font(.small, weight: .medium))
                .foregroundStyle(fg)
        }
        .padding(.horizontal, Spacing.sm)
        .padding(.vertical, Spacing.hairline)
        .background(
            ZStack {
                Capsule().fill(themeColors.roleColor(.surface))
                Capsule().fill(
                    themeColors.roleColor(.textMuted)
                        .opacity(ImageCapsuleStyle.overlayOpacity(hovered: hovered && available))
                )
            }
        )
        .onHover { isHovering in
            hovered = isHovering
            hoverTask?.cancel()
            if isHovering, available {
                hoverTask = Task {
                    try? await Task.sleep(for: .milliseconds(400))
                    guard !Task.isCancelled else { return }
                    showingPopover = true
                }
            } else {
                hoverTask = Task {
                    try? await Task.sleep(for: .milliseconds(150))
                    guard !Task.isCancelled else { return }
                    showingPopover = false
                }
            }
        }
        .onTapGesture {
            guard available else { return }
            onOpen()
        }
        .popover(isPresented: $showingPopover, arrowEdge: .top) {
            ImagePreviewPopover(
                preview: decoded?.preview,
                filename: filename,
                details: AssetThumbnailCache.formatDetails(
                    image: decoded,
                    mediaType: mediaType,
                    byteSize: byteSize
                ),
                themeColors: themeColors,
                onOpen: {
                    showingPopover = false
                    onOpen()
                }
            )
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText(decoded: decoded))
        .accessibilityAddTraits(available ? .isButton : [])
    }

    private func accessibilityText(decoded: DecodedAssetImage?) -> String {
        if !available {
            return "\(label), no longer available"
        }
        let details = AssetThumbnailCache.formatDetails(image: decoded, mediaType: mediaType, byteSize: byteSize)
        return "\(label), \(filename), \(details)"
    }
}
