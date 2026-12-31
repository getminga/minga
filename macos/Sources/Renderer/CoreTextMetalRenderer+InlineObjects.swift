import MingaUI
import Dispatch
import Metal
import QuartzCore
import AppKit
import os.log
import os.signpost
import MingaProtocol
import MingaRustCore

// MARK: - Inline objects (#5297)

/// The pointer on an inline object capsule: which object, its kind, and whether it is on the remove button in the icon slot.
package struct InlineObjectHover: Equatable, Sendable {
    let windowID: UInt16
    let objectID: UInt32
    let kind: GUIInlineObject.Kind
    let onRemove: Bool
}

/// One drawn row's inline objects and where this frame draws the row, in pixels before the composer's placement.
struct InlineObjectRowPass {
    let row: RenderRow
    let textRow: PresentedTextLayout.Row
    let presentationID: UInt64
    let windowID: UInt16
    let presentationRow: Int
    let composedStartColumn: Int
    let rowY: Float
    let lineY: Float
    let rowHeight: Float
    let textHeight: Float
    let cellWidth: Float
    let scale: Float
    let clipLeft: Float
    let clipRight: Float
    let clipTop: Float
    let clipBottom: Float
    let transform: AgentPromptPresentationTransform?
}

extension CoreTextMetalRenderer {
    /// An inline object's capsule is 0.875 of a text line tall (`design/boards/Composer_Image.dc.html`: 14 of 16 px), with fully round ends.
    nonisolated static let inlineObjectHeightRatio: Float = 0.875

    /// The text a capsule shows and where it starts in the object's label, in UTF-16 units: "Image 1" from "󰋩 [Image 1]".
    /// The icon and the brackets are the terminal's drawing; the capsule draws the icon itself and needs no brackets.
    /// File mentions pass `stripBrackets: false` so dynamic paths containing `[id]` remain intact.
    package nonisolated static func inlineObjectCaption(_ label: String, stripBrackets: Bool = true) -> (text: String, utf16Offset: Int) {
        if stripBrackets, let open = label.firstIndex(of: "["), let close = label.lastIndex(of: "]"), open < close {
            let start = label.index(after: open)
            return (String(label[start..<close]), label[..<start].utf16.count)
        }
        let start = label.index(label.startIndex, offsetBy: min(2, label.count))
        return (String(label[start...]).trimmingCharacters(in: .whitespaces), label[..<start].utf16.count)
    }

    /// Whether `selection` takes any of `columns` on presentation row `row`. The BEAM widens a selection to whole objects, so touching is covering.
    nonisolated static func selectionCovers(_ selection: GUISelectionOverlay?, row: Int, columns: Range<Int>) -> Bool {
        guard let selection, row >= Int(selection.startRow), row <= Int(selection.endRow) else { return false }
        let bounded = selection.type == .block
        let low = bounded || (selection.type == .char && row == Int(selection.startRow)) ? Int(selection.startCol) : Int.min
        let high = bounded || (selection.type == .char && row == Int(selection.endRow)) ? Int(selection.endCol) : Int.max
        return columns.lowerBound < high && columns.upperBound > low
    }

    /// Converts an sRGB `SIMD3<Float>` color to a packed 24-bit RGB integer.
    package nonisolated static func rgb24(from color: SIMD3<Float>) -> UInt32 {
        let r = UInt32(max(0, min(255, Int((color.x * 255).rounded()))))
        let g = UInt32(max(0, min(255, Int((color.y * 255).rounded()))))
        let b = UInt32(max(0, min(255, Int((color.z * 255).rounded()))))
        return (r << 16) | (g << 8) | b
    }

    /// Resolves the fill and WCAG AA (`>= 4.5:1`) foreground ink for a Normal-mode cursor-covered inline-object capsule.
    /// Uses the active theme's `.focus` role color when present, falling back to `fallbackCursorColor` otherwise.
    package static func inlineObjectCursorColors(
        themeColors: ThemeColors?, fallbackCursorColor: SIMD3<Float>, surfaceRGB: UInt32
    ) -> (fill: SIMD3<Float>, fillRGB: UInt32, inkRGB: UInt32) {
        let sentFocusRGB = themeColors?.sentRoleColorRGB(.focus)
        let fillRGB = sentFocusRGB ?? rgb24(from: fallbackCursorColor)
        let fill = sentFocusRGB.map { rgb in
            SIMD3<Float>(
                Float((rgb >> 16) & 0xFF) / 255.0,
                Float((rgb >> 8) & 0xFF) / 255.0,
                Float(rgb & 0xFF) / 255.0
            )
        } ?? fallbackCursorColor
        let inkRGB = ThemeColors.contrastingInkRGB(on: fillRGB, surfaceRGB: surfaceRGB)
        return (fill, fillRGB, inkRGB)
    }

