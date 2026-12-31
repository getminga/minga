/// Renders semantic window content (from 0x80 opcode) into Metal textures.
///
/// Converts `RenderRow` data into `NSAttributedString` via CoreText,
/// rasterizes via `BitmapRasterizer`, and caches textures in `LineTextureAtlas`.
/// Styled runs come from pre-resolved `GUIHighlightSpan` structs (BEAM-computed
/// colors) rather than cell-grid draw_text commands.
///
/// Selection, search matches, and diagnostics are NOT baked into the attributed
/// string. They are returned as overlay quad data for Metal to draw as separate
/// geometry (zero re-rasterization when selection changes).

import MingaProtocol
import MingaUI
import Foundation
import CoreText
import CoreGraphics
import Metal
import AppKit

///
/// Each row's text + spans produce an `NSAttributedString` → `CTLine` →
/// bitmap → `MTLTexture`, cached by stable row identity plus content hash.
@MainActor
package final class WindowContentRenderer {
    /// Metal device for texture creation.
    private let device: MTLDevice
    private let makeTexture: (MTLDevice, MTLTextureDescriptor) -> MTLTexture?
    private let resourcePolicy: NativeRendererLimits

    /// Font manager for resolving font faces.
    private let fontManager: FontManager

    /// Shared pooled bitmap rasterizer.
    private let rasterizer: BitmapRasterizer

    /// First typed raster/context failure in this frame. Callers discard the
    /// whole candidate generation rather than treating a missing row as success.
    package private(set) var nativePresentationFailure: NativePresentationFailure?

    private struct CachedLayout {
        let contentHash: Int
        let line: CTLine
        var lastUsedFrame: UInt64
    }
    private var lineLayoutCache: [AtlasKey: CachedLayout] = [:]

    /// Frame counter for LRU eviction.
    private var frameCounter: UInt64 = 0

    /// Eviction threshold (frames).
    private let evictionThreshold: UInt64 = 120

    /// Backing scale factor.
    let scale: CGFloat

    /// Cell width in points.
    let cellWidth: CGFloat

    /// Cell height in points.
    let cellHeight: CGFloat

    /// Line height in pixels at backing scale.
    package let linePixelHeight: Int

    /// Font ascent in points.
    let ascent: CGFloat

    /// Font descent in points.
    let descent: CGFloat

    /// Maximum line width in pixels.
    private var maxLinePixelWidth: Int

    /// Default foreground color (24-bit RGB) for text between spans.
    /// Updated from theme's editor_fg color slot each frame.
    var defaultFgRGB: UInt32 = 0xBBC2CF

    package var defaultForegroundRGB: UInt32 {
        get { defaultFgRGB }
        set { defaultFgRGB = newValue }
    }

    /// Small cache for repeated syntax color conversions.
    private var nsColorCache: [UInt32: NSColor] = [:]

    /// Composer draft font (`13.5 pt` SF Pro Text) matching conversation prose, cascading to the editor's Nerd Font / fallback chain.
    private let promptFont: CTFont
    package let promptBaseline: CGFloat
    package let promptCapHeight: CGFloat
    package let promptDescent: CGFloat
    private static let promptWindowID: UInt16 = 65_534

    /// Font for pill badge text (1.5pt smaller than primary for visual hierarchy).
    private let pillFont: CTFont

    /// Pill font ascent in points.
    private let pillAscent: CGFloat

    /// Pill font descent in points.
    private let pillDescent: CGFloat

    /// Horizontal padding inside pill badges (points).
    private let pillHPad: CGFloat = 5.0

    /// Corner radius for pill rounded rects (points).
    private let pillCornerRadius: CGFloat = 4.0

    /// Gap between line content and first annotation (points).
    let annotationGap: CGFloat = 12.0

    /// Gap between consecutive annotations (points).
    let annotationSpacing: CGFloat = 4.0

    package init(device: MTLDevice, fontManager: FontManager, rasterizer: BitmapRasterizer,
         resourcePolicy: NativeRendererLimits = .default,
         makeTexture: @escaping (MTLDevice, MTLTextureDescriptor) -> MTLTexture? = {
             $0.makeTexture(descriptor: $1)
         }) {
        self.device = device
        self.makeTexture = makeTexture
        self.resourcePolicy = resourcePolicy
        self.fontManager = fontManager
        self.rasterizer = rasterizer
        self.scale = fontManager.scale
        self.cellWidth = fontManager.cellWidth
        self.cellHeight = CGFloat(fontManager.cellHeight)
        self.ascent = fontManager.ascent
        self.descent = fontManager.primary.descent
        self.linePixelHeight = Int(ceil(cellHeight * scale))
        self.maxLinePixelWidth = Int(ceil(200.0 * cellWidth * scale))

        // Derive pill font: 1.5pt smaller than primary.
        let primarySize = CTFontGetSize(fontManager.primary.ctFont)
        self.pillFont = CTFontCreateCopyWithAttributes(
            fontManager.primary.ctFont,
            max(primarySize - 1.5, 8.0),
            nil, nil
        )
        self.pillAscent = CTFontGetAscent(pillFont)
        self.pillDescent = CTFontGetDescent(pillFont)
        let basePromptFont = NSFont.systemFont(ofSize: ConversationMetrics.proseFontSize, weight: .regular) as CTFont
        var cascadeDescriptors: [CTFontDescriptor] = [CTFontCopyFontDescriptor(fontManager.primary.ctFont)]
        for family in fontManager.configuredFallbackFamilies {
            cascadeDescriptors.append(CTFontDescriptorCreateWithNameAndSize(family as CFString, ConversationMetrics.proseFontSize))
        }
        cascadeDescriptors.append(CTFontDescriptorCreateWithNameAndSize("SymbolsNerdFontMono-Regular" as CFString, ConversationMetrics.proseFontSize))
        let promptDescriptor = CTFontDescriptorCreateCopyWithAttributes(
            CTFontCopyFontDescriptor(basePromptFont),
            [kCTFontCascadeListAttribute: cascadeDescriptors as CFArray] as CFDictionary
        )
        self.promptFont = CTFontCreateWithFontDescriptor(promptDescriptor, ConversationMetrics.proseFontSize, nil)
        let promptAscent = CTFontGetAscent(promptFont)
        let promptDescent = CTFontGetDescent(promptFont)
        self.promptCapHeight = CTFontGetCapHeight(promptFont)
        self.promptDescent = promptDescent
        self.promptBaseline = max(0, (cellHeight - (promptAscent + promptDescent)) * 0.5 + promptDescent)
    }

    /// Creates a frame-private cache generation backed by a private raster pool.
    /// Cache insertion, eviction, and frame counters cannot affect the active renderer.
    func makeCandidate(rasterizer: BitmapRasterizer) -> WindowContentRenderer {
        let candidate = WindowContentRenderer(
            device: device, fontManager: fontManager, rasterizer: rasterizer,
            resourcePolicy: resourcePolicy, makeTexture: makeTexture
        )
        candidate.lineLayoutCache = lineLayoutCache
        candidate.frameCounter = frameCounter
        candidate.maxLinePixelWidth = maxLinePixelWidth
        candidate.defaultFgRGB = defaultFgRGB
        candidate.nsColorCache = nsColorCache
        return candidate
    }

    /// Update max line width on viewport resize.
    func updateViewportWidth(cols: UInt16) {
        let newWidth = Int(ceil(CGFloat(cols) * cellWidth * scale))
        if newWidth != maxLinePixelWidth {
            maxLinePixelWidth = newWidth
        }
    }

    /// Advance frame counter and evict stale textures.
    func beginFrame() {
        nativePresentationFailure = nil
        frameCounter += 1
        let threshold = frameCounter > evictionThreshold ? frameCounter - evictionThreshold : 0
        lineLayoutCache = lineLayoutCache.filter { $0.value.lastUsedFrame >= threshold }
    }

    /// Clear all cached textures.
    func invalidateAll() {
        lineLayoutCache.removeAll(keepingCapacity: true)
    }

    /// The text layout is retained beside the raster cache so input never reshapes a displayed line.
    package func textLayout(row: RenderRow, windowId: UInt16, contentEpoch: UInt32) -> CTLine {
        let key = AtlasKey.bufferRow(windowId: windowId, rowId: row.rowId)
        let hash = epochContentHash(row.contentHash, contentEpoch)
        if var cached = lineLayoutCache[key], cached.contentHash == hash {
            cached.lastUsedFrame = frameCounter
            lineLayoutCache[key] = cached
            return cached.line
        }
        let isPrompt = windowId == Self.promptWindowID
        let attributed = buildAttributedString(text: row.text, spans: row.spans, baseFont: isPrompt ? promptFont : nil)
        let line = CTLineCreateWithAttributedString(
            row.inlineObjects.isEmpty ? attributed : Self.concealingInlineObjects(in: attributed, row: row))
        lineLayoutCache[key] = CachedLayout(contentHash: hash, line: line, lastUsedFrame: frameCounter)
        return line
    }

    /// The row's text with each inline object's label drawn clear. The label keeps its place, so wrapping, cursor columns and pointer
    /// mapping stay the BEAM's; the renderer draws the object's capsule, icon and label over those cells instead (#5297).
    nonisolated static func concealingInlineObjects(in attributed: NSAttributedString, row: RenderRow) -> NSAttributedString {
        let concealed = NSMutableAttributedString(attributedString: attributed)
        let columns = GUIDisplayColumnMap(row.text)
        for object in row.inlineObjects {
            guard let range = columns.utf16Range(intersecting: Int(object.startCol)..<Int(object.endCol)),
                  range.upperBound <= concealed.length, !range.isEmpty else { continue }
            concealed.addAttribute(.foregroundColor, value: NSColor.clear,
                                   range: NSRange(location: range.lowerBound, length: range.count))
        }
        return concealed
    }

    /// The styles an inline object's icon slot draws in, each its own atlas slot so two capsules in one frame never share one.
    package enum InlineObjectIcon: UInt64 {
        /// The photo icon at rest.
        case photo = 0
        /// The photo icon on a capsule the block cursor fills.
        case photoOnCursor = 1
        /// The remove button shown while the pointer is on an image capsule.
        case remove = 2
        /// The remove button with the pointer on it: a circle behind the ×.
        case removeArmed = 3
        /// The paste icon at rest.
        case paste = 4
        /// The paste icon on a capsule the block cursor fills.
        case pasteOnCursor = 5
        /// The paste icon while hovered or in a Visual selection.
        case pasteHighlighted = 6
        /// The photo icon in a Visual selection.
        case photoSelected = 7
        /// The file icon at rest.
        case file = 8
        /// The file icon on a capsule the block cursor fills.
        case fileOnCursor = 9
        /// The file icon in a Visual selection.
        case fileSelected = 10
    }

    /// Rasterizes an inline object's icon slot, `width` pixels wide and one line tall: an SF Symbol centred in `ink`, and for an armed
    /// remove button a circle in `backdrop` behind it.
    package func renderInlineObjectIcon(
        _ icon: InlineObjectIcon, ink: UInt32, backdrop: UInt32, width: Int, windowId: UInt16,
        atlas: LineTextureAtlas, metrics: inout FrameMetrics
    ) -> AtlasEntry? {
        guard width > 0, linePixelHeight > 0 else { return nil }
        let key = AtlasKey.inlineObjectIcon(windowId: windowId, icon: icon.rawValue)
        var hash = Hasher()
        hash.combine(ink)
        hash.combine(backdrop)
        hash.combine(width)
        hash.combine(linePixelHeight)
        guard let lookup = atlas.lookupOrReserve(key: key, contentHash: hash.finalize()) else { return nil }
        switch lookup {
        case .hit(let entry):
            metrics.otherTexturesReused += 1
            return entry
        case .reserved(let reservation):
            let fontPixels = CTFontGetSize(windowId == Self.promptWindowID ? promptFont : fontManager.primary.ctFont) * scale
            let height = CGFloat(linePixelHeight)
            let inkColor = nsColor(from: ink)
            let backdropColor = nsColor(from: backdrop)
            let image = NSImage(size: NSSize(width: CGFloat(width), height: height), flipped: false) { bounds in
                let removing = icon == .remove || icon == .removeArmed
                if icon == .removeArmed {
                    let diameter = min(bounds.width, height * 0.75)
                    backdropColor.setFill()
                    NSBezierPath(ovalIn: NSRect(x: bounds.midX - diameter / 2, y: bounds.midY - diameter / 2,
                                                width: diameter, height: diameter)).fill()
                }
                let configuration = NSImage.SymbolConfiguration(
                    pointSize: fontPixels * (removing ? 0.5 : 0.72), weight: removing ? .bold : .regular
                ).applying(NSImage.SymbolConfiguration(paletteColors: [inkColor]))
                let symbolName = switch icon {
                case .photo, .photoOnCursor, .photoSelected: "photo"
                case .remove, .removeArmed: "xmark"
                case .paste, .pasteOnCursor, .pasteHighlighted: "doc.on.clipboard"
                case .file, .fileOnCursor, .fileSelected: "doc.text"
                }
                guard let symbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
                    .withSymbolConfiguration(configuration) else { return false }
                let size = symbol.size
                let fit = (size.width > bounds.width && size.width > 0) ? (bounds.width / size.width) : 1.0
                let drawSize = NSSize(width: size.width * fit, height: size.height * fit)
                symbol.draw(in: NSRect(x: bounds.midX - drawSize.width / 2, y: bounds.midY - drawSize.height / 2,
                                       width: drawSize.width, height: drawSize.height))
                return true
            }
            let result: RasterizeResult
            do {
                result = try rasterizer.rasterizeGutterTwist(image, width: width, height: linePixelHeight)
            } catch let failure as NativePresentationFailure {
                nativePresentationFailure = nativePresentationFailure ?? failure
                return nil
            } catch {
                nativePresentationFailure = nativePresentationFailure ?? NativePresentationFailure(
                    phase: .raster, dimension: .rasterContext, reason: .unavailable)
                return nil
            }
            guard let entry = atlas.commitUpload(reservation: reservation, pointer: result.pointer,
                                                 pixelWidth: width, bytesPerRow: result.bytesPerRow) else {
                nativePresentationFailure = nativePresentationFailure ?? atlas.nativePresentationFailure
                return nil
            }
            metrics.otherTexturesRasterized += 1
            metrics.recordMiss(reservation.reason)
            return entry
        }
    }

    /// Rasterizes a decoded square image thumbnail into the inline-object icon slot, preserving capsule width (#5298).
    func renderInlineObjectThumbnail(
        _ thumbnail: CGImage, sha256: String, objectId: UInt32, width: Int, windowId: UInt16,
        atlas: LineTextureAtlas, metrics: inout FrameMetrics
    ) -> AtlasEntry? {
        guard width > 0, linePixelHeight > 0 else { return nil }
        let key = AtlasKey.inlineObjectThumbnail(windowId: windowId, objectId: objectId)
        var hash = Hasher()
        hash.combine("thumb")
        hash.combine(sha256)
        hash.combine(width)
        hash.combine(linePixelHeight)
        guard let lookup = atlas.lookupOrReserve(key: key, contentHash: hash.finalize()) else { return nil }
        switch lookup {
        case .hit(let entry):
            metrics.otherTexturesReused += 1
            return entry
        case .reserved(let reservation):
            let height = CGFloat(linePixelHeight)
            let side = max(min(CGFloat(width), height - 2 * scale), 1)
            let corner = Radius.sm * scale
            let image = NSImage(size: NSSize(width: CGFloat(width), height: height), flipped: false) { bounds in
                let rect = NSRect(x: bounds.midX - side / 2, y: bounds.midY - side / 2, width: side, height: side)
                let clip = NSBezierPath(roundedRect: rect, xRadius: corner, yRadius: corner)
                clip.addClip()
                NSImage(cgImage: thumbnail, size: rect.size).draw(in: rect)
                return true
            }
            let result: RasterizeResult
            do {
                result = try rasterizer.rasterizeGutterTwist(image, width: width, height: linePixelHeight)
            } catch let failure as NativePresentationFailure {
                nativePresentationFailure = nativePresentationFailure ?? failure
                return nil
            } catch {
                nativePresentationFailure = nativePresentationFailure ?? NativePresentationFailure(
                    phase: .raster, dimension: .rasterContext, reason: .unavailable)
                return nil
            }
            guard let entry = atlas.commitUpload(reservation: reservation, pointer: result.pointer,
                                                 pixelWidth: width, bytesPerRow: result.bytesPerRow) else {
                nativePresentationFailure = nativePresentationFailure ?? atlas.nativePresentationFailure
                return nil
            }
            metrics.otherTexturesRasterized += 1
            metrics.recordMiss(reservation.reason)
            return entry
        }
    }

    /// Rasterizes an inline object's label, such as "Image 1", in the composer font (window 65534) or editor font: one slot per object and ink.
    func renderInlineObjectLabel(
        _ text: String, fg: UInt32, objectId: UInt32, onCursor: Bool, windowId: UInt16,
        atlas: LineTextureAtlas, metrics: inout FrameMetrics
    ) -> AtlasEntry? {
        var hash = Hasher()
        hash.combine(text)
        hash.combine(fg)
        if windowId == Self.promptWindowID {
            hash.combine(true)
            guard !text.isEmpty else { return nil }
            let key: AtlasKey = .inlineObjectLabel(windowId: windowId, objectId: objectId, onCursor: onCursor)
            guard let lookup = atlas.lookupOrReserve(key: key, contentHash: hash.finalize()) else { return nil }
            switch lookup {
            case .hit(let entry):
                metrics.otherTexturesReused += 1
                return entry
            case .reserved(let reservation):
                let attrStr = NSAttributedString(string: text, attributes: [
                    .font: promptFont,
                    .foregroundColor: nsColor(from: fg),
                    .ligature: 0
                ])
                return rasterizeSimpleLineToAtlas(
                    CTLineCreateWithAttributedString(attrStr),
                    maxPixelWidth: maxLinePixelWidth,
                    baseline: promptBaseline,
                    reservation: reservation, atlas: atlas, metrics: &metrics
                )
            }
        }
        return renderSimpleText(
            text, fg: fg,
            key: .inlineObjectLabel(windowId: windowId, objectId: objectId, onCursor: onCursor),
            contentHash: hash.finalize(), atlas: atlas, metrics: &metrics
        )
    }

    /// Rasterization and pointer mapping consume the same shaped line.
    package func renderRowToAtlas(displayRow _: UInt16, row: RenderRow, windowId: UInt16, contentEpoch: UInt32 = 0,
                          atlas: LineTextureAtlas, metrics: inout FrameMetrics) -> AtlasEntry? {
        let ctLine = textLayout(row: row, windowId: windowId, contentEpoch: contentEpoch)
        let hash = epochContentHash(row.contentHash, contentEpoch)
        let key = AtlasKey.bufferRow(windowId: windowId, rowId: row.rowId)
        guard !row.isTextEmpty else { return nil }
        guard let lookup = atlas.lookupOrReserve(key: key, contentHash: hash) else { return nil }
        switch lookup {
        case .hit(let entry):
            metrics.bufferRowsReused += 1
            return entry
        case .reserved(let reservation):
            let isPrompt = windowId == Self.promptWindowID
            return rasterizeRowToAtlas(row: row, ctLine: ctLine, baseline: isPrompt ? promptBaseline : nil,
                                       reservation: reservation, atlas: atlas, metrics: &metrics)
        }
    }

    private func epochContentHash(_ contentHash: UInt32, _ contentEpoch: UInt32) -> Int {
        Int(contentHash) &* 31 &+ Int(contentEpoch)
    }

    private func rasterizeRowToAtlas(row: RenderRow, ctLine: CTLine, baseline: CGFloat? = nil,
                                     reservation: Reservation, atlas: LineTextureAtlas,
                                     metrics: inout FrameMetrics) -> AtlasEntry? {
        let lineWidth = CTLineGetTypographicBounds(ctLine, nil, nil, nil)

        let pixelWidth = min(Int(ceil(lineWidth * scale)), maxLinePixelWidth)
        guard pixelWidth > 0, linePixelHeight > 0 else { return nil }

        let result: RasterizeResult
        do {
            result = try rasterizer.rasterize(ctLine, width: pixelWidth, height: linePixelHeight,
                                              scale: scale, descent: baseline ?? descent)
        } catch let failure as NativePresentationFailure {
            nativePresentationFailure = nativePresentationFailure ?? failure
            return nil
        } catch {
            nativePresentationFailure = nativePresentationFailure ?? NativePresentationFailure(
                phase: .raster, dimension: .rasterContext, reason: .unavailable)
            return nil
        }

        guard let entry = atlas.commitUpload(reservation: reservation,
                                             pointer: result.pointer, pixelWidth: pixelWidth,
                                             bytesPerRow: result.bytesPerRow) else {
            nativePresentationFailure = nativePresentationFailure ?? atlas.nativePresentationFailure
            return nil
        }
        metrics.bufferRowsRasterized += 1
        metrics.recordMiss(reservation.reason)
        return entry
    }

    // MARK: - Simple Text Rendering

    /// Placement is a per-frame decision. The key describes the exact bitmap,
    /// so this entry has no independently changing content revision.
    package func renderGutterText(
        _ text: String, fg: UInt32, face: GutterRaster.Face = .regular, windowId: UInt16,
        atlas: LineTextureAtlas, metrics: inout FrameMetrics
    ) -> AtlasEntry? {
        let raster = GutterRaster(text: text, fg: fg, face: face, maxPixelWidth: maxLinePixelWidth)
        return renderSimpleText(text, fg: fg, face: face, key: .gutterText(windowId: windowId, raster: raster),
                                contentHash: 0, atlas: atlas, metrics: &metrics)
    }

    func renderMarkedText(_ marked: MarkedEditorText, atlas: LineTextureAtlas, metrics: inout FrameMetrics) -> AtlasEntry? {
        var hash = Hasher()
        hash.combine(marked.text)
        hash.combine(marked.selectedRange)
        hash.combine(defaultFgRGB)
        guard let lookup = atlas.lookupOrReserve(key: .markedText(windowId: marked.windowID),
                                                 contentHash: hash.finalize()) else { return nil }
        switch lookup {
        case .hit(let entry):
            metrics.otherTexturesReused += 1
            return entry
        case .reserved(let reservation):
            let isPrompt = marked.windowID == Self.promptWindowID
            let value = NSMutableAttributedString(string: marked.text, attributes: [
                .font: isPrompt ? promptFont : fontManager.primary.ctFont,
                .foregroundColor: nsColor(from: defaultFgRGB),
                .ligature: isPrompt ? 0 : (fontManager.primary.ligaturesEnabled ? 2 : 0),
                .underlineStyle: NSUnderlineStyle.single.rawValue,
            ])
            let selection = marked.selectedRange
            if (0..<value.length).contains(selection.location), selection.length > 0 {
                value.addAttribute(.underlineStyle, value: NSUnderlineStyle.thick.rawValue,
                                   range: NSRange(location: selection.location, length: min(selection.length, value.length - selection.location)))
            }
            return rasterizeSimpleLineToAtlas(CTLineCreateWithAttributedString(value),
                                              maxPixelWidth: maxLinePixelWidth,
                                              baseline: isPrompt ? promptBaseline : nil,
                                              reservation: reservation, atlas: atlas, metrics: &metrics)
        }
    }

    private func renderSimpleText(_ text: String, fg: UInt32, face: GutterRaster.Face = .regular,
                                  key: AtlasKey, contentHash: Int,
                                  atlas: LineTextureAtlas, metrics: inout FrameMetrics) -> AtlasEntry? {
        guard !text.isEmpty else { return nil }
        guard let lookup = atlas.lookupOrReserve(key: key, contentHash: contentHash) else { return nil }

        switch lookup {
        case .hit(let entry):
            metrics.otherTexturesReused += 1
            return entry
        case .reserved(let reservation):
            return rasterizeSimpleTextToAtlas(text, fg: fg, style: face, reservation: reservation, atlas: atlas, metrics: &metrics)
        }
    }

    private func rasterizeSimpleTextToAtlas(_ text: String, fg: UInt32, style: GutterRaster.Face,
                                            reservation: Reservation, atlas: LineTextureAtlas,
                                            metrics: inout FrameMetrics) -> AtlasEntry? {
        let fgColor = nsColor(from: fg)
        let face = fontManager.primary
        let font = switch style {
        case .regular: face.ctFont
        case .bold: face.ctFontBold ?? face.ctFont
        case .italic: face.ctFontItalic ?? face.ctFont
        }
        let ligatures = fontManager.primary.ligaturesEnabled ? 2 : 0
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: fgColor,
            .ligature: ligatures
        ]
        let attrStr = NSAttributedString(string: text, attributes: attrs)
        return rasterizeSimpleLineToAtlas(CTLineCreateWithAttributedString(attrStr), maxPixelWidth: maxLinePixelWidth,
                                          reservation: reservation, atlas: atlas, metrics: &metrics)
    }

    private func rasterizeSimpleLineToAtlas(_ ctLine: CTLine, maxPixelWidth: Int, baseline: CGFloat? = nil,
                                           reservation: Reservation, atlas: LineTextureAtlas, metrics: inout FrameMetrics) -> AtlasEntry? {
        let lineWidth = CTLineGetTypographicBounds(ctLine, nil, nil, nil)
        let pixelWidth = min(Int(ceil(lineWidth * scale)), maxPixelWidth)
        guard pixelWidth > 0, linePixelHeight > 0 else { return nil }

        let result: RasterizeResult
        do {
            result = try rasterizer.rasterize(ctLine, width: pixelWidth, height: linePixelHeight,
                                              scale: scale, descent: baseline ?? descent)
        } catch let failure as NativePresentationFailure {
            nativePresentationFailure = nativePresentationFailure ?? failure
            return nil
        } catch {
            nativePresentationFailure = nativePresentationFailure ?? NativePresentationFailure(
                phase: .raster, dimension: .rasterContext, reason: .unavailable)
            return nil
        }

        guard let entry = atlas.commitUpload(reservation: reservation,
                                             pointer: result.pointer, pixelWidth: pixelWidth,
                                             bytesPerRow: result.bytesPerRow) else {
            nativePresentationFailure = nativePresentationFailure ?? atlas.nativePresentationFailure
            return nil
        }
        metrics.otherTexturesRasterized += 1
        metrics.recordMiss(reservation.reason)
        return entry
    }

    /// Shares one raster per mark variant and theme in a pane.
    func renderGutterTwist(
        _ variant: TwistVariant, singleLine: Bool, shared: Bool, strand: UInt32, shade: UInt32,
        background: UInt32, width: Int, windowId: UInt16,
        atlas: LineTextureAtlas, metrics: inout FrameMetrics
    ) -> AtlasEntry? {
        let markIndex: UInt64 = switch variant {
        case .head: singleLine ? 0 : 1
        case .body: 2
        case .last: 3
        case .kept: 4
        case .shared: 5
        }
        // Both palettes can appear in one draw batch, so their entries cannot share a slot.
        let key = AtlasKey.gutterTwist(windowId: windowId, variant: markIndex, shared: shared)
        var hash = Hasher()
        hash.combine(strand)
        hash.combine(shade)
        hash.combine(background)
        hash.combine(width)
        guard let lookup = atlas.lookupOrReserve(key: key, contentHash: hash.finalize()) else { return nil }
        switch lookup {
        case .hit(let entry):
            metrics.otherTexturesReused += 1
            return entry
        case .reserved(let reservation):
            var svg = variant.svg
                .replacingOccurrences(of: "#a463e6", with: "LIGHT_STRAND")
                .replacingOccurrences(of: "#6b3fa3", with: "SHADE_STRAND")
                .replacingOccurrences(of: "#4f9fe0", with: "SHADE_STRAND")
                .replacingOccurrences(of: "#1e1f24", with: "CODE_BACKGROUND")
                .replacingOccurrences(of: "LIGHT_STRAND", with: String(format: "#%06X", strand))
                .replacingOccurrences(of: "SHADE_STRAND", with: String(format: "#%06X", shade))
                .replacingOccurrences(of: "CODE_BACKGROUND", with: String(format: "#%06X", background))
            if singleLine {
                svg = svg.replacingOccurrences(of: "L3 26", with: "L3 21")
                    .replacingOccurrences(of: "L7 26", with: "L7 21")
            }
            guard let image = NSImage(data: Data(svg.utf8)) else {
                nativePresentationFailure = nativePresentationFailure ?? NativePresentationFailure(
                    phase: .raster, dimension: .rasterContext, reason: .unavailable)
                return nil
            }
            let result: RasterizeResult
            do {
                result = try rasterizer.rasterizeGutterTwist(image, width: width, height: linePixelHeight)
            } catch let failure as NativePresentationFailure {
                nativePresentationFailure = nativePresentationFailure ?? failure
                return nil
            } catch {
                nativePresentationFailure = nativePresentationFailure ?? NativePresentationFailure(
                    phase: .raster, dimension: .rasterContext, reason: .unavailable)
                return nil
            }
            guard let entry = atlas.commitUpload(reservation: reservation, pointer: result.pointer,
                                                 pixelWidth: width, bytesPerRow: result.bytesPerRow) else {
                nativePresentationFailure = nativePresentationFailure ?? atlas.nativePresentationFailure
                return nil
            }
            metrics.otherTexturesRasterized += 1
            metrics.recordMiss(reservation.reason)
            return entry
        }
    }

    // MARK: - Annotation Rendering

    /// Renders a pill badge annotation into the atlas.
    func renderPillToAtlas(text: String, fg: UInt32, bg: UInt32,
                           key: AtlasKey, contentHash: Int,
                           atlas: LineTextureAtlas, metrics: inout FrameMetrics) -> AtlasEntry? {
        guard !text.isEmpty else { return nil }

        let fgColor = nsColor(from: fg)
        let ligatures = fontManager.primary.ligaturesEnabled ? 2 : 0
        let attrs: [NSAttributedString.Key: Any] = [
            .font: pillFont,
            .foregroundColor: fgColor,
            .ligature: ligatures
        ]
        let attrStr = NSAttributedString(string: text, attributes: attrs)
        let ctLine = CTLineCreateWithAttributedString(attrStr)
        let textWidth = CTLineGetTypographicBounds(ctLine, nil, nil, nil)
        let pillWidth = textWidth + 2 * pillHPad
        let pillContentHeight = pillAscent + pillDescent + 3.0
        let clampedWidth = max(pillWidth, pillContentHeight)

        guard let dimensions = validatedPillRasterDimensions(
            pointWidth: clampedWidth, atlas: atlas
        ) else { return nil }
        guard let lookup = atlas.lookupOrReserve(key: key, contentHash: contentHash) else { return nil }

        switch lookup {
        case .hit(let entry):
            metrics.otherTexturesReused += 1
            return entry
        case .reserved(let reservation):
            return rasterizePillToAtlas(
                ctLine: ctLine, textWidth: textWidth, bg: bg,
                pixelWidth: dimensions.width, pixelHeight: dimensions.height,
                reservation: reservation, atlas: atlas, metrics: &metrics
            )
        }
    }

    private func validatedPillRasterDimensions(
        pointWidth: CGFloat, atlas: LineTextureAtlas
    ) -> (width: Int, height: Int, rowBytes: Int, rasterBytes: Int)? {
        let scaledWidth = pointWidth * scale
        guard scaledWidth.isFinite, scaledWidth > 0,
              scaledWidth < CGFloat(Int.max) else {
            nativePresentationFailure = nativePresentationFailure ?? NativePresentationFailure(
                phase: .raster, dimension: .arithmetic, reason: .overflow
            )
            return nil
        }
        let pixelWidth = Int(scaledWidth.rounded(.up))
        let pixelHeight = linePixelHeight
        let widthLimit = min(resourcePolicy.textureWidth,
                             nativeDeviceTextureDimensionLimit(device), atlas.atlasWidth)
        guard pixelWidth <= widthLimit else {
            nativePresentationFailure = nativePresentationFailure ?? NativePresentationFailure(
                phase: .raster, dimension: .textureWidth,
                requested: pixelWidth, limit: widthLimit, reason: .limit
            )
            return nil
        }
        let heightLimit = min(resourcePolicy.textureHeight,
                              nativeDeviceTextureDimensionLimit(device), atlas.slotHeight)
        guard pixelHeight > 0, pixelHeight <= heightLimit else {
            nativePresentationFailure = nativePresentationFailure ?? NativePresentationFailure(
                phase: .raster, dimension: .textureHeight,
                requested: pixelHeight, limit: heightLimit, reason: .limit
            )
            return nil
        }
        let (rowBytes, rowOverflow) = pixelWidth.multipliedReportingOverflow(by: 4)
        let (rasterBytes, rasterOverflow) = rowBytes.multipliedReportingOverflow(by: pixelHeight)
        guard !rowOverflow, !rasterOverflow else {
            nativePresentationFailure = nativePresentationFailure ?? NativePresentationFailure(
                phase: .raster, dimension: .arithmetic, reason: .overflow
            )
            return nil
        }
        guard rasterBytes <= resourcePolicy.rasterBytes else {
            nativePresentationFailure = nativePresentationFailure ?? NativePresentationFailure(
                phase: .raster, dimension: .rasterBytes,
                requested: rasterBytes, limit: resourcePolicy.rasterBytes, reason: .limit
            )
            return nil
        }
        return (pixelWidth, pixelHeight, rowBytes, rasterBytes)
    }

    private func rasterizePillToAtlas(
        ctLine: CTLine, textWidth: CGFloat, bg: UInt32,
        pixelWidth: Int, pixelHeight: Int,
        reservation: Reservation, atlas: LineTextureAtlas,
        metrics: inout FrameMetrics
    ) -> AtlasEntry? {
        let bgR = CGFloat((bg >> 16) & 0xFF) / 255.0
        let bgG = CGFloat((bg >> 8) & 0xFF) / 255.0
        let bgB = CGFloat(bg & 0xFF) / 255.0
        let bgCGColor = CGColor(srgbRed: bgR, green: bgG, blue: bgB, alpha: 1.0)

        let result: RasterizeResult
        do {
            result = try rasterizer.rasterizePill(
                ctLine, textWidth: textWidth, bgColor: bgCGColor,
                width: pixelWidth, height: pixelHeight,
                scale: scale, descent: pillDescent, ascent: pillAscent,
                hPad: pillHPad, cornerRadius: pillCornerRadius
            )
        } catch let failure as NativePresentationFailure {
            nativePresentationFailure = nativePresentationFailure ?? failure
            return nil
        } catch {
            nativePresentationFailure = nativePresentationFailure ?? NativePresentationFailure(
                phase: .raster, dimension: .rasterContext, reason: .unavailable)
            return nil
        }

        guard let entry = atlas.commitUpload(reservation: reservation,
                                             pointer: result.pointer, pixelWidth: pixelWidth,
                                             bytesPerRow: result.bytesPerRow) else {
            nativePresentationFailure = nativePresentationFailure ?? atlas.nativePresentationFailure
            return nil
        }
        metrics.otherTexturesRasterized += 1
        metrics.recordMiss(reservation.reason)
        return entry
    }

    /// Renders a line annotation (pill or inline text) into the atlas.
    package func renderAnnotationToAtlas(annotation: GUILineAnnotation,
                                 key: AtlasKey, atlas: LineTextureAtlas, metrics: inout FrameMetrics) -> AtlasEntry? {
        let contentHash = annotationContentHash(annotation)

        switch annotation.kind {
        case .inlinePill:
            return renderPillToAtlas(
                text: annotation.text, fg: annotation.fg, bg: annotation.bg,
                key: key, contentHash: contentHash, atlas: atlas, metrics: &metrics
            )
        case .inlineText:
            return renderSimpleText(
                annotation.text, fg: annotation.fg,
                key: key, contentHash: contentHash, atlas: atlas, metrics: &metrics
            )
        case .gutterIcon:
            return nil
        }
    }

    /// Computes a content hash for annotation atlas cache invalidation.
    private func annotationContentHash(_ ann: GUILineAnnotation) -> Int {
        var hasher = Hasher()
        hasher.combine(ann.text)
        hasher.combine(ann.fg)
        hasher.combine(ann.bg)
        hasher.combine(ann.kind.rawValue)
        return hasher.finalize()
    }

    // MARK: - Horizontal Scroll Clipping

    /// Clips a visual row's text and spans to the visible viewport window.
    ///
    /// Drops `scrollLeft` display columns from the start and keeps at most
    /// `viewportCols` display columns. Span boundaries are adjusted to
    /// the clipped coordinate system (0-based from the visible left edge).
    package func clipRowToViewport(_ row: RenderRow, scrollLeft: Int, viewportCols: Int) -> RenderRow {
        RenderRowPreparation.clip(
            row: row, scrollLeft: scrollLeft, viewportCols: viewportCols
        )
    }

    private func clipSpans(_ spans: [GUIHighlightSpan], scrollLeft: Int, viewportCols: Int) -> [GUIHighlightSpan] {
        spans.compactMap { span in
            let spanStart = Int(span.startCol)
            let spanEnd = Int(span.endCol)

            guard spanEnd > scrollLeft, spanStart < scrollLeft + viewportCols else { return nil }

            let newStart = UInt16(max(spanStart - scrollLeft, 0))
            let newEnd = UInt16(min(spanEnd - scrollLeft, viewportCols))
            guard newStart < newEnd else { return nil }

            return GUIHighlightSpan(
                startCol: newStart, endCol: newEnd,
                fg: span.fg, bg: span.bg,
                attrs: span.attrs, fontWeight: span.fontWeight, fontId: span.fontId
            )
        }
    }

    private func scrollContentHash(_ baseHash: UInt32, scrollLeft: Int) -> UInt32 {
        guard scrollLeft > 0 else { return baseHash }
        var hasher = Hasher()
        hasher.combine(baseHash)
        hasher.combine(scrollLeft)
        return UInt32(truncatingIfNeeded: hasher.finalize())
    }

    // MARK: - Attributed String Building

    /// Builds an NSAttributedString from composed text and pre-resolved spans.
    ///
    /// Spans are in display column coordinates (CJK = 2 columns, ASCII = 1).
    /// We build a display-column-to-String.Index mapping once per line (O(n)),
    /// then look up each span boundary in O(1).
    ///
    /// Unlike the LineBuffer path, no gap-filling transparent spaces are needed
    /// because the BEAM sends composed text with virtual text already spliced.
    package func buildAttributedString(text: String, spans: [GUIHighlightSpan], baseFont: CTFont? = nil) -> NSAttributedString {
        let result = NSMutableAttributedString()

        guard !text.isEmpty else { return result }

        let defaultFont = baseFont ?? fontManager.primary.ctFont
        let defaultFgColor = nsColor(from: defaultFgRGB)
        let ligatures = baseFont != nil ? 0 : (fontManager.primary.ligaturesEnabled ? 2 : 0)

        if spans.isEmpty {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: defaultFont,
                .foregroundColor: defaultFgColor,
                .ligature: ligatures
            ]
            result.append(NSAttributedString(string: text, attributes: attrs))
            return result
        }

        if text.utf8.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) {
            return buildASCIIAttributedString(text: text, spans: spans, defaultFgColor: defaultFgColor, ligatures: ligatures, baseFont: baseFont)
        }

        let columnMap = buildDisplayColumnMap(for: text)
        let totalDisplayCols = columnMap.count - 1

        var lastCol = 0

        for span in spans {
            let spanStart = min(Int(span.startCol), totalDisplayCols)
            let spanEnd = min(Int(span.endCol), totalDisplayCols)

            // Fill gap before this span with default-styled text.
            if spanStart > lastCol {
                let gapStartIdx = columnMap[min(lastCol, columnMap.count - 1)]
                let gapEndIdx = columnMap[min(spanStart, columnMap.count - 1)]
                if gapStartIdx < gapEndIdx {
                    let gapText = String(text[gapStartIdx..<gapEndIdx])
                    let gapAttrs: [NSAttributedString.Key: Any] = [
                        .font: defaultFont,
                        .foregroundColor: defaultFgColor,
                        .ligature: ligatures
                    ]
                    result.append(NSAttributedString(string: gapText, attributes: gapAttrs))
                }
            }

            guard spanStart < spanEnd else { continue }

            let segStartIdx = columnMap[spanStart]
            let segEndIdx = columnMap[min(spanEnd, columnMap.count - 1)]
            guard segStartIdx < segEndIdx else { continue }
            let segText = String(text[segStartIdx..<segEndIdx])

            let font = resolveFont(for: span, baseFont: baseFont)
            let fgColor = span.fg != 0 ? nsColor(from: span.fg) : defaultFgColor

            var attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: fgColor,
                .ligature: ligatures
            ]

            if span.isUnderline {
                if span.isCurl {
                    attrs[.underlineStyle] = NSUnderlineStyle.thick.rawValue
                } else {
                    attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
                }
            }

            if span.isStrikethrough {
                attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
                attrs[.strikethroughColor] = fgColor
            }

            result.append(NSAttributedString(string: segText, attributes: attrs))
            lastCol = spanEnd
        }

        // Append trailing text, including a line made entirely of zero-width graphemes.
        if lastCol < totalDisplayCols || totalDisplayCols == 0 {
            let tailStartIdx = totalDisplayCols == 0 ? text.startIndex : columnMap[lastCol]
            let tailText = String(text[tailStartIdx...])
            if !tailText.isEmpty {
                let tailAttrs: [NSAttributedString.Key: Any] = [
                    .font: defaultFont,
                    .foregroundColor: defaultFgColor,
                    .ligature: ligatures
                ]
                result.append(NSAttributedString(string: tailText, attributes: tailAttrs))
            }
        }

        return result
    }

    private func buildASCIIAttributedString(text: String, spans: [GUIHighlightSpan], defaultFgColor: NSColor, ligatures: Int, baseFont: CTFont? = nil) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let nsText = text as NSString
        let totalDisplayCols = nsText.length
        let defaultAttrs: [NSAttributedString.Key: Any] = [
            .font: baseFont ?? fontManager.primary.ctFont,
            .foregroundColor: defaultFgColor,
            .ligature: ligatures
        ]
        var lastCol = 0

        for span in spans {
            let spanStart = min(Int(span.startCol), totalDisplayCols)
            let spanEnd = min(Int(span.endCol), totalDisplayCols)

            if spanStart > lastCol {
                appendASCII(text: nsText, start: lastCol, end: spanStart, attrs: defaultAttrs, to: result)
            }

            guard spanStart < spanEnd else { continue }

            let font = resolveFont(for: span, baseFont: baseFont)
            let fgColor = span.fg != 0 ? nsColor(from: span.fg) : defaultFgColor
            var attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: fgColor,
                .ligature: ligatures
            ]

            if span.isUnderline {
                attrs[.underlineStyle] = span.isCurl ? NSUnderlineStyle.thick.rawValue : NSUnderlineStyle.single.rawValue
            }

            if span.isStrikethrough {
                attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
                attrs[.strikethroughColor] = fgColor
            }

            let segment = nsText.substring(with: NSRange(location: spanStart, length: spanEnd - spanStart))
            result.append(NSAttributedString(string: segment, attributes: attrs))
            lastCol = spanEnd
        }

        if lastCol < totalDisplayCols {
            appendASCII(text: nsText, start: lastCol, end: totalDisplayCols, attrs: defaultAttrs, to: result)
        }

        return result
    }

    private func appendASCII(text: NSString, start: Int, end: Int, attrs: [NSAttributedString.Key: Any], to result: NSMutableAttributedString) {
        guard start < end else { return }
        let segment = text.substring(with: NSRange(location: start, length: end - start))
        result.append(NSAttributedString(string: segment, attributes: attrs))
    }

    // MARK: - Display Column Mapping

    /// Builds a mapping from display column offset to String.Index.
    ///
    /// The array has `totalDisplayCols + 1` entries, where `map[col]` is
    /// the String.Index at that display column. A two-column grapheme occupies
    /// two entries, and zero-width graphemes stay in the text without adding entries.
    /// Built once per line in O(n), enabling O(1) span boundary lookups.
    package func buildDisplayColumnMap(for text: String) -> [String.Index] {
        var map: [String.Index] = []
        // Reserve a reasonable estimate (most chars are 1 column)
        map.reserveCapacity(text.count + text.count / 4)

        var index = text.startIndex
        var unassignedStart = index
        while index < text.endIndex {
            let width = GUIDisplayColumnMap.width(of: text[index])
            text.formIndex(after: &index)
            guard width > 0 else { continue }
            // Include any preceding zero-width graphemes in this column's slice.
            map.append(unassignedStart)
            if width == 2 { map.append(unassignedStart) }
            unassignedStart = index
        }
        // Sentinel: one past the end
        map.append(text.endIndex)
        return map
    }

    // MARK: - Font Resolution

    /// Resolve CTFont for a highlight span.
    /// When bold attr is set but weight is default (0), use weight 5 (bold).
    private func resolveFont(for span: GUIHighlightSpan, baseFont: CTFont? = nil) -> CTFont {
        if let baseFont {
            var traits: CTFontSymbolicTraits = []
            if span.isBold || span.fontWeight >= 5 { traits.insert(.traitBold) }
            if span.isItalic { traits.insert(.traitItalic) }
            guard !traits.isEmpty else { return baseFont }
            return CTFontCreateCopyWithSymbolicTraits(baseFont, CTFontGetSize(baseFont), nil, traits, traits) ?? baseFont
        }
        let face = fontManager.fontFace(for: span.fontId)
        let weight: UInt8 = (span.isBold && span.fontWeight == 0) ? 5 : span.fontWeight
        return face.fontForWeight(weight, isItalic: span.isItalic)
    }

    // MARK: - Color Conversion

    /// Convert 24-bit RGB to NSColor.
    private func nsColor(from rgb: UInt32) -> NSColor {
        if let cached = nsColorCache[rgb] {
            return cached
        }

        let r = CGFloat((rgb >> 16) & 0xFF) / 255.0
        let g = CGFloat((rgb >> 8) & 0xFF) / 255.0
        let b = CGFloat(rgb & 0xFF) / 255.0
        let color = NSColor(red: r, green: g, blue: b, alpha: 1.0)
        nsColorCache[rgb] = color
        return color
    }

}
