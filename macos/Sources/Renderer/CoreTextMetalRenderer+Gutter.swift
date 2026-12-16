import MingaUI
import Dispatch
import Metal
import QuartzCore
import AppKit
import os.log
import os.signpost
import MingaProtocol
import MingaRustCore

extension CoreTextMetalRenderer {
    // MARK: - Native Gutter Rendering

    /// Renders line numbers and signs natively from structured gutter data.
    ///
    /// Line numbers are rendered as CTLine textures through the existing
    /// WindowContentRenderer. Git signs are drawn as colored Metal quads.
    /// Diagnostic signs are rendered as CTLine textures.
    func renderGutterEntries(
        gutter: Wire.WindowGutter,
        authorship: MingaAuthorship?,
        cellW: Float, cellH: Float, scale: Float,
        textYOffset: Float,
        contentTopPx: Float,
        contentBottomPx: Float,
        frameState: FrameState,
        gutterLeftMarginPx: Float,
        gutterPaddingPx: Float,
        viewportWidthPx: Float,
        isMouseInGutter: Bool,
        gutterHoverWindowId: UInt16?,
        gutterHoverRowIndex: Int?,
        scrollOffsetY: Float,
        slice: RendererRowSlice,
        rowStore: ResidentRowStore,
        hiddenRows: HiddenRowRanges,
        shownCursorLine: UInt32,
        foldMotion: FoldMotionFrame? = nil,
        atlas: LineTextureAtlas,
        windowRenderer: WindowContentRenderer,
        bgQuads: inout [QuadGPU],
        lineInstances: inout [LineGPU],
        gutterMarkInstances: inout [LineGPU],
        gutterMarkQuads: inout [QuadGPU],
        ribbonMarks: inout [PresentedEditorGeometry.RibbonMark]
    ) {
        let signColWidth = Int(gutter.signColWidth)
        let baseCol = gutter.contentCol

        let clipTop = contentTopPx
        let paneClipBottom = contentBottomPx
        let rowOrigin = contentTopPx - scrollOffsetY
        var firstVisibleSourceRow = true
        var twistClipTop = clipTop

        for (offset, row) in slice.rows.enumerated() {
            let rowIndex = slice.rowIndices[offset]
            let presentationRow = offset - slice.overscanBeforeRows
            let atlasRow = UInt16(clamping: offset)
            let rowY = Self.viewportLocalRowY(localRow: presentationRow, origin: rowOrigin, cellHeight: cellH, scale: scale, motion: foldMotion)
            // A fold row in motion shows only inside the fold's open part.
            let clipBottom = foldMotion?.clipBottomPx(row: presentationRow, originPx: rowOrigin, pitchPx: cellH * scale, paneBottom: paneClipBottom) ?? paneClipBottom
            guard CoreTextMetalRenderer.clipVerticalQuad(y: rowY, height: cellH * scale, top: clipTop, bottom: clipBottom) != nil else { continue }
            let yPos = rowY
            let xOffset = Float(baseCol) * cellW * scale + gutterLeftMarginPx
            // With a fold cell the sign starts right after the line-number cells, or at the gutter's edge with
            // numbers off, so the columns read number, sign, mark. Without one it keeps its older place.
            let signX = signColWidth >= 3
                ? xOffset + Float(gutter.lineNumberWidth) * cellW * scale
                : xOffset + Float(max(Int(gutter.lineNumberWidth) - 1, 0)) * cellW * scale
            let foldX = xOffset + Float(Self.foldColumnOffset(gutter)) * cellW * scale

            // Use the code-facing point gap without moving the sign, line number or text rectangles.
            if let authorship, row.showsSourceText {
                let continuation = row.rowType == .wrapContinuation
                let pin = firstVisibleSourceRow
                firstVisibleSourceRow = false
                if let mark = authorship.mark(line: row.bufLine, pin: pin, continuation: continuation) {
                    let pinned = pin && mark.isHead && (continuation || mark.firstLine < row.bufLine)
                    let markWidth = max(Int((10 * scale).rounded(.down)), 1)
                    let prefix = Float(signColWidth + Int(gutter.lineNumberWidth)) * cellW * scale
                    let x = xOffset + prefix + (gutterPaddingPx - Float(markWidth)) / 2
                    if pinned && yPos > clipTop,
                       let body = renderGutterTwist(
                           mark: mark, head: false, line: row.bufLine, pinned: false,
                           windowId: gutter.windowId, background: frameState.defaultBg,
                           x: x, y: yPos, width: markWidth, height: cellH * scale,
                           clipTop: clipTop + cellH * scale, clipBottom: clipBottom, atlas: atlas,
                           windowRenderer: windowRenderer, bgQuads: &gutterMarkQuads, lineInstances: &gutterMarkInstances
                       ) {
                        // A pointer hits the mark where this frame paints it, a mark on a row in motion included.
                        ribbonMarks.append(.init(
                            rect: CGRect(x: CGFloat(x / scale), y: CGFloat(body.y / scale),
                                         width: CGFloat(Float(markWidth) / scale), height: CGFloat(body.height / scale)),
                            head: nil
                        ))
                    }
                    if let painted = renderGutterTwist(
                        mark: mark, head: mark.isHead, line: row.bufLine, pinned: pinned, windowId: gutter.windowId,
                        background: frameState.defaultBg,
                        x: x, y: pinned ? clipTop : yPos, width: markWidth, height: cellH * scale,
                        clipTop: twistClipTop, clipBottom: clipBottom, atlas: atlas,
                        windowRenderer: windowRenderer, bgQuads: &gutterMarkQuads, lineInstances: &gutterMarkInstances
                    ) {
                        let role = mark.authoredRole
                        let head: PresentedEditorGeometry.ReviewHead? = if mark.isHead,
                            role == .pending || role == .deletion {
                            .init(windowID: gutter.windowId, gutterRevision: authorship.revision,
                                  kind: role == .pending ? .pending : .deletion,
                                  unit: mark.unit, sourceLine: mark.firstLine, byteColumn: mark.firstColumn,
                                  ownerLabel: authorship.unitLabel(for: mark.unit))
                        } else {
                            nil
                        }
                        ribbonMarks.append(.init(
                            rect: CGRect(x: CGFloat(x / scale), y: CGFloat(painted.y / scale),
                                         width: CGFloat(Float(markWidth) / scale), height: CGFloat(painted.height / scale)),
                            head: head
                        ))
                        // Following scrolled rows may reach into the sticky row. They
                        // must not paint over the head or its physical input target.
                        if pinned { twistClipTop = clipTop + cellH * scale }
                    }
                }
            }

            let entry = gutter.entries.entry(visualRow: row, rowIndex: rowIndex)
            // Visual review marks may decorate a row with no source gutter entry.
            if let paint = Self.gutterNumberPaint(
                row: row, entry: entry, gutter: gutter, shownCursorLine: shownCursorLine,
                colors: frameState.gutterColors
            ) {
                renderGutterLineNumber(
                    paint: paint, gutter: gutter,
                    atlasRow: atlasRow, yPos: yPos + textYOffset, xOffset: xOffset,
                    cellW: cellW, scale: scale,
                    clipTop: clipTop, clipBottom: clipBottom,
                    atlas: atlas, windowRenderer: windowRenderer, lineInstances: &lineInstances
                )
            }
            guard let entry else { continue }

            // Keep signs to the right of the digits and dedicated fold control.
            if signColWidth > 0 {
                renderGutterSign(
                    entry: entry, windowId: gutter.windowId, atlasRow: atlasRow, yPos: yPos,
                    textYOffset: textYOffset, xOffset: signX,
                    cellW: cellW, cellH: cellH, scale: scale,
                    frameState: frameState,
                    clipTop: clipTop, clipBottom: clipBottom,
                    atlas: atlas, windowRenderer: windowRenderer,
                    bgQuads: &bgQuads, lineInstances: &lineInstances
                )
            }

            // The fold control has its own cell and never displaces a sign.
            if signColWidth >= 3 {
                appendFoldRangeHighlight(
                    entry: entry, rowIndex: rowIndex, store: rowStore, hiddenRows: hiddenRows, yPos: yPos,
                    presentationRow: presentationRow, rowOrigin: rowOrigin, foldMotion: foldMotion,
                    gutter: gutter, xOffset: xOffset,
                    signColWidth: signColWidth,
                    cellW: cellW, cellH: cellH, scale: scale,
                    frameState: frameState,
                    gutterPaddingPx: gutterPaddingPx,
                    viewportWidthPx: viewportWidthPx,
                    gutterHoverWindowId: gutterHoverWindowId,
                    gutterHoverRowIndex: gutterHoverRowIndex,
                            clipTop: clipTop, clipBottom: clipBottom,
                    bgQuads: &bgQuads,
                )

                renderGutterFoldIndicator(
                    entry: entry, yPos: yPos, foldX: foldX,
                    cellW: cellW, cellH: cellH, scale: scale,
                    frameState: frameState,
                    isMouseInGutter: isMouseInGutter,
                    gutterHoverWindowId: gutterHoverWindowId,
                    gutter: gutter,
                    markTurn: foldMotion?.headerRow == presentationRow ? foldMotion?.markTurn : nil,
                            clipTop: clipTop, clipBottom: clipBottom,
                    bgQuads: &bgQuads,
                )
            }
        }
    }