    /// Computes the painted capsule rect and full-column hit rect in pixels for an inline object.
    ///
    /// Composer (`isPrompt`) rows render in 13.5 pt SF Pro Text inside a `rowHeight`-tall row, so their capsule scales to the composer line height (`rowHeight * 0.875`, capped at `ConversationMetrics.proseLineHeight`), aligns vertically to the prompt font's visual cap-to-descent box (clamped inside the row so stacked rows stay separated and the bottom row never clips), and insets horizontally by `Spacing.pixel` (1 pt) per side so an adjacent Insert-mode beam clears the rounded cap cleanly while keeping hit-testing on the full span. Non-prompt editor rows keep the existing `foldCapsuleRect` geometry unchanged.
    package static func inlineObjectCapsuleRect(
        left: Float, right: Float, rowY: Float, lineY: Float,
        rowHeight: Float, textHeight: Float, linePixelHeight: Float, scale: Float,
        isPrompt: Bool, promptBaseline: Float, promptCapHeight: Float, promptDescent: Float,
        clipLeft: Float, clipRight: Float, clipTop: Float, clipBottom: Float
    ) -> (paintRect: CGRect, hitRect: CGRect, whole: Bool)? {
        guard right > left else { return nil }
        if !isPrompt {
            guard let capsule = foldCapsuleRect(
                left: left, right: right, rowY: rowY, rowHeight: rowHeight, textHeight: textHeight, sizeRatio: 1,
                clipLeft: clipLeft, clipRight: clipRight, clipTop: clipTop, clipBottom: clipBottom,
                heightRatio: inlineObjectHeightRatio
            ) else { return nil }
            return (capsule.rect, capsule.rect, capsule.whole)
        }

        // Inset each side by 1 pt (clamped to <= 25% of width so narrow capsules never collapse) so an adjacent 2 pt Insert-mode beam separates cleanly from the rounded end without shifting text columns or wrapping.
        let inset = min(Float(Spacing.pixel) * scale, (right - left) * 0.25)
        let paintLeft = left + inset
        let paintRight = right - inset
        let paintWidth = paintRight - paintLeft
        guard paintWidth > 0 else { return nil }

        let composerLineHeight = min(rowHeight, Float(ConversationMetrics.proseLineHeight) * scale)
        let height = min(floor(composerLineHeight * inlineObjectHeightRatio), floor(rowHeight))
        guard height > 0 else { return nil }

        // Center on the prompt text's visual [capHeight .. descent] box rather than the full font ascent box, keeping descenders ('p', 'g') comfortably inside the pill while staying strictly within the row.
        let baselineY = lineY + linePixelHeight - promptBaseline * scale
        let visualCenterY = baselineY - (promptCapHeight - promptDescent) * 0.5 * scale
        let idealY = snapToPixel(visualCenterY - height * 0.5)
        let minRowY = ceil(rowY)
        let maxRowY = max(minRowY, floor(rowY + rowHeight - height))
        let y = min(max(idealY, minRowY), maxRowY)

        guard let vertical = clipVerticalQuad(y: y, height: height, top: clipTop, bottom: clipBottom),
              let horizontal = clipHorizontalRect(x: paintLeft, width: paintWidth, left: clipLeft, right: clipRight) else {
            return nil
        }
        let whole = vertical.height == height && abs(horizontal.width - paintWidth) < 0.01
        let paintRect = CGRect(
            x: CGFloat(horizontal.x), y: CGFloat(vertical.y),
            width: CGFloat(horizontal.width), height: CGFloat(vertical.height)
        )
        let hitHorizontal = clipHorizontalRect(x: left, width: right - left, left: clipLeft, right: clipRight) ?? horizontal
        let hitRect = CGRect(
            x: CGFloat(hitHorizontal.x), y: CGFloat(vertical.y),
            width: CGFloat(hitHorizontal.width), height: CGFloat(vertical.height)
        )
        return (paintRect, hitRect, whole)
    }