    private func renderGutterTwist(
        mark: MingaAuthorshipStrand, head: Bool, line: UInt32, pinned: Bool,
        windowId: UInt16, background: UInt32, x: Float, y: Float, width: Int, height: Float,
        clipTop: Float, clipBottom: Float, atlas: LineTextureAtlas, windowRenderer: WindowContentRenderer,
        bgQuads: inout [QuadGPU], lineInstances: inout [LineGPU]
    ) -> (y: Float, height: Float)? {
        let theme = currentThemeColors
        let role = mark.authoredRole
        if role == .you {
            let humanColor = theme?.roleColorRGB(.you) ?? windowRenderer.defaultFgRGB
            let strandWidth = max(1, Float(width) * 0.15)
            let color = colorFromU24(humanColor, default: .zero)
            let quad = appendClippedGutterQuad(x: x + (Float(width) - strandWidth) / 2, y: y,
                                              width: strandWidth, height: height, color: color, alpha: 1,
                                              clipTop: clipTop, clipBottom: clipBottom, quads: &bgQuads)
            return quad.map { (y: $0.position.y, height: $0.size.y) }
        }
        let variant: TwistVariant
        if role == .kept {
            variant = .kept
        } else if head {
            variant = .head
        } else {
            variant = line == mark.lastLine ? .last : .body
        }
        let single = variant == .head && mark.firstLine == mark.lastLine
        let strand = theme?.roleColorRGB(variant.strand) ?? windowRenderer.defaultFgRGB
        let shadeRole = mark.sharedWithUser ? TwistVariant.shared.shade : variant.shade
        let shade = shadeRole.flatMap { theme?.roleColorRGB($0) } ?? strand
        guard let entry = windowRenderer.renderGutterTwist(
            variant, singleLine: single, shared: mark.sharedWithUser, strand: strand, shade: shade, background: background,
            width: width, windowId: windowId, atlas: atlas, metrics: &frameMetrics
        ) else { return nil }
        let (origin, size) = atlas.uvForSlot(entry.slotIndex, pixelWidth: entry.pixelWidth)
        let published = appendClippedGutterLine(x: x, y: y, width: Float(entry.pixelWidth), height: height,
                                                uvOrigin: origin, uvSize: size, clipTop: clipTop,
                                                clipBottom: clipBottom, lineInstances: &lineInstances)
        if pinned {
            appendClippedGutterQuad(x: x, y: y + height - 1, width: Float(width), height: 1,
                                    color: .zero, alpha: 0.26, clipTop: clipTop,
                                    clipBottom: clipBottom, quads: &bgQuads)
        }
        return published.map { (y: $0.position.y, height: $0.size.y) }
    }