    /// Draws each inline object of one row: its capsule in the fold capsule's tint (the cursor, selection or hover colour when one holds
    /// it), the icon slot (the photo, or × while the pointer is on the capsule) and its label, at `opacity` while it fades in. The row's
    /// own texture draws the object's cells clear (`WindowContentRenderer.concealingInlineObjects`). Returns the capsules for hit
    /// tests and whether the block cursor's fill took a capsule, which then replaces the one-cell block.
    ///
    /// `frameMetrics` is the caller's frame counters. The surface pass already holds the renderer's own counters for the whole pass,
    /// so borrowing the property again here is a simultaneous modification that Swift's exclusivity checks abort on.
    func appendInlineObjects(
        _ pass: InlineObjectRowPass, content: CommittedWindow, cursorColumn: Int?, defaultBg: SIMD3<Float>, defaultBgRGB: UInt32,
        hover: InlineObjectHover?, opacity: [UInt32: Float], wcr: WindowContentRenderer, atlas: LineTextureAtlas,
        quads: inout [QuadGPU], lines: inout [LineGPU], metrics frameMetrics: inout FrameMetrics
    ) -> (objects: [PresentedEditorGeometry.InlineObject], cursorFilled: Bool) {
        let columns = GUIDisplayColumnMap(pass.row.text)
        let mutedRGB = currentThemeColors?.roleColorRGB(.textMuted) ?? wcr.defaultFgRGB
        let selectionColor = currentThemeColors?.selectionBgSIMD ?? Self.systemSelectionColor
        let cursorColors = Self.inlineObjectCursorColors(
            themeColors: currentThemeColors, fallbackCursorColor: cursorColor, surfaceRGB: defaultBgRGB
        )
        let isPrompt = pass.windowID == 65_534
        let points = CGFloat(pass.scale)
        var objects: [PresentedEditorGeometry.InlineObject] = []
        var cursorFilled = false
        for object in pass.row.inlineObjects {
            let startUTF16 = pass.textRow.composedUTF16Start + columns.utf16Offset(at: Int(object.startCol))
            let endUTF16 = pass.textRow.composedUTF16Start + columns.utf16Offset(at: Int(object.endCol))
            let left = Float(pass.textRow.x(at: UInt32(startUTF16))) * pass.scale
            let right = Float(pass.textRow.x(at: UInt32(endUTF16))) * pass.scale
            guard let capsule = Self.inlineObjectCapsuleRect(
                left: left, right: right, rowY: pass.rowY, lineY: pass.lineY,
                rowHeight: pass.rowHeight, textHeight: pass.textHeight, linePixelHeight: Float(wcr.linePixelHeight),
                scale: pass.scale, isPrompt: isPrompt,
                promptBaseline: Float(wcr.promptBaseline), promptCapHeight: Float(wcr.promptCapHeight),
                promptDescent: Float(wcr.promptDescent),
                clipLeft: pass.clipLeft, clipRight: pass.clipRight, clipTop: pass.clipTop, clipBottom: pass.clipBottom
            ) else { continue }

            let fullColumns = (pass.composedStartColumn + Int(object.startCol))..<(pass.composedStartColumn + Int(object.endCol))
            let onCursor = cursorColumn.map { fullColumns.contains($0) } ?? false
            let selected = !onCursor && Self.selectionCovers(content.selection, row: pass.presentationRow, columns: fullColumns)
            let hovered = hover?.windowID == pass.windowID && hover?.objectID == object.objectId
            // The BEAM tints the marker's cells with the fold capsule's colours (`Theme.fold_summary_colors/1`).
            let span = pass.row.spans.first { $0.startCol <= object.startCol && $0.endCol >= object.endCol && $0.bg != 0 }
            let tint = span.map { colorFromU24($0.bg, default: defaultBg) }
                ?? defaultBg + (colorFromU24(mutedRGB, default: defaultBg) - defaultBg) * Self.foldCapsuleRestMix
            let labelRGB: UInt32 = span.map { $0.fg != 0 ? $0.fg : wcr.defaultFgRGB } ?? wcr.defaultFgRGB
            let alpha = opacity[object.objectId] ?? 1
            cursorFilled = cursorFilled || onCursor

            var quad = QuadGPU()
            quad.position = SIMD2<Float>(Float(capsule.paintRect.minX), Float(capsule.paintRect.minY))
            quad.size = SIMD2<Float>(Float(capsule.paintRect.width), Float(capsule.paintRect.height))
            quad.color = onCursor ? cursorColors.fill
                : selected ? selectionColor
                : hovered ? Self.foldCapsuleHoverFill(tint, surface: defaultBg) : tint
            quad.alpha = alpha
            quad.paint = (capsule.whole ? QuadPaint.capsule : .solid).rawValue
            quads.append(quad)

            let caption = Self.inlineObjectCaption(object.label, stripBrackets: object.kind != .file)
            let labelX = Float(pass.textRow.x(at: UInt32(startUTF16 + caption.utf16Offset))) * pass.scale
            let iconLeft: Float
            let iconSlotWidth: Float
            if isPrompt, labelX > left {
                let pad = Float(Spacing.xs) * pass.scale
                iconLeft = left + pad
                iconSlotWidth = max(labelX - iconLeft - Float(Spacing.hairline) * pass.scale, 1)
            } else {
                // Non-prompt rows use the editor grid: two cells after the capsule's leading padding cell.
                iconLeft = left + pass.cellWidth
                iconSlotWidth = 2 * pass.cellWidth
            }
            let iconWidth = Int(iconSlotWidth.rounded())
            let icon: WindowContentRenderer.InlineObjectIcon = switch object.kind {
            case .image:
                if hovered {
                    hover?.onRemove == true ? .removeArmed : .remove
                } else if onCursor {
                    .photoOnCursor
                } else if selected {
                    .photoSelected
                } else {
                    .photo
                }
            case .paste:
                if onCursor {
                    .pasteOnCursor
                } else if hovered || selected {
                    .pasteHighlighted
                } else {
                    .paste
                }
            case .file:
                if hovered {
                    hover?.onRemove == true ? .removeArmed : .remove
                } else if onCursor {
                    .fileOnCursor
                } else if selected {
                    .fileSelected
                } else {
                    .file
                }
            }
            let iconInk = onCursor ? cursorColors.inkRGB : (hovered || selected) ? labelRGB : mutedRGB
            let thumbnailEntry: AtlasEntry? = if object.kind == .image, !hovered,
                                                 let meta = assetThumbnailCache?.metadata(windowID: pass.windowID, objectID: object.objectId),
                                                 let decoded = assetThumbnailCache?.image(forSHA256: meta.sha256) {
                wcr.renderInlineObjectThumbnail(
                    decoded.thumbnail, sha256: meta.sha256, objectId: object.objectId,
                    width: iconWidth, windowId: pass.windowID, atlas: atlas, metrics: &frameMetrics
                )
            } else {
                nil
            }
            if let entry = thumbnailEntry ?? wcr.renderInlineObjectIcon(
                icon, ink: iconInk, backdrop: defaultBgRGB, width: iconWidth, windowId: pass.windowID,
                atlas: atlas, metrics: &frameMetrics
            ) {
                let iconY = isPrompt
                    ? Self.snapToPixel(Float(capsule.paintRect.midY) - Float(entry.pixelHeight) * 0.5)
                    : pass.lineY
                if let line = Self.clippedLineInstance(
                    entry: entry, atlas: atlas, x: iconLeft, y: iconY,
                    left: pass.clipLeft, right: pass.clipRight, top: pass.clipTop, bottom: pass.clipBottom, alpha: alpha
                ) {
                    lines.append(line)
                }
            }
            if !caption.text.isEmpty, let entry = wcr.renderInlineObjectLabel(
                caption.text, fg: onCursor ? cursorColors.inkRGB : labelRGB, objectId: object.objectId, onCursor: onCursor,
                windowId: pass.windowID, atlas: atlas, metrics: &frameMetrics
            ), let line = Self.clippedLineInstance(
                entry: entry, atlas: atlas, x: labelX, y: pass.lineY,
                left: pass.clipLeft, right: min(pass.clipRight, right), top: pass.clipTop, bottom: pass.clipBottom, alpha: alpha
            ) {
                lines.append(line)
            }

            var rect = CGRect(x: capsule.hitRect.minX / points, y: capsule.hitRect.minY / points,
                              width: capsule.hitRect.width / points, height: capsule.hitRect.height / points)
            var iconRect = CGRect(x: CGFloat(iconLeft) / points, y: rect.minY, width: CGFloat(iconSlotWidth) / points, height: rect.height)
            if let transform = pass.transform {
                rect = transform.rect(rect)
                iconRect = transform.rect(iconRect)
            }
            guard !rect.isNull, !rect.isEmpty else { continue }
            func position(_ utf16: Int) -> EditorTextTarget {
                EditorTextTarget(windowID: pass.windowID, presentationID: pass.presentationID, rowIndex: pass.textRow.rowIndex,
                                 rowID: pass.textRow.rowID, utf16Offset: UInt32(utf16))
            }
            objects.append(PresentedEditorGeometry.InlineObject(
                windowID: pass.windowID, objectID: object.objectId, kind: object.kind, rect: rect,
                iconRect: iconRect.isNull ? .zero : iconRect,
                start: position(startUTF16), end: position(endUTF16), label: caption.text,
                accessibilityLabel: object.accessibilityLabel
            ))
        }
        return (objects, cursorFilled)
    }
}