    func drawLineTextures(
        _ instances: [LineGPU], in buffer: MTLBuffer, byteOffset: Int, texture: MTLTexture,
        encoder: MTLRenderCommandEncoder, uniforms: inout CTUniformsGPU
    ) {
        guard !instances.isEmpty else { return }
        _ = instances.withUnsafeBytes { bytes in
            memcpy(buffer.contents() + byteOffset, bytes.baseAddress!, bytes.count)
        }
        encoder.setRenderPipelineState(linePipeline)
        encoder.setVertexBuffer(buffer, offset: byteOffset, index: 0)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<CTUniformsGPU>.size, index: 1)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: instances.count)
    }

    @discardableResult
    private func appendClippedGutterQuad(
        x: Float, y: Float, width: Float, height: Float,
        color: SIMD3<Float>, alpha: Float,
        clipTop: Float, clipBottom: Float,
        quads: inout [QuadGPU]
    ) -> QuadGPU? {
        guard let clipped = CoreTextMetalRenderer.clipVerticalQuad(y: y, height: height, top: clipTop, bottom: clipBottom) else { return nil }
        var quad = QuadGPU()
        quad.position = SIMD2<Float>(x, clipped.y)
        quad.size = SIMD2<Float>(width, clipped.height)
        quad.color = color
        quad.alpha = alpha
        quads.append(quad)
        return quad
    }

    @discardableResult
    func appendClippedGutterLine(
        x: Float, y: Float, width: Float, height: Float,
        uvOrigin: SIMD2<Float>, uvSize: SIMD2<Float>,
        clipTop: Float, clipBottom: Float,
        lineInstances: inout [LineGPU]
    ) -> LineGPU? {
        guard let clipped = CoreTextMetalRenderer.clipVerticalQuad(y: y, height: height, top: clipTop, bottom: clipBottom) else { return nil }
        let topRatio = height > 0 ? (clipped.y - y) / height : 0
        let visibleRatio = height > 0 ? clipped.height / height : 0
        var lineGPU = LineGPU()
        lineGPU.position = SIMD2<Float>(x, clipped.y)
        lineGPU.size = SIMD2<Float>(width, clipped.height)
        lineGPU.uvOrigin = SIMD2<Float>(uvOrigin.x, uvOrigin.y + uvSize.y * topRatio)
        lineGPU.uvSize = SIMD2<Float>(uvSize.x, uvSize.y * visibleRatio)
        lineInstances.append(lineGPU)
        return lineGPU
    }

    /// Draws themed diagnostic marks and Git bars as quads, and text signs through the atlas.
    private func renderGutterSign(
        entry: Wire.GutterEntry, windowId: UInt16, atlasRow: UInt16, yPos: Float, textYOffset: Float, xOffset: Float,
        cellW: Float, cellH: Float, scale: Float,
        frameState: FrameState,
        clipTop: Float, clipBottom: Float,
        atlas: LineTextureAtlas,
        windowRenderer: WindowContentRenderer,
        bgQuads: inout [QuadGPU],
        lineInstances: inout [LineGPU]
    ) {
        switch entry.signType {
        case .gitAdded:
            let gitBarWidth = round(3.0 * scale)
            appendClippedGutterQuad(x: xOffset, y: yPos, width: gitBarWidth, height: cellH * scale, color: gutterSignColor(entry.signType, frameState: frameState), alpha: 1.0, clipTop: clipTop, clipBottom: clipBottom, quads: &bgQuads)

        case .gitModified:
            let gitBarWidth = round(3.0 * scale)
            appendClippedGutterQuad(x: xOffset, y: yPos, width: gitBarWidth, height: cellH * scale, color: gutterSignColor(entry.signType, frameState: frameState), alpha: 1.0, clipTop: clipTop, clipBottom: clipBottom, quads: &bgQuads)

        case .gitDeleted:
            let barHeight = round(2.0 * scale)
            appendClippedGutterQuad(x: xOffset, y: yPos + cellH * scale - barHeight, width: cellW * 2 * scale, height: barHeight, color: gutterSignColor(entry.signType, frameState: frameState), alpha: 1.0, clipTop: clipTop, clipBottom: clipBottom, quads: &bgQuads)

        case .gitRemoved:
            let (text, fg) = gutterTextSignAndColor(entry.signType, frameState: frameState)
            let cacheKey = AtlasKey.diagnosticSign(windowId: windowId, row: atlasRow)
            let contentHash = gutterContentHash(text: text, fg: fg)
            if let entry = windowRenderer.renderSimpleText(text, fg: fg, bold: true,
                                                 key: cacheKey, contentHash: contentHash, atlas: atlas, metrics: &frameMetrics) {
                let (uvOrigin, uvSize) = atlas.uvForSlot(entry.slotIndex, pixelWidth: entry.pixelWidth)
                appendClippedGutterLine(x: xOffset, y: yPos + textYOffset, width: Float(entry.pixelWidth), height: Float(entry.pixelHeight), uvOrigin: uvOrigin, uvSize: uvSize, clipTop: clipTop, clipBottom: clipBottom, lineInstances: &lineInstances)
            }

        case .annotation:
            // Render annotation icon text with the annotation's custom fg color.
            let text = entry.signText.isEmpty ? "●" : entry.signText
            let fg = entry.signFg
            let cacheKey = AtlasKey.annotationIcon(windowId: windowId, row: atlasRow)
            let contentHash = gutterContentHash(text: text, fg: fg)
            if let atlasEntry = windowRenderer.renderSimpleText(text, fg: fg, bold: false,
                                                      key: cacheKey, contentHash: contentHash, atlas: atlas, metrics: &frameMetrics) {
                let (uvOrigin, uvSize) = atlas.uvForSlot(atlasEntry.slotIndex, pixelWidth: atlasEntry.pixelWidth)
                appendClippedGutterLine(x: xOffset, y: yPos + textYOffset, width: Float(atlasEntry.pixelWidth), height: Float(atlasEntry.pixelHeight), uvOrigin: uvOrigin, uvSize: uvSize, clipTop: clipTop, clipBottom: clipBottom, lineInstances: &lineInstances)
            }

        case .none:
            break
        }
    }

    /// Draws a subtle range highlight while hovering an unfolded fold chevron.
    /// With a fold in motion it ends where the row after the range draws, so it never tints rows that slide below the fold.
    private func appendFoldRangeHighlight(
        entry: Wire.GutterEntry, rowIndex: Int, store: ResidentRowStore, hiddenRows: HiddenRowRanges, yPos: Float,
        presentationRow: Int, rowOrigin: Float, foldMotion: FoldMotionFrame?,
        gutter: Wire.WindowGutter, xOffset: Float,
        signColWidth: Int,
        cellW: Float, cellH: Float, scale: Float,
        frameState: FrameState,
        gutterPaddingPx: Float,
        viewportWidthPx: Float,
        gutterHoverWindowId: UInt16?,
        gutterHoverRowIndex: Int?,
        clipTop: Float, clipBottom: Float,
        bgQuads: inout [QuadGPU],
    ) {
        guard gutterHoverWindowId == gutter.windowId else { return }
        guard gutterHoverRowIndex == rowIndex else { return }
        guard entry.displayType == .foldOpen else { return }
        guard let foldEndLine = entry.foldEndLine, foldEndLine > entry.bufLine else { return }

        let rowsInRange = Self.foldRangeRowCount(
            headerLine: entry.bufLine, foldEndLine: foldEndLine, headerIndex: rowIndex, store: store, hiddenRows: hiddenRows
        )
        guard rowsInRange > 0 else { return }

        let gutterWidth = Float(gutter.lineNumberWidth) + Float(signColWidth)
        let contentX = xOffset + gutterWidth * cellW * scale + gutterPaddingPx
        let windowRightX = (Float(gutter.contentCol) + Float(gutter.contentWidth)) * cellW * scale
        let width = max(0, min(windowRightX, viewportWidthPx) - contentX)
        guard width > 0 else { return }

        let bottom = Self.foldRangeBottomPx(
            headerRow: presentationRow, rowsInRange: rowsInRange, originPx: rowOrigin, cellHeight: cellH, scale: scale, motion: foldMotion
        )
        appendClippedGutterQuad(x: contentX, y: yPos, width: width, height: bottom - yPos, color: colorFromU24(frameState.gutterColors.foldFg, default: SIMD3<Float>(0.33, 0.33, 0.33)), alpha: 0.10, clipTop: clipTop, clipBottom: clipBottom, quads: &bgQuads)
    }

    /// Offset of the row the cursor diagnostic follows: the last row of the cursor line, or of the fold header that hides it.
    ///
    /// A hidden cursor line first resolves to its header's line, so the header's wrap continuations count as that line. A resident store holds the hidden line's own row, so its caller passes the line `GUIWindowContent.shownSourceLine(_:)` resolves to.
    package nonisolated static func cursorDiagnosticRowOffset(in rows: [GUIVisualRow], cursorLine: UInt32) -> Int? {
        guard let line = rows.first(where: { $0.showsSource(line: cursorLine) })?.bufLine else { return nil }
        return rows.lastIndex { $0.showsSourceText && $0.bufLine == line }
    }

    /// Where an open fold's range highlight ends: the top of the first row after its `rowsInRange` rows, as this frame draws it. For the fold in motion that is the gap's bottom edge.
    package nonisolated static func foldRangeBottomPx(
        headerRow: Int, rowsInRange: Int, originPx: Float, cellHeight: Float, scale: Float, motion: FoldMotionFrame?
    ) -> Float {
        viewportLocalRowY(localRow: headerRow + rowsInRange, origin: originPx, cellHeight: cellHeight, scale: scale, motion: motion)
    }

    /// Rows an open fold's range highlight covers, from its header at store index `headerIndex` through the last row of `foldEndLine`.
    ///
    /// A resident store counts visible rows, so a nested closed fold, a wrap continuation or a virtual row inside the range is measured as drawn. A windowed store counts lines.
    package nonisolated static func foldRangeRowCount(
        headerLine: UInt32, foldEndLine: UInt32, headerIndex: Int, store: ResidentRowStore, hiddenRows: HiddenRowRanges
    ) -> Int {
        guard store.mode.isResident else { return Int(foldEndLine) - Int(headerLine) + 1 }
        let endIndex = store.lowerBound(bufferLine: UInt32(clamping: Int(foldEndLine) + 1))
        guard let headerRank = hiddenRows.visibleRank(ofStoreIndex: headerIndex),
              let endRank = hiddenRows.visibleRank(ofStoreIndex: hiddenRows.firstVisibleStoreIndex(atOrAfter: endIndex)) else { return 0 }
        return endRank - headerRank
    }

    /// The gutter cell, counted from the gutter's left edge, that holds the fold mark: the last of the three
    /// sign-and-fold cells after the line numbers, so the mark sits clear of the digits and of the sign.
    package static func foldColumnOffset(_ gutter: Wire.WindowGutter) -> Int {
        Int(gutter.lineNumberWidth) + max(Int(gutter.signColWidth) - 1, 0)
    }

    /// The fold triangle's long side as a fraction of the row height.
    package nonisolated static let foldTriangleHeightRatio: Float = 0.36
    /// The fold triangle's short side over its long side; matches `foldTriangleAspect` in the shader.
    package nonisolated static let foldTriangleAspect: Float = 0.75
    /// Transparent margin around the fold mark in its quad, in points; matches `foldTriangleInset` in the shader.
    package nonisolated static let foldTriangleInsetPt: Float = 1.0
    /// Distance from the fold mark's turning point to its farthest corner over its long side; matches `foldMarkReach`
    /// in the shader. With the turning point 0.1 of the short side behind ▸'s box centre, the base corners are farthest.
    nonisolated static let foldMarkReach: Float = ((0.4 * foldTriangleAspect) * (0.4 * foldTriangleAspect) + 0.25).squareRoot()
    /// The fold capsule's height as a fraction of the row height.
    static let foldCapsuleHeightRatio: Float = 0.62

    /// Renders the fold mark for one gutter row: ▸ on a closed fold, and ▾ on an open fold while the pointer
    /// is in the gutter or the row is the cursor's line.
    /// A fold in motion passes `markTurn`, and its header's one triangle turns from ▸ to ▾ by that share of a quarter turn;
    /// where an open fold would show no ▾, the triangle fades out as it turns.
    private func renderGutterFoldIndicator(
        entry: Wire.GutterEntry, yPos: Float, foldX: Float,
        cellW: Float, cellH: Float, scale: Float,
        frameState: FrameState,
        isMouseInGutter: Bool,
        gutterHoverWindowId: UInt16?,
        gutter: Wire.WindowGutter,
        markTurn: Float? = nil,
        clipTop: Float, clipBottom: Float,
        bgQuads: inout [QuadGPU],
    ) {
        let hovered = isMouseInGutter && gutterHoverWindowId == gutter.windowId
        let showsOpenMark = hovered || entry.bufLine == gutter.cursorLine
        let turn: Float
        let alpha: Float
        if let markTurn {
            turn = markTurn
            alpha = showsOpenMark ? 1 : 1 - markTurn
        } else {
            switch entry.displayType {
            case .foldStart:
                turn = 0
            case .foldOpen:
                guard showsOpenMark else { return }
                turn = 1
            case .normal, .foldContinuation, .wrapContinuation, .blank:
                return
            }
            alpha = 1
        }
        guard alpha > 0 else { return }
        let quad = Self.foldMarkQuad(
            turn: turn, cellX: foldX, rowY: yPos, cellW: cellW, rowH: cellH,
            textH: cellH / max(frameState.lineSpacing, 1), scale: scale
        )
        guard let clipped = Self.clipVerticalQuad(y: quad.origin.y, height: quad.side, top: clipTop, bottom: clipBottom) else { return }
        var mark = QuadGPU()
        mark.position = SIMD2<Float>(quad.origin.x, clipped.y)
        mark.size = SIMD2<Float>(quad.side, clipped.height)
        mark.color = colorFromU24(frameState.gutterColors.foldFg, default: SIMD3<Float>(0.33, 0.33, 0.33))
        mark.alpha = alpha
        mark.paint = QuadPaint.foldMark.rawValue
        mark.paintOffset = SIMD2<Float>(FoldMotionFrame.markAngle(turn: turn), clipped.y - quad.origin.y)
        bgQuads.append(mark)
    }

    /// The square quad, in pixels, that holds the fold mark `turn` of a quarter turn from ▸ (0) to ▾ (1), centred on the
    /// point the triangle turns about. The triangle is 0.36 of a text line tall and never leaves its cell's width.
    ///
    /// A resting ▸ and ▾ each centre their box in the cell, nudge it 0.1 of the short side toward the point, because a
    /// triangle's mass sits toward its base, and snap it to the pixel grid. The turning point of each is 0.1 of the short
    /// side behind its box centre; turning ▸ a quarter turn about its point gives ▾ about the same point, up to snapping,
    /// so the point slides from one to the other with the turn and both ends land exactly on the resting marks.
    package nonisolated static func foldMarkQuad(
        turn: Float, cellX: Float, rowY: Float, cellW: Float, rowH: Float, textH: Float, scale: Float
    ) -> (origin: SIMD2<Float>, side: Float) {
        let inset = foldTriangleInsetPt
        // Line spacing adds air around a row, not size to its glyphs, and a triangle never leaves its cell.
        let long = min(textH * foldTriangleHeightRatio, cellW - 2 * inset)
        let short = long * foldTriangleAspect
        let longBox = (long + 2 * inset) * scale, shortBox = (short + 2 * inset) * scale
        let nudge = short * 0.1 * scale
        let closedX = snapToPixel(cellX + (cellW * scale - shortBox) / 2 + nudge)
        let closedY = snapToPixel(rowY + (rowH * scale - longBox) / 2)
        let openX = snapToPixel(cellX + (cellW * scale - longBox) / 2)
        let openY = snapToPixel(rowY + (rowH * scale - shortBox) / 2 + nudge)
        let closedPivot = SIMD2<Float>(closedX + (inset + 0.4 * short) * scale, closedY + (inset + 0.5 * long) * scale)
        let openPivot = SIMD2<Float>(openX + (inset + 0.5 * long) * scale, openY + (inset + 0.4 * short) * scale)
        let pivot = closedPivot + (openPivot - closedPivot) * turn
        let side = 2 * (long * foldMarkReach + inset) * scale
        return (pivot - SIMD2<Float>(repeating: side / 2), side)
    }

    /// For a resident cursor in a window whose fold moves: pixels from the cursor's motion-free row to its committed place, from its committed place to where its row draws now, and from its row's top to the open part's bottom when its row is a fold row.
    static func cursorFoldShift(
        preparedSurfaces: [PreparedPresentedSurface], motion: FoldMotionFrame, pitchPx: Float
    ) -> (toCommitted: Float, drawn: Float, gapBelowRowPx: Float?)? {
        guard let prepared = preparedSurfaces.first(where: { $0.windowId == motion.windowId }),
              let semantics = prepared.surface.residentSemantics,
              let rank = motion.content.hiddenRows.visibleRank(ofStoreIndex: Int(semantics.cursor.row)) else { return nil }
        let row = rank - prepared.slice.originRank
        guard let committed = motion.committedShiftPx(row: row, pitchPx: pitchPx) else { return nil }
        let shift = motion.shiftPx(row: row, pitchPx: pitchPx)
        return (shift + committed, -committed, motion.gapBottomBelowRowTopPx(row: row, pitchPx: pitchPx))
    }

    /// The surface to draw for `surface`: its committed content, or while its fold moves, the content that shows the fold's rows.
    nonisolated static func presentedSurface(_ surface: PresentedWindowSurface, foldMotion: FoldMotionFrame?) -> PresentedWindowSurface {
        guard let foldMotion, foldMotion.windowId == surface.windowId else { return surface }
        return PresentedWindowSurface(
            content: foldMotion.content, residentSemantics: surface.residentSemantics, gutter: surface.gutter,
            paneGeometry: surface.paneGeometry, indentGuides: surface.indentGuides, authorship: surface.authorship
        )
    }

    /// The capsule span of a closed fold's header: the tinted span that holds the row's last `⋯`. The BEAM ends a window fold's
    /// row with the capsule or with the fold's closing word after it, and a decoration fold's with its count; neither holds an ellipsis, so a `⋯` in the line's own
    /// text comes first (`FoldSummary.capsule_column/1`).
    package nonisolated static func foldCapsuleSpan(of row: GUIVisualRow) -> GUIHighlightSpan? {
        guard row.rowType == .foldStart, let ellipsis = row.text.range(of: "⋯", options: .backwards) else { return nil }
        let utf16 = row.text.utf16.distance(from: row.text.utf16.startIndex, to: ellipsis.lowerBound)
        let column = GUIDisplayColumnMap(row.text).displayColumn(atUTF16Offset: utf16)
        return row.spans.last { $0.bg != 0 && Int($0.startCol) <= column && column < Int($0.endCol) }
    }

    /// The parts of a closed fold's tail after its capsule: the closing word's cells when a window fold has one, and the count's span
    /// on a decoration fold's row. The count is the last span when its text is a count ("6 lines"); every other span after the capsule
    /// is the closer's.
    package nonisolated static func foldTailParts(of row: GUIVisualRow, after capsule: GUIHighlightSpan) -> (closer: Range<Int>?, count: Range<Int>?) {
        var after = row.spans.filter { $0.startCol >= capsule.endCol && $0.endCol > $0.startCol }
        var count: Range<Int>?
        if let last = after.last, isFoldCount(columnText(row.text, Int(last.startCol)..<Int(last.endCol))) {
            count = Int(last.startCol)..<Int(last.endCol)
            after.removeLast()
        }
        let closer = after.first.flatMap { first in after.last.map { Int(first.startCol)..<Int($0.endCol) } }
        return (closer, count)
    }

    /// Whether `text` is a fold's count: digits, a space, then "line" or "lines".
    nonisolated static func isFoldCount(_ text: String) -> Bool {
        let parts = text.split(separator: " ")
        return parts.count == 2 && !parts[0].isEmpty && parts[0].allSatisfy { $0.isASCII && $0.isNumber }
            && (parts[1] == "line" || parts[1] == "lines")
    }

    /// The text of a row between two display columns.
    nonisolated static func columnText(_ text: String, _ columns: Range<Int>) -> String {
        let map = GUIDisplayColumnMap(text)
        let utf16 = Array(text.utf16)
        let range = map.utf16Offset(at: columns.lowerBound)..<map.utf16Offset(at: columns.upperBound)
        return String(decoding: utf16[range], as: UTF16.self).trimmingCharacters(in: .whitespaces)
    }

    /// Draws a closed fold's capsule: a pill 0.62 of a text line tall, centred on the row, as wide as its span's cells.
    /// A capsule cut by the pane edge draws as a flat tint, because the pill's shape needs its whole quad.
    /// A fold in motion fades the capsule by `opacity` and shrinks it about its centre by `scale`.
    /// A capsule under `hoverPoint`, in pixels, takes `hoverColor`. Returns the drawn quad in pixels, or nil when none of it shows.
    @discardableResult
    func appendFoldCapsule(
        left: Float, right: Float, rowY: Float, rowHeight: Float, textHeight: Float,
        clipLeft: Float, clipRight: Float, clipTop: Float, clipBottom: Float,
        color: SIMD3<Float>, hoverPoint: CGPoint? = nil, hoverColor: SIMD3<Float>? = nil,
        opacity: Float = 1, scale: Float = 1, quads: inout [QuadGPU]
    ) -> CGRect? {
        guard opacity > 0, let capsule = Self.foldCapsuleRect(
            left: left, right: right, rowY: rowY, rowHeight: rowHeight, textHeight: textHeight, sizeRatio: scale,
            clipLeft: clipLeft, clipRight: clipRight, clipTop: clipTop, clipBottom: clipBottom
        ) else { return nil }
        var quad = QuadGPU()
        quad.position = SIMD2<Float>(Float(capsule.rect.minX), Float(capsule.rect.minY))
        quad.size = SIMD2<Float>(Float(capsule.rect.width), Float(capsule.rect.height))
        let hovered = hoverPoint.map { capsule.rect.contains($0) } ?? false
        quad.color = hovered ? hoverColor ?? color : color
        quad.alpha = opacity
        quad.paint = (capsule.whole ? QuadPaint.capsule : .solid).rawValue
        quads.append(quad)
        return capsule.rect
    }

    /// The farthest a moving fold's tail slides left, in columns: the unpainted cell before the capsule, its three cells and the
    /// unpainted cell after it (`MingaEditor.RenderModel.Window.FoldSummary`).
    nonisolated static let foldTailReachCols = 5

    /// The BEAM tints a capsule with muted text mixed over the editor background at this share (`Theme.fold_summary_colors/1`).
    nonisolated static let foldCapsuleRestMix: Float = 0.30
    /// A hovered capsule mixes the same muted text over the background at this share, the step the approved mock-up takes.
    nonisolated static let foldCapsuleHoverMix: Float = 0.48

    /// A hovered capsule's fill: the capsule's own tint carried further from the editor background, which is muted text
    /// over `surface` at `foldCapsuleHoverMix` instead of `foldCapsuleRestMix`. It needs only the two colours every frame
    /// has, so no theme slot or wire field is added for it.
    package nonisolated static func foldCapsuleHoverFill(_ fill: SIMD3<Float>, surface: SIMD3<Float>) -> SIMD3<Float> {
        let mixed = surface + (fill - surface) * (foldCapsuleHoverMix / foldCapsuleRestMix)
        return mixed.clamped(lowerBound: SIMD3<Float>(repeating: 0), upperBound: SIMD3<Float>(repeating: 1))
    }

    /// Where a moving fold's capsule and the closer and count after it draw, in cells from the row's first column, when the
    /// capsule and the unpainted cell on each side of it keep `widthFactor` of their width (1 closed, 0 open).
    ///
    /// The capsule's box starts after the line's text and its left margin and is `widthFactor` of its cells wide. The tail
    /// (the closer, or the count when there is none) moves left by the width the margins and the capsule gave up, so at 0
    /// it meets the line's text. A decoration fold's row starts with its capsule and has no left margin. Nothing here moves
    /// a hit column: the row's text and cells stay as the BEAM sent them.
    package nonisolated static func foldTailMotion(
        of row: GUIVisualRow, capsule: GUIHighlightSpan, widthFactor: Float
    ) -> (capsuleLeft: Float, capsuleWidth: Float, tailStart: Int, tailShift: Float) {
        let parts = foldTailParts(of: row, after: capsule)
        let start = Int(capsule.startCol), end = Int(capsule.endCol)
        let tailStart = parts.closer?.lowerBound ?? parts.count?.lowerBound ?? end
        let leftMargin = min(start, 1)
        let lineEnd = start - leftMargin
        return (
            capsuleLeft: Float(lineEnd) + Float(leftMargin) * widthFactor,
            capsuleWidth: Float(end - start) * widthFactor,
            tailStart: tailStart,
            tailShift: Float(tailStart - lineEnd) * (1 - widthFactor)
        )
    }

    /// Part of a line texture, `sourceLeft` to `sourceRight` pixels from its left edge, drawn `scale` times its size about
    /// `centerX` and the line's vertical middle, where the unscaled line's top is `y`; cut to the edges and drawn at `alpha`.
    /// Nil when nothing of it is inside them.
    static func scaledLineInstance(
        entry: AtlasEntry, atlas: LineTextureAtlas, sourceLeft: Float, sourceRight: Float,
        centerX: Float, y: Float, scale: Float, left: Float, right: Float, top: Float, bottom: Float, alpha: Float
    ) -> LineGPU? {
        let width = Float(entry.pixelWidth), height = Float(entry.pixelHeight)
        let origin = centerX - (sourceLeft + sourceRight) / 2
        // Full size is the unscaled blit, so the motion's first and last frames match the resting row pixel for pixel.
        if scale == 1 {
            return clippedLineInstance(
                entry: entry, atlas: atlas, x: origin, y: y,
                left: max(left, origin + sourceLeft), right: min(right, origin + sourceRight), top: top, bottom: bottom, alpha: alpha
            )
        }
        let sourceStart = max(sourceLeft, 0), sourceEnd = min(sourceRight, width)
        guard scale > 0, alpha > 0, sourceEnd > sourceStart else { return nil }
        let x0 = centerX + (sourceStart - (sourceLeft + sourceRight) / 2) * scale
        let x1 = centerX + (sourceEnd - (sourceLeft + sourceRight) / 2) * scale
        let y0 = y + height * (1 - scale) / 2, y1 = y0 + height * scale
        let clipX0 = max(x0, left), clipX1 = min(x1, right), clipY0 = max(y0, top), clipY1 = min(y1, bottom)
        guard clipX1 > clipX0, clipY1 > clipY0 else { return nil }
        let (uvOrigin, uvSize) = atlas.uvForSlot(entry.slotIndex, pixelWidth: entry.pixelWidth)
        let u0 = sourceStart + (clipX0 - x0) / scale, u1 = sourceStart + (clipX1 - x0) / scale
        let v0 = (clipY0 - y0) / scale, v1 = (clipY1 - y0) / scale
        var line = LineGPU()
        line.position = SIMD2<Float>(clipX0, clipY0)
        line.size = SIMD2<Float>(clipX1 - clipX0, clipY1 - clipY0)
        line.uvOrigin = SIMD2<Float>(uvOrigin.x + uvSize.x * u0 / width, uvOrigin.y + uvSize.y * v0 / height)
        line.uvSize = SIMD2<Float>(uvSize.x * (u1 - u0) / width, uvSize.y * (v1 - v0) / height)
        line.alpha = alpha
        return line
    }

    /// The capsule's quad in pixels for a span from `left` to `right`, shrunk about its centre by `sizeRatio` and clipped, and whether the clip left it whole; nil when none of it shows.
    static func foldCapsuleRect(
        left: Float, right: Float, rowY: Float, rowHeight: Float, textHeight: Float, sizeRatio: Float,
        clipLeft: Float, clipRight: Float, clipTop: Float, clipBottom: Float, heightRatio: Float = foldCapsuleHeightRatio
    ) -> (rect: CGRect, whole: Bool)? {
        guard sizeRatio > 0 else { return nil }
        let width = (right - left) * sizeRatio
        let height = snapToPixel(textHeight * heightRatio * sizeRatio)
        let x = left + (right - left - width) / 2
        let y = snapToPixel(rowY + (rowHeight - height) / 2)
        guard let vertical = clipVerticalQuad(y: y, height: height, top: clipTop, bottom: clipBottom),
              let horizontal = clipHorizontalRect(x: x, width: width, left: clipLeft, right: clipRight) else { return nil }
        // Float rounding in the clip can shave a hair off an unclipped width, which still counts as whole.
        let whole = vertical.height == height && abs(horizontal.width - width) < 0.01
        let rect = CGRect(x: CGFloat(horizontal.x), y: CGFloat(vertical.y),
                          width: CGFloat(horizontal.width), height: CGFloat(vertical.height))
        return (rect, whole)
    }

    /// A closed fold's summary where the committed frame places `row` at `rowY`: its full-size capsule and count, or nil when `row` has no capsule or it is outside the clip.
    static func committedFoldSummary(
        row: GUIVisualRow, rowOriginX: Float, rowY: Float, rowHeight: Float, textHeight: Float, cellWidth: Float,
        clipLeft: Float, clipRight: Float, clipTop: Float, clipBottom: Float, scale: Float
    ) -> PresentedEditorGeometry.FoldSummary? {
        guard let span = foldCapsuleSpan(of: row), span.endCol > span.startCol,
              let capsule = foldCapsuleRect(
                  left: rowOriginX + Float(span.startCol) * cellWidth, right: rowOriginX + Float(span.endCol) * cellWidth,
                  rowY: rowY, rowHeight: rowHeight, textHeight: textHeight, sizeRatio: 1,
                  clipLeft: clipLeft, clipRight: clipRight, clipTop: clipTop, clipBottom: clipBottom
              ) else { return nil }
        return foldSummary(
            capsule: capsule.rect, row: row, rowOriginX: rowOriginX, rowY: rowY, rowHeight: rowHeight,
            cellWidth: cellWidth, clipLeft: clipLeft, clipRight: clipRight, clipTop: clipTop, clipBottom: clipBottom, scale: scale
        )
    }

    /// A capsule's pixel quad and the closer and hidden-line count after it, in view points: each is its cells over the row, clipped to
    /// the pane (`foldTailParts`). A window fold's header has its closer or nothing after the capsule; only a decoration fold, whose
    /// row starts with its capsule, has a count.
    nonisolated static func foldSummary(
        capsule: CGRect, row: GUIVisualRow, rowOriginX: Float, rowY: Float, rowHeight: Float,
        cellWidth: Float, clipLeft: Float, clipRight: Float, clipTop: Float, clipBottom: Float, scale: Float
    ) -> PresentedEditorGeometry.FoldSummary? {
        guard let capsuleSpan = foldCapsuleSpan(of: row),
              let vertical = clipVerticalQuad(y: rowY, height: rowHeight, top: clipTop, bottom: clipBottom) else { return nil }
        let points = CGFloat(scale)
        let tail = foldTailParts(of: row, after: capsuleSpan)
        func rect(_ columns: Range<Int>?) -> CGRect? {
            guard let columns, let horizontal = clipHorizontalRect(
                x: rowOriginX + Float(columns.lowerBound) * cellWidth,
                width: Float(columns.count) * cellWidth, left: clipLeft, right: clipRight
            ) else { return nil }
            return CGRect(x: CGFloat(horizontal.x) / points, y: CGFloat(vertical.y) / points,
                          width: CGFloat(horizontal.width) / points, height: CGFloat(vertical.height) / points)
        }
        let closer = rect(tail.closer), count = rect(tail.count)
        return PresentedEditorGeometry.FoldSummary(
            capsule: CGRect(x: capsule.minX / points, y: capsule.minY / points,
                            width: capsule.width / points, height: capsule.height / points),
            decoration: capsuleSpan.startCol == 0,
            closer: closer,
            count: count,
            rowText: row.text,
            capsuleColumns: Int(capsuleSpan.startCol)..<Int(capsuleSpan.endCol),
            closerColumns: closer == nil ? nil : tail.closer,
            countColumns: count == nil ? nil : tail.count
        )
    }

    /// One line texture placed with its top-left at (`x`, `y`), cut to the given edges and drawn at `alpha`, or nil when nothing of it is inside them.
    static func clippedLineInstance(
        entry: AtlasEntry, atlas: LineTextureAtlas, x: Float, y: Float,
        left: Float, right: Float, top: Float, bottom: Float, alpha: Float = 1
    ) -> LineGPU? {
        let (uvOrigin, uvSize) = atlas.uvForSlot(entry.slotIndex, pixelWidth: entry.pixelWidth)
        let width = Float(entry.pixelWidth), height = Float(entry.pixelHeight)
        let clippedLeftPx = max(left - x, 0)
        let lineX = max(x, left)
        let visibleWidth = min(width - clippedLeftPx, right - lineX)
        let clippedTopPx = max(top - y, 0)
        let lineY = max(y, top)
        let visibleHeight = min(height - clippedTopPx, bottom - lineY)
        guard visibleWidth > 0, visibleHeight > 0, alpha > 0 else { return nil }
        var line = LineGPU()
        line.position = SIMD2<Float>(lineX, lineY)
        line.size = SIMD2<Float>(visibleWidth, visibleHeight)
        line.uvOrigin = SIMD2<Float>(uvOrigin.x + uvSize.x * clippedLeftPx / width, uvOrigin.y + uvSize.y * clippedTopPx / height)
        line.uvSize = SIMD2<Float>(uvSize.x * visibleWidth / width, uvSize.y * visibleHeight / height)
        line.alpha = alpha
        return line
    }

    func indentGuideQuadCounts(
        frameState: FrameState,
        metadata: EditorSnapshotMetadata = .empty,
        preparedSurfaces: [PreparedPresentedSurface],
        cellW: Float, displayCellH: Float, scale: Float,
        gutterLeftMarginPx: Float, gutterPaddingPx: Float,
        viewportSize: CGSize, scrollTargetWindowId: UInt16?,
        smoothScrollOffsetPx: SIMD2<Float>, foldMotion: FoldMotionFrame?
    ) -> [Int] {
        var counts: [Int] = []
        for preparedSurface in preparedSurfaces {
            let surface = preparedSurface.surface
            guard let guideData = preparedSurface.presentedIndentGuides else { continue }
            let gutter = surface.renderGutter
            let paneGeometry = surface.paneGeometry
            let contentLeft = Float(paneGeometry.textRect.col) * cellW * scale
                + gutterLeftMarginPx + gutterPaddingPx
            let bounds = Self.windowHorizontalBounds(
                geometry: paneGeometry, gutter: gutter, frameCols: frameState.cols,
                cellW: cellW, scale: scale, viewportWidth: Float(viewportSize.width)
            )
            let contentRight = bounds.x + bounds.width
            let lineCellH = displayCellH * scale
            let scroll = Self.presentationScrollOffset(
                scrollLeft: surface.content.scrollLeft,
                scrollOffsetPx: Self.smoothScrollOffset(
                    for: surface.windowId, targetWindowId: scrollTargetWindowId,
                    scrollOffsetPx: smoothScrollOffsetPx
                )
            )
            let boundsPt = CoreTextMetalRenderer.paneContentBoundsPt(
                surface: surface,
                frameCols: frameState.cols,
                frameRows: frameState.rows,
                metadata: metadata,
                cellW: cellW,
                displayCellH: displayCellH,
                viewportSizePx: viewportSize,
                scale: scale
            )
            let top = Float(boundsPt.contentFrame.minY) * scale
            let height = Float(max(Int(paneGeometry.textRect.height), 0)) * lineCellH
            let bottom = min(top + height, min(Float(boundsPt.contentFrame.maxY) * scale, Float(viewportSize.height)))
            let tabWidth = max(UInt16(guideData.tabWidth), 1)
            var count = 0
            if guideData.rows == nil {
                let baseY = top - scroll.y
                for col in guideData.guideCols {
                    let x = contentLeft - scroll.x + Float(col) * cellW * scale
                    if Self.clipVerticalQuad(y: baseY, height: height, top: top, bottom: bottom) != nil,
                       Self.clipHorizontalRect(x: x, width: scale, left: contentLeft,
                                               right: contentRight) != nil { count += 1 }
                }
            } else if let guideRows = guideData.rows {
                let motion = foldMotion?.windowId == surface.windowId ? foldMotion : nil
                for guideRow in guideRows {
                    let y = Self.viewportLocalRowY(
                        localRow: guideRow.presentationRow, origin: top - scroll.y, cellHeight: displayCellH, scale: scale, motion: motion
                    )
                    let rowBottom = motion?.clipBottomPx(
                        row: guideRow.presentationRow, originPx: top - scroll.y, pitchPx: lineCellH, paneBottom: bottom
                    ) ?? bottom
                    for col in guideData.guideCols where col / tabWidth < guideRow.level {
                        let x = contentLeft - scroll.x + Float(col) * cellW * scale
                        if Self.clipVerticalQuad(y: y, height: lineCellH, top: top, bottom: rowBottom) != nil,
                           Self.clipHorizontalRect(x: x, width: scale, left: contentLeft,
                                                   right: contentRight) != nil { count += 1 }
                    }
                }
            }
            if count > 0 { counts.append(count) }
        }
        return counts
    }

    /// Draws the scrollbar overview's marks. They are not part of the frame's preallocated quad buffer, so they go
    /// through inline vertex bytes, as many instances per draw as Metal's 4 KB inline limit holds.

    private func renderGutterLineNumber(
        paint: (text: String, fg: UInt32, bold: Bool), gutter: Wire.WindowGutter,
        atlasRow: UInt16, yPos: Float, xOffset: Float,
        cellW: Float, scale: Float,
        clipTop: Float, clipBottom: Float,
        atlas: LineTextureAtlas,
        windowRenderer: WindowContentRenderer,
        lineInstances: inout [LineGPU],
    ) {
        let (numberStr, fg, bold) = paint
        let lnWidth = Int(gutter.lineNumberWidth)

        // Right-align the number within the line number column space.
        let padCols = max(lnWidth - numberStr.count - 1, 0)

        let cacheKey = AtlasKey.gutterLineNumber(windowId: gutter.windowId, row: atlasRow)
        let contentHash = gutterContentHash(text: numberStr, fg: fg, bold: bold)
        if let entry = windowRenderer.renderSimpleText(numberStr, fg: fg, bold: bold,
                                             key: cacheKey, contentHash: contentHash, atlas: atlas, metrics: &frameMetrics) {
            let (uvOrigin, uvSize) = atlas.uvForSlot(entry.slotIndex, pixelWidth: entry.pixelWidth)
            let xPos = xOffset + Float(padCols) * cellW * scale
            appendClippedGutterLine(x: xPos, y: yPos, width: Float(entry.pixelWidth), height: Float(entry.pixelHeight), uvOrigin: uvOrigin, uvSize: uvSize, clipTop: clipTop, clipBottom: clipBottom, lineInstances: &lineInstances)
        }
    }

    /// Resolves number-column paint without manufacturing a source gutter entry for a virtual row.
    package nonisolated static func gutterNumberPaint(
        row: GUIVisualRow, entry: Wire.GutterEntry?, gutter: Wire.WindowGutter,
        shownCursorLine: UInt32, colors: GutterThemeColors
    ) -> (text: String, fg: UInt32, bold: Bool)? {
        guard gutter.lineNumberStyle != .none, gutter.lineNumberWidth > 0 else { return nil }
        let mark = gutter.reviewMarks[row.rowId]
        if mark == .removed && row.rowType == .virtualLine {
            return ("−", colors.gitDeletedFg, false)
        }
        guard let entry, shouldRenderLineNumber(for: entry) else { return nil }
        // A cursor line hidden in a closed fold makes its visible header the current line.
        let hidesCursor = row.rowType == .foldStart
            && (row.showsSource(line: gutter.cursorLine) || row.bufLine == shownCursorLine)
        let (text, isCurrent) = gutterNumberString(
            bufLine: entry.bufLine, cursorLine: hidesCursor ? entry.bufLine : gutter.cursorLine,
            style: gutter.lineNumberStyle
        )
        let fg = mark == .added && row.sourceLineCount > 0
            ? colors.gitAddedFg : (isCurrent ? colors.currentFg : colors.fg)
        return (text, fg, isCurrent && gutter.lineNumberStyle != .relative)
    }

    /// Computes the display string and current-line flag for a gutter line number.
    private nonisolated static func gutterNumberString(
        bufLine: UInt32, cursorLine: UInt32, style: Wire.LineNumberStyle
    ) -> (String, Bool) {
        let isCursor = bufLine == cursorLine
        switch style {
        case .absolute:
            return (String(bufLine + 1), isCursor)
        case .relative:
            let rel = abs(Int64(bufLine) - Int64(cursorLine))
            return (String(rel), isCursor)
        case .hybrid:
            if isCursor {
                return (String(bufLine + 1), true)
            } else {
                let rel = abs(Int64(bufLine) - Int64(cursorLine))
                return (String(rel), false)
            }
        case .none:
            return ("", false)
        }
    }

    /// Returns the color for a Git gutter sign from the line buffer's theme colors.
    private func gutterSignColor(_ signType: Wire.GutterSignType, frameState: FrameState) -> SIMD3<Float> {
        switch signType {
        case .gitAdded: return colorFromU24(frameState.gutterColors.gitAddedFg, default: .zero)
        case .gitModified: return colorFromU24(frameState.gutterColors.gitModifiedFg, default: .zero)
        case .gitDeleted: return colorFromU24(frameState.gutterColors.gitDeletedFg, default: .zero)
        case .gitRemoved: return colorFromU24(frameState.gutterColors.gitDeletedFg, default: .zero)
        case .annotation: return .zero  // Annotation color is per-entry, not from theme
        case .none: return .zero
        }
    }

    /// Returns the sign character and fg color (as U24) for a text-rendered gutter sign.
    private func gutterTextSignAndColor(_ signType: Wire.GutterSignType, frameState: FrameState) -> (String, UInt32) {
        switch signType {
        case .gitRemoved: return ("-", frameState.gutterColors.gitDeletedFg)
        default: return ("", 0)
        }
    }

    /// Simple content hash for gutter entries.
    func gutterContentHash(text: String, fg: UInt32, bold: Bool = false) -> Int {
        var hasher = Hasher()
        hasher.combine(text)
        hasher.combine(fg)
        hasher.combine(bold)
        return hasher.finalize()
    }

    /// Invalidates one newly presented full-refresh value once, not on every local redraw of the same immutable content.
    @MainActor
    package static func invalidateFullRefreshWindows(
        in atlas: LineTextureAtlas,
        surfaces: [PresentedWindowSurface],
        lastIdentities: inout [UInt16: UUID]
    ) {
        for surface in surfaces where surface.content.fullRefresh {
            let identity = surface.content.renderIdentity
            guard lastIdentities[surface.windowId] != identity else { continue }
            atlas.invalidateWindow(surface.windowId)
            lastIdentities[surface.windowId] = identity
        }
    }

    package nonisolated static func atlasSlotDemand(
        frameState: FrameState,
        preparedSurfaces: [PreparedPresentedSurface]
    ) -> Int {
        let bufferRows = preparedSurfaces.reduce(0) { $0 + $1.slice.rows.count }

        let lineAnnotations = preparedSurfaces.reduce(0) { total, preparedSurface in
            if preparedSurface.surface.residentSemantics != nil {
                return total + preparedSurface.residentSemanticRows.reduce(0) {
                    $0 + $1.annotations.count
                }
            }
            let content = preparedSurface.surface.content
            let slice = preparedSurface.slice
            let fallback = max(slice.rows.count - slice.overscanBeforeRows, 0)
            let paneRows = Int(preparedSurface.surface.paneGeometry.textRect.height)
            let visibleRows = paneRows > 0 ? paneRows : fallback
            return total + content.lineAnnotations.filter {
                $0.kind != .gutterIcon && Int($0.row) < visibleRows
            }.count
        }

        let gutterTextures = preparedSurfaces.reduce(0) { total, preparedSurface in
            let surface = preparedSurface.surface
            return total + gutterTextureDemand(surface.renderGutter, authorship: surface.authorship, slice: preparedSurface.slice)
        }

        let demand = bufferRows + lineAnnotations + gutterTextures
        let slack = max(Int(frameState.rows), 32)
        return max(demand + slack, 1)
    }

    package nonisolated static func gutterTextureDemand(
        _ gutter: Wire.WindowGutter,
        authorship: MingaAuthorship?,
        slice: RendererRowSlice
    ) -> Int {
        // Six texture keys per pane: single/multiline head, body, last, kept, and shared.
        var demand = if authorship?.isEmpty == false { min(slice.rows.count, 6) } else { 0 }
        if gutter.isActive && gutter.cursorDiagnostic != nil && !slice.rows.isEmpty { demand += 1 }
        for (offset, row) in slice.rows.enumerated() {
            let rowIndex = slice.rowIndices[offset]
            if let entry = gutter.entries.entry(visualRow: row, rowIndex: rowIndex) {
                demand += lineNumberTextureDemand(gutter) + signTextureDemand(entry.signType)
            } else if gutter.reviewMarks[row.rowId] == .removed {
                demand += lineNumberTextureDemand(gutter)
            }
        }
        return demand
    }

    private nonisolated static func lineNumberTextureDemand(_ gutter: Wire.WindowGutter) -> Int {
        if gutter.lineNumberStyle != .none && gutter.lineNumberWidth > 0 {
            return 1
        }

        return 0
    }

    private nonisolated static func signTextureDemand(_ signType: Wire.GutterSignType) -> Int {
        switch signType {
        case .gitRemoved, .annotation:
            return 1
        case .gitAdded, .gitModified, .gitDeleted, .none:
            return 0
        }
    }

    private nonisolated static func shouldRenderLineNumber(for entry: Wire.GutterEntry) -> Bool {
        switch entry.displayType {
        case .wrapContinuation, .blank:
            return false
        case .normal, .foldStart, .foldContinuation, .foldOpen:
            return true
        }
    }

}
