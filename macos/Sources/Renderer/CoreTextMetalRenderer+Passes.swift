import MingaUI
import Dispatch
import Metal
import QuartzCore
import AppKit
import os.log
import os.signpost
import MingaProtocol
import MingaRustCore

struct PreparedResidentGuideRow {
    let presentationRow: Int
    let level: UInt16
}

struct PreparedIndentGuidePresentation {
    let windowId: UInt16
    let tabWidth: UInt8
    let activeGuideCol: UInt16
    let guideCols: [UInt16]
    /// `nil` preserves the legacy full-height guide form. Resident semantics always provides bounded rows.
    let rows: [PreparedResidentGuideRow]?
}

extension PreparedPresentedSurface {
    var presentedIndentGuides: PreparedIndentGuidePresentation? {
        if let semantics = surface.residentSemantics {
            guard !semantics.guideCols.isEmpty else { return nil }
            return PreparedIndentGuidePresentation(
                windowId: windowId,
                tabWidth: semantics.tabWidth,
                activeGuideCol: semantics.activeGuideCol,
                guideCols: semantics.guideCols,
                rows: residentSemanticRows.compactMap { row in
                    row.guideLevel.map {
                        PreparedResidentGuideRow(presentationRow: row.presentationRow, level: $0)
                    }
                }
            )
        }
        guard let guides = surface.indentGuides, !guides.guideCols.isEmpty else { return nil }
        return PreparedIndentGuidePresentation(
            windowId: windowId,
            tabWidth: guides.tabWidth,
            activeGuideCol: guides.activeGuideCol,
            guideCols: guides.guideCols,
            rows: guides.lineIndentLevels.isEmpty ? nil : guides.lineIndentLevels.enumerated().map {
                PreparedResidentGuideRow(presentationRow: $0.offset, level: UInt16($0.element))
            }
        )
    }
}

struct RenderSurfaceDrawContext {
    let wcr: WindowContentRenderer
    let preparedSurface: PreparedPresentedSurface
    let renderingPrompt: Bool
    let transform: AgentPromptPresentationTransform?
    let content: CommittedWindow
    let panningCaret: GUIAccessibilityCursor?
    let gutter: CommittedGutter
    let windowRowOffset: Float
    let scrollableWindowRowOffset: Float
    let scrollableWindowColOffset: Float
    let presentationScrollOffsetPx: SIMD2<Float>
    let motion: FoldMotionFrame?
    let rowPitchPx: Float
    let contentColOffset: Float
    let contentRightPx: Float
    let contentTopPx: Float
    let contentBottomPx: Float
    let visibleSlice: RendererRowSlice
    let committedVisibleRows: Int
    let cellW: Float
    let cellH: Float
    let displayCellH: Float
    let scale: Float
    let textYOffset: Float
    let defaultBg: SIMD3<Float>
    let frameState: FrameState
    let metadata: EditorSnapshotMetadata
    let activeSurface: PresentedWindowSurface?
    let atlas: LineTextureAtlas?
    let cursorBlinkVisible: Bool
    let foldCapsuleHoverPoint: CGPoint?
    let inlineObjectHover: InlineObjectHover?
    let inlineObjectOpacity: [UInt32: Float]
}

struct RenderPassBuffers {
    var bgQuads: [QuadGPU] = []
    var lineInstances: [LineGPU] = []
    var gutterMarkInstances: [LineGPU] = []
    var gutterMarkQuads: [QuadGPU] = []
    var ribbonMarks: [PresentedEditorGeometry.RibbonMark] = []
    var semanticOverlayQuads: [QuadGPU] = []
    var foldCapsuleQuads: [QuadGPU] = []
    var foldSummaries: [PresentedEditorGeometry.FoldSummary] = []
    var mingaCursors: [PresentedEditorGeometry.MingaCursor] = []
    var foldCapsuleRects: [CGRect] = []
    var textMarkQuads: [QuadGPU] = []
    var inlineObjectQuads: [QuadGPU] = []
    var inlineObjects: [PresentedEditorGeometry.InlineObject] = []
    var textPanes: [PresentedTextLayout.Pane] = []
    var blockCursorFillsObject: Bool = false
    var resolvedCursor: RenderCursor?
}

struct RenderPassEncodingContext {
    let encoder: MTLRenderCommandEncoder
    let candidateAtlas: LineTextureAtlas
    let candidateWindowRenderer: WindowContentRenderer
    let candidateInstanceBuffer: MTLBuffer?
    let candidateQuadBuffer: MTLBuffer?
    let gutterChromeQuads: [QuadGPU]
    let preparedSurfaces: [PreparedPresentedSurface]
    let surfaces: [PresentedWindowSurface]
    let frameState: FrameState
    let metadata: EditorSnapshotMetadata
    let themeColors: ThemeColors?
    let activeSurface: PresentedWindowSurface?
    let cellW: Float
    let displayCellH: Float
    let scale: Float
    let viewportSize: CGSize
    let sourceClipExtentPx: CGSize
    let gutterLeftMarginPx: Float
    let gutterPaddingPx: Float
    let defaultBg: SIMD3<Float>
    let scrollTargetWindowId: UInt16?
    let presentationWindowId: UInt16?
    let scrollOffset: SIMD2<Float>
    let smoothScrollOffsetPx: SIMD2<Float>
    let foldMotion: FoldMotionFrame?
    let cursorBlinkVisible: Bool
    let renderCursor: RenderCursor?
    let cursorSurface: PresentedWindowSurface?
    let caretTransform: AgentPromptPresentationTransform?
    let caretGutterLeftMarginPx: Float
    let caretGutterPaddingPx: Float
    let cursorFoldShiftPx: Float
    let cursorFoldClipBottomPx: Float
    var promptBlockCursorWidthPx: Float? = nil
}

extension CoreTextMetalRenderer {
    func drawOverview(_ quads: [QuadGPU], encoder: MTLRenderCommandEncoder, uniforms: inout CTUniformsGPU) {
        guard !quads.isEmpty else { return }
        let stride = MemoryLayout<QuadGPU>.stride
        let perDraw = max(4096 / stride, 1)
        encoder.setRenderPipelineState(bgPipeline)
        var start = 0
        while start < quads.count {
            let batch = Array(quads[start..<min(start + perDraw, quads.count)])
            batch.withUnsafeBytes { bytes in
                encoder.setVertexBytes(bytes.baseAddress!, length: bytes.count, index: 0)
            }
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<CTUniformsGPU>.size, index: 1)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: batch.count)
            start += perDraw
        }
    }

    /// Draws all `quads` in a single instanced draw call backed by the
    /// current frame's reusable quad buffer.
    ///
    /// This replaces the old `setVertexBytes` path, which Metal silently
    /// truncates above 4 KB of inline data (multi-window splits plus overlays
    /// can exceed that and drop quads with no error). The quad data is copied
    /// into the frame's `MTLBuffer` at a 256-byte-aligned offset and bound with
    /// `setVertexBuffer(_:offset:index:)` at the same index 0 the shader reads.
    ///
    /// Callers may invoke this multiple times per frame (bg, semantic overlay,
    /// diagnostic passes); each call advances `quadBufferWriteOffset` so the
    /// passes occupy distinct regions of the buffer and do not clobber each
    /// other when the command buffer executes on the GPU.
    func drawQuadBatches(_ quads: [QuadGPU], buffer: MTLBuffer?,
                                 writeOffset: inout Int,
                                 encoder: MTLRenderCommandEncoder,
                                 uniforms: inout CTUniformsGPU) {
        guard !quads.isEmpty, let buffer else { return }

        let stride = MemoryLayout<QuadGPU>.stride
        let alignment = Self.quadBufferOffsetAlignment
        let offset = (writeOffset + alignment - 1) / alignment * alignment
        let byteCount = quads.count * stride

        // The aggregate candidate was checked and allocated before encoding.
        // A mismatch is a programming error, never a reason to grow mid-pass.
        precondition(offset + byteCount <= buffer.length)
        _ = quads.withUnsafeBytes { src in
            memcpy(buffer.contents() + offset, src.baseAddress!, byteCount)
        }
        writeOffset = offset + byteCount

        encoder.setVertexBuffer(buffer, offset: offset, index: 0)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<CTUniformsGPU>.size, index: 1)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: quads.count)
    }

    /// Renders a line number for one gutter row.

    func appendSurfaceContentAndOverlays(
        _ ctx: RenderSurfaceDrawContext,
        buffers: inout RenderPassBuffers,
        metrics frameMetrics: inout FrameMetrics
    ) {
        let wcr = ctx.wcr
        let preparedSurface = ctx.preparedSurface
        let renderingPrompt = ctx.renderingPrompt
        let transform = ctx.transform
        let content = ctx.content
        let panningCaret = ctx.panningCaret
        let gutter = ctx.gutter
        let windowRowOffset = ctx.windowRowOffset
        let scrollableWindowRowOffset = ctx.scrollableWindowRowOffset
        let scrollableWindowColOffset = ctx.scrollableWindowColOffset
        let presentationScrollOffsetPx = ctx.presentationScrollOffsetPx
        let motion = ctx.motion
        let rowPitchPx = ctx.rowPitchPx
        let contentColOffset = ctx.contentColOffset
        let contentRightPx = ctx.contentRightPx
        let contentTopPx = ctx.contentTopPx
        let contentBottomPx = ctx.contentBottomPx
        let visibleSlice = ctx.visibleSlice
        let committedVisibleRows = ctx.committedVisibleRows
        let cellW = ctx.cellW
        let cellH = ctx.cellH
        let displayCellH = ctx.displayCellH
        let scale = ctx.scale
        let textYOffset = ctx.textYOffset
        let defaultBg = ctx.defaultBg
        let frameState = ctx.frameState
        let metadata = ctx.metadata
        let activeSurface = ctx.activeSurface
        let atlas = ctx.atlas
        let themeColors = currentThemeColors
        let cursorBlinkVisible = ctx.cursorBlinkVisible
        let foldCapsuleHoverPoint = ctx.foldCapsuleHoverPoint
        let inlineObjectHover = ctx.inlineObjectHover
        let inlineObjectOpacity = ctx.inlineObjectOpacity

        var bgQuads = buffers.bgQuads
        var lineInstances = buffers.lineInstances
        var semanticOverlayQuads = buffers.semanticOverlayQuads
        var foldCapsuleQuads = buffers.foldCapsuleQuads
        var foldSummaries = buffers.foldSummaries
        var mingaCursors = buffers.mingaCursors
        var foldCapsuleRects = buffers.foldCapsuleRects
        var textMarkQuads = buffers.textMarkQuads
        var inlineObjectQuads = buffers.inlineObjectQuads
        var inlineObjects = buffers.inlineObjects
        var textPanes = buffers.textPanes
        var blockCursorFillsObject = buffers.blockCursorFillsObject
        var resolvedCursor = buffers.resolvedCursor

                // Horizontal scroll: shift line textures and overlays left by scrollLeft columns.
                // The gutter stays fixed; only content past the gutter edge scrolls.
                let scrollLeftInt = Int(content.scrollLeft)
                let hScrollPx = Float(scrollLeftInt) * cellW * scale

                // Selection overlay quads (drawn before text).
                let integralLocalRowOffset = Int(floor(presentationScrollOffsetPx.y / rowPitchPx))
                let fractionalOffsetPx = presentationScrollOffsetPx.y - Float(integralLocalRowOffset) * rowPitchPx
                let selectionRows = committedVisibleRows + (motion?.bodyRows ?? 0)
                // A fractional translation exposes part of one extra resident row. Project
                // its selection too; appendSelectionQuads clips it at the same edge as text.
                let residentSelectionRows = selectionRows + (fractionalOffsetPx > 0 && motion == nil ? 1 : 0)
                let residentSelection = preparedSurface.surface.residentSemantics.flatMap {
                    CoreTextMetalRenderer.projectedSelection(
                        $0.selection, hiddenRows: content.hiddenRows,
                        visibleStart: visibleSlice.originRank + integralLocalRowOffset,
                        visibleRows: residentSelectionRows
                    )
                }
                if let selection = residentSelection ?? content.selection.map(SelectionSlice.init),
                   preparedSurface.surface.residentSemantics != nil || content.accessibilitySelectionRanges.isEmpty || selection.type == .line {
                    let selectionRowOffset = residentSelection == nil ? scrollableWindowRowOffset : windowRowOffset - fractionalOffsetPx
                    appendSelectionQuads(
                        selection: selection,
                        rowOffset: selectionRowOffset,
                        colOffset: contentColOffset - scrollableWindowColOffset,
                        scrollLeft: scrollLeftInt,
                        visibleRows: residentSelection == nil ? selectionRows : residentSelectionRows,
                        cellW: cellW, cellH: displayCellH, scale: scale,
                        clipRight: contentRightPx,
                        clipLeft: contentColOffset,
                        clipTop: contentTopPx,
                        clipBottom: contentBottomPx,
                        motion: motion,
                        quads: &semanticOverlayQuads
                    )
                }

                // Document highlight overlay quads (drawn before search matches,
                // so search matches paint over them when they overlap).
                let highlights = content.documentHighlights
                let hoverStart = highlights.last?.kind == .hover
                    ? (highlights.lastIndex { $0.kind != .hover }.map { $0 + 1 } ?? highlights.startIndex)
                    : highlights.endIndex
                let referenceEnd = preparedSurface.surface.residentSemantics == nil ? hoverStart : highlights.startIndex
                for highlight in highlights[..<referenceEnd] {
                    guard highlight.endCol > highlight.startCol else { continue }
                    // Document highlights are typically single-line (one identifier).
                    // Draw on startRow only; multi-row highlights are rare for this feature.
                    let hlY = CoreTextMetalRenderer.viewportLocalRowY(
                        localRow: Int(highlight.startRow), origin: scrollableWindowRowOffset,
                        cellHeight: displayCellH, scale: scale
                    )
                    let rawHlX = contentColOffset + Float(highlight.startCol) * cellW * scale - hScrollPx - scrollableWindowColOffset
                    let rawHlRight = rawHlX + Float(highlight.endCol - highlight.startCol) * cellW * scale
                    let hlX = max(rawHlX, contentColOffset)
                    let hlRight = min(rawHlRight, contentRightPx)
                    guard hlRight > hlX,
                          let clipped = CoreTextMetalRenderer.clipVerticalQuad(y: hlY, height: displayCellH * scale, top: contentTopPx, bottom: contentBottomPx) else { continue }

                    var quad = QuadGPU()
                    quad.position = SIMD2<Float>(hlX, clipped.y)
                    quad.size = SIMD2<Float>(hlRight - hlX, clipped.height)
                    // Write references get a warmer amber tint; read/text get a subtle blue-gray.
                    // Colors are driven by the theme via ThemeColors slots 0x59/0x5A.
                    quad.color = highlight.kind == .write
                        ? (currentThemeColors?.highlightWriteBgSIMD ?? SIMD3<Float>(0.29, 0.25, 0.17))
                        : (currentThemeColors?.highlightReadBgSIMD ?? SIMD3<Float>(0.23, 0.25, 0.29))
                    quad.alpha = 1.0
                    semanticOverlayQuads.append(quad)
                }

                // Search match overlay quads (drawn before text).
                for match in preparedSurface.surface.residentSemantics == nil ? content.searchMatches : [] {
                    guard match.endCol > match.startCol else { continue }
                    let matchY = CoreTextMetalRenderer.viewportLocalRowY(
                        localRow: Int(match.row), origin: scrollableWindowRowOffset,
                        cellHeight: displayCellH, scale: scale
                    )
                    let rawMatchX = contentColOffset + Float(match.startCol) * cellW * scale - hScrollPx - scrollableWindowColOffset
                    let rawMatchRight = rawMatchX + Float(match.endCol - match.startCol) * cellW * scale
                    let matchX = max(rawMatchX, contentColOffset)
                    let matchRight = min(rawMatchRight, contentRightPx)
                    guard matchRight > matchX,
                          let clipped = CoreTextMetalRenderer.clipVerticalQuad(y: matchY, height: displayCellH * scale, top: contentTopPx, bottom: contentBottomPx) else { continue }

                    var quad = QuadGPU()
                    quad.position = SIMD2<Float>(matchX, clipped.y)
                    quad.size = SIMD2<Float>(matchRight - matchX, clipped.height)
                    quad.color = match.isCurrent
                        ? SIMD3<Float>(0.95, 0.75, 0.0)    // current match: gold
                        : SIMD3<Float>(0.35, 0.35, 0.15)   // other matches: dim gold
                    quad.alpha = 1.0
                    semanticOverlayQuads.append(quad)
                }

                // Reuse the shared Metal-free CoreText commands prepared once
                // at the start of this frame.
                let preparedRows = preparedSurface.prepared
                let accessibilitySelection = AccessibilitySelectionOverlay(
                    ranges: content.accessibilitySelectionRanges,
                    selection: content.selection,
                    color: currentThemeColors?.selectionBgSIMD ?? Self.systemSelectionColor
                )
                var visibleRowEnds: [Int: Float] = [:]
                var textRows: [PresentedTextLayout.Row] = []
                var mingaMarks: [(cursor: GUIMingaCursor, row: Int, x: Float, y: Float, labelX: Float)] = []
                var hoverIndex = hoverStart
                for (sourceRowIndex, command) in preparedRows.commands.enumerated() {
                    let displayRow = command.displayRow
                    let presentationRow = command.presentationRow
                    let yPos = CoreTextMetalRenderer.viewportLocalRowY(
                        localRow: presentationRow, origin: scrollableWindowRowOffset,
                        cellHeight: displayCellH, scale: scale, motion: motion
                    )
                    // A fold row in motion shows only inside the fold's open part.
                    let rowBottomPx = motion?.clipBottomPx(
                        row: presentationRow, originPx: scrollableWindowRowOffset, pitchPx: rowPitchPx, paneBottom: contentBottomPx
                    ) ?? contentBottomPx
                    // The header of a fold in motion takes its capsule and count from the closed header row, fading.
                    let movingHeader = motion?.headerRow == presentationRow ? motion : nil
                    let rowOriginX = contentColOffset - Float(scrollLeftInt) * cellW * scale - scrollableWindowColOffset
                    let movingCapsule = movingHeader.flatMap { Self.foldCapsuleSpan(of: $0.closedHeader) }
                    let movingCapsuleLeft = movingCapsule.map { rowOriginX + Float($0.startCol) * cellW * scale }
                    // Where the moving capsule and the closer and count after it draw, in cells, as the tail closes up.
                    let movingTail = movingHeader.flatMap { header in
                        movingCapsule.map { Self.foldTailMotion(of: header.closedHeader, capsule: $0, widthFactor: header.capsuleWidth) }
                    }
                    // The row's committed place, which hover marks and the storyboard audit read; nil for a closing fold's row.
                    let committedRow: Int? = if let motion { motion.committedRow(presentationRow) } else { presentationRow }

                    // Span backgrounds cover their whole column range, including columns past the
                    // row text (a Diff Review line tint), so read the unclipped resident row. The
                    // prompt composites over SwiftUI chrome on a transparent target and keeps it.
                    if !renderingPrompt, preparedRows.rows.indices.contains(sourceRowIndex),
                       let clippedRow = CoreTextMetalRenderer.clipVerticalQuad(y: yPos, height: displayCellH * scale, top: contentTopPx, bottom: rowBottomPx) {
                        let sourceRow = preparedRows.rows[sourceRowIndex]
                        let capsule = Self.foldCapsuleSpan(of: sourceRow)
                        for span in sourceRow.spans where span.bg != 0 && span.endCol > span.startCol {
                            let rawLeft = rowOriginX + Float(span.startCol) * cellW * scale
                            let rawRight = rowOriginX + Float(span.endCol) * cellW * scale
                            let left = max(rawLeft, contentColOffset)
                            let right = min(rawRight, contentRightPx)
                            guard right > left else { continue }
                            if let capsule, span.startCol == capsule.startCol, span.endCol == capsule.endCol {
                                // A moving header draws its fading capsule below, from the closed header row.
                                guard movingHeader == nil else { continue }
                                let fill = colorFromU24(span.bg, default: defaultBg)
                                // Hover is local presentation that a slide drops, so a window in motion tints nothing.
                                let hoverPx = motion == nil ? foldCapsuleHoverPoint.map {
                                    CGPoint(x: $0.x * CGFloat(scale), y: $0.y * CGFloat(scale))
                                } : nil
                                if let drawn = appendFoldCapsule(
                                    left: rawLeft, right: rawRight, rowY: yPos, rowHeight: displayCellH * scale,
                                    textHeight: cellH * scale,
                                    clipLeft: contentColOffset, clipRight: contentRightPx,
                                    clipTop: contentTopPx, clipBottom: rowBottomPx,
                                    color: fill, hoverPoint: hoverPx,
                                    hoverColor: Self.foldCapsuleHoverFill(fill, surface: defaultBg), quads: &foldCapsuleQuads
                                ), motion == nil {
                                    let points = CGFloat(scale)
                                    foldCapsuleRects.append(CGRect(
                                        x: drawn.minX / points, y: drawn.minY / points,
                                        width: drawn.width / points, height: drawn.height / points
                                    ))
                                }
                                continue
                            }
                            var quad = QuadGPU()
                            quad.position = SIMD2<Float>(left, clippedRow.y)
                            quad.size = SIMD2<Float>(right - left, clippedRow.height)
                            quad.color = colorFromU24(span.bg, default: defaultBg)
                            quad.alpha = 1.0
                            bgQuads.append(quad)
                        }
                    }
                    if let movingHeader, let movingCapsule, let movingTail {
                        appendFoldCapsule(
                            left: rowOriginX + movingTail.capsuleLeft * cellW * scale,
                            right: rowOriginX + (movingTail.capsuleLeft + movingTail.capsuleWidth) * cellW * scale,
                            rowY: yPos, rowHeight: displayCellH * scale, textHeight: cellH * scale,
                            clipLeft: contentColOffset, clipRight: contentRightPx,
                            clipTop: contentTopPx, clipBottom: rowBottomPx,
                            color: colorFromU24(movingCapsule.bg, default: defaultBg),
                            opacity: movingHeader.capsuleOpacity, scale: movingHeader.capsuleScale,
                            quads: &foldCapsuleQuads
                        )
                    }
                    let rawLineY = yPos + textYOffset
                    let committedY = scrollableWindowRowOffset + Float(committedRow ?? presentationRow) * rowPitchPx
                    // The storyboard audit measures the committed frame, so a fold in motion records its capsules where they end up.
                    if !renderingPrompt, committedRow != nil, preparedRows.rows.indices.contains(sourceRowIndex),
                       let summary = Self.committedFoldSummary(
                           row: preparedRows.rows[sourceRowIndex], rowOriginX: rowOriginX, rowY: committedY,
                           rowHeight: displayCellH * scale, textHeight: cellH * scale, cellWidth: cellW * scale,
                           clipLeft: contentColOffset, clipRight: contentRightPx,
                           clipTop: contentTopPx, clipBottom: contentBottomPx, scale: scale
                       ) {
                        foldSummaries.append(summary)
                    }
                    let drawn = CoreTextMetalRenderer.clipVerticalQuad(y: rawLineY, height: Float(wcr.linePixelHeight), top: contentTopPx, bottom: rowBottomPx) != nil
                    // Pointer hits read each row where this frame draws it (docs/GUI_PROTOCOL.md): a fold row in motion stops at the gap's bottom edge.
                    let hitHeight = Self.presentedRowHitHeight(row: presentationRow, pitch: displayCellH, motion: motion)
                    let inLayout = motion == nil ? drawn
                        : CoreTextMetalRenderer.clipVerticalQuad(y: yPos, height: hitHeight * scale, top: contentTopPx, bottom: contentBottomPx) != nil
                    guard inLayout else { continue }
                    let rawLineX = contentColOffset + Float(command.composedStartColumn - scrollLeftInt) * cellW * scale - scrollableWindowColOffset
                    let ctLine = wcr.textLayout(row: command.row, windowId: content.windowId, contentEpoch: content.contentEpoch)
                    let textRow = PresentedTextLayout.Row(
                        rowIndex: command.rowIndex, rowID: command.row.rowId,
                        presentationRow: committedRow,
                        composedUTF16Start: command.composedUTF16Start,
                        composedUTF16End: command.composedUTF16End,
                        line: ctLine,
                        origin: CGPoint(x: CGFloat(rawLineX / scale), y: CGFloat(yPos / scale)),
                        rect: CGRect(x: CGFloat(contentColOffset / scale), y: CGFloat(yPos / scale), width: CGFloat((contentRightPx - contentColOffset) / scale), height: CGFloat(hitHeight))
                    )
                    textRows.append(textRow)
                    guard drawn else { continue }
                    if !command.row.inlineObjects.isEmpty, committedRow != nil, motion == nil, let atlas,
                       let presentationID = metadata.textPresentations[content.windowId] {
                        let objects = InlineObjectRowPass(
                            row: command.row, textRow: textRow, presentationID: presentationID,
                            windowID: content.windowId, presentationRow: presentationRow,
                            composedStartColumn: command.composedStartColumn,
                            rowY: yPos, lineY: rawLineY, rowHeight: displayCellH * scale, textHeight: cellH * scale,
                            cellWidth: cellW * scale, scale: scale,
                            clipLeft: contentColOffset, clipRight: contentRightPx, clipTop: contentTopPx, clipBottom: rowBottomPx,
                            transform: transform
                        )
                        let cursorColumn: Int? = content.windowId == activeSurface?.windowId && content.cursorVisible
                            && content.cursorShape == .block && cursorBlinkVisible && Int(content.cursorRow) == presentationRow
                            ? Int(content.cursorCol) : nil
                        let drawn = appendInlineObjects(
                            objects, content: content, cursorColumn: cursorColumn, defaultBg: defaultBg,
                            defaultBgRGB: frameState.defaultBg,
                            hover: inlineObjectHover, opacity: inlineObjectOpacity, wcr: wcr, atlas: atlas,
                            quads: &inlineObjectQuads, lines: &lineInstances, metrics: &frameMetrics
                        )
                        inlineObjects += drawn.objects
                        blockCursorFillsObject = blockCursorFillsObject || drawn.cursorFilled
                    }
                    if !renderingPrompt, committedRow != nil {
                        for chip in content.mingaCursors where chip.rowID == command.row.rowId {
                            let caretX = rowOriginX + Float(chip.column) * cellW * scale
                            let labelX = rowOriginX + Float(chip.labelColumn) * cellW * scale
                            if caretX >= contentColOffset, caretX < contentRightPx,
                               yPos >= contentTopPx, yPos + rowPitchPx <= rowBottomPx {
                                mingaMarks.append((chip, presentationRow, caretX, yPos, labelX))
                            }
                        }
                    }
                    if let committedRow {
                        while hoverIndex < highlights.endIndex && Int(highlights[hoverIndex].startRow) < committedRow {
                            hoverIndex += 1
                        }
                        if hoverIndex < highlights.endIndex, Int(highlights[hoverIndex].startRow) == committedRow,
                           let mark = CoreTextMetalRenderer.clipVerticalQuad(y: yPos, height: max(scale, 1), top: contentTopPx, bottom: rowBottomPx) {
                            let columns = GUIDisplayColumnMap(command.row.text)
                            let ink = colorFromU24(wcr.defaultFgRGB, default: SIMD3<Float>(0.8, 0.8, 0.8))
                            while hoverIndex < highlights.endIndex && Int(highlights[hoverIndex].startRow) == committedRow {
                                let highlight = highlights[hoverIndex]
                                hoverIndex += 1
                                guard highlight.startCol < highlight.endCol,
                                      let x = textRow.xRange(columns: Int(highlight.startCol)..<Int(highlight.endCol), columnMap: columns, startColumn: command.composedStartColumn) else { continue }
                                let left = max(Float(x.lowerBound) * scale, contentColOffset)
                                let right = min(Float(x.upperBound) * scale, contentRightPx)
                                guard left < right else { continue }
                                var quad = QuadGPU()
                                quad.position = SIMD2<Float>(left, mark.y)
                                quad.size = SIMD2<Float>(right - left, mark.height)
                                quad.color = ink
                                quad.alpha = 1.0
                                textMarkQuads.append(quad)
                            }
                        }
                        accessibilitySelection.appendQuads(
                            for: textRow, y: yPos, height: displayCellH * scale, scale: scale,
                            clipLeft: contentColOffset, clipRight: contentRightPx,
                            clipTop: contentTopPx, clipBottom: rowBottomPx,
                            to: &semanticOverlayQuads
                        )
                    }
                    if let cursor = panningCaret, Int(cursor.row) == presentationRow,
                       (command.composedUTF16Start...command.composedUTF16End).contains(Int(cursor.utf16)) {
                        // Animate in committed coordinates; the draw pass applies the presentation offset and clips.
                        resolvedCursor = RenderCursor(
                            x: Float(textRow.x(at: cursor.utf16)) * scale + presentationScrollOffsetPx.x,
                            y: yPos + presentationScrollOffsetPx.y, shape: content.cursorShape, windowId: content.windowId
                        )
                    }

                    if let atlas, let entry = wcr.renderRowToAtlas(displayRow: displayRow, row: command.row, windowId: content.windowId, contentEpoch: content.contentEpoch, atlas: atlas, metrics: &frameMetrics) {
                        visibleRowEnds[presentationRow] = rawLineX + Float(entry.pixelWidth)
                        // A closed header in motion keeps its line's text here; its capsule and count fade below.
                        let lineRight = command.row.rowType == .foldStart ? min(movingCapsuleLeft ?? contentRightPx, contentRightPx) : contentRightPx
                        if let lineGPU = Self.clippedLineInstance(
                            entry: entry, atlas: atlas, x: rawLineX, y: rawLineY,
                            left: contentColOffset, right: lineRight, top: contentTopPx, bottom: rowBottomPx
                        ) {
                            lineInstances.append(lineGPU)
                        }
                    }
                    if let atlas, let movingHeader, let movingCapsule, let movingTail {
                        // The closed header's ellipsis, closer and count, cut from its own texture and faded.
                        let closedRow = command.row.rowId == movingHeader.closedHeader.rowId
                            ? command.row
                            : RenderRowPreparation.clip(row: movingHeader.closedHeader, scrollLeft: 0, viewportCols: Int(frameState.cols) + 2)
                        if let entry = wcr.renderRowToAtlas(displayRow: displayRow, row: closedRow, windowId: content.windowId, contentEpoch: content.contentEpoch, atlas: atlas, metrics: &frameMetrics) {
                            let cellPx = cellW * scale
                            // The ellipsis shrinks with its capsule, about the capsule's centre.
                            if let glyph = Self.scaledLineInstance(
                                entry: entry, atlas: atlas,
                                sourceLeft: Float(movingCapsule.startCol) * cellPx, sourceRight: Float(movingCapsule.endCol) * cellPx,
                                centerX: rowOriginX + (movingTail.capsuleLeft + movingTail.capsuleWidth / 2) * cellPx, y: rawLineY,
                                scale: movingHeader.capsuleScale, left: contentColOffset, right: contentRightPx,
                                top: contentTopPx, bottom: rowBottomPx, alpha: movingHeader.capsuleOpacity
                            ) {
                                lineInstances.append(glyph)
                            }
                            // The closer and the count keep their size and follow the capsule's right edge.
                            let shiftPx = movingTail.tailShift * cellPx
                            if let rest = Self.clippedLineInstance(
                                entry: entry, atlas: atlas, x: rowOriginX - shiftPx, y: rawLineY,
                                left: max(rowOriginX + Float(movingTail.tailStart) * cellPx - shiftPx, contentColOffset),
                                right: contentRightPx, top: contentTopPx, bottom: rowBottomPx, alpha: movingHeader.capsuleOpacity
                            ) {
                                lineInstances.append(rest)
                            }
                        }
                    }
                }

                if let presentationID = metadata.textPresentations[content.windowId] {
                    textPanes.append(PresentedTextLayout.Pane(
                        windowID: content.windowId, presentationID: presentationID,
                        rect: CGRect(x: CGFloat(contentColOffset / scale), y: CGFloat(contentTopPx / scale), width: CGFloat((contentRightPx - contentColOffset) / scale), height: CGFloat((contentBottomPx - contentTopPx) / scale)),
                        scrollOffset: CGPoint(x: CGFloat(presentationScrollOffsetPx.x / scale), y: CGFloat(presentationScrollOffsetPx.y / scale)),
                        rows: textRows,
                        foldInMotion: motion != nil
                    ))
                }

                var diagnosticEnd: (row: Int, x: Float)?
                if gutter.isActive, let message = gutter.cursorDiagnostic, let atlas {
                    let slice = preparedSurface.slice
                    if let offset = Self.cursorDiagnosticRowOffset(in: slice.rows, cursorLine: content.shownSourceLine(gutter.cursorLine)) {
                        // The next drawn row, which skips any rows a closed fold hides.
                        let next: (isWrapContinuation: Bool, bufLine: UInt32)? = if offset + 1 < slice.rows.count {
                            (slice.rows[offset + 1].rowType == .wrapContinuation, slice.rows[offset + 1].bufLine)
                        } else {
                            content.row(at: content.hiddenRows.firstVisibleStoreIndex(atOrAfter: slice.rowIndices[offset] + 1)).map {
                                ($0.rowType == GUIVisualRowType.wrapContinuation.rawValue, $0.bufLine)
                            }
                        }
                        let continues = next?.isWrapContinuation == true && next?.bufLine == slice.rows[offset].bufLine
                        let row = offset - slice.overscanBeforeRows
                        let emptyLineIsVisible = slice.rows[offset].isTextEmpty && scrollLeftInt == 0 && scrollableWindowColOffset == 0
                        let end = visibleRowEnds[row] ?? (emptyLineIsVisible ? contentColOffset : -.infinity)
                        let x = end + Float(wcr.annotationGap) * scale
                        let y = Self.viewportLocalRowY(localRow: row, origin: scrollableWindowRowOffset, cellHeight: displayCellH, scale: scale, motion: motion) + textYOffset
                        let rowBottom = motion?.clipBottomPx(row: row, originPx: scrollableWindowRowOffset, pitchPx: rowPitchPx, paneBottom: contentBottomPx) ?? contentBottomPx
                        if !continues, end >= contentColOffset, x < contentRightPx, y < rowBottom, y + Float(wcr.linePixelHeight) > contentTopPx {
                            let fg = wcr.defaultFgRGB
                            if let entry = wcr.renderGutterText(
                                message, fg: fg, face: .italic, windowId: content.windowId,
                                atlas: atlas, metrics: &frameMetrics
                            ) {
                                let (uvOrigin, uvSize) = atlas.uvForSlot(entry.slotIndex, pixelWidth: entry.pixelWidth)
                                let width = min(Float(entry.pixelWidth), contentRightPx - x)
                                let visibleUV = SIMD2<Float>(uvSize.x * width / Float(entry.pixelWidth), uvSize.y)
                                appendClippedGutterLine(
                                    x: x, y: y, width: width, height: Float(entry.pixelHeight),
                                    uvOrigin: uvOrigin, uvSize: visibleUV, clipTop: contentTopPx,
                                    clipBottom: rowBottom, lineInstances: &lineInstances
                                )
                                diagnosticEnd = (row, x + width + Float(wcr.annotationSpacing) * scale)
                            }
                        }
                    }
                }

                // Line annotation pills/text (drawn after line content).
                let residentAnnotations = preparedSurface.surface.residentSemantics
                if (residentAnnotations != nil || !content.lineAnnotations.isEmpty), let atlas {
                    var annotationsByRow: [Int: [GUILineAnnotation]] = [:]
                    if residentAnnotations != nil {
                        for row in preparedSurface.residentSemanticRows {
                            for ann in row.annotations {
                                annotationsByRow[row.presentationRow, default: []].append(GUILineAnnotation(row: UInt16(row.absoluteRow), kind: ann.kind, fg: ann.fg, bg: ann.bg, text: ann.text))
                            }
                        }
                    } else {
                        for ann in content.lineAnnotations where Int(ann.row) < committedVisibleRows { annotationsByRow[Int(ann.row), default: []].append(ann) }
                    }

                    for (rowIndex, rowAnnotations) in annotationsByRow {
                        let rowEndX = visibleRowEnds[rowIndex] ?? contentColOffset
                        let rowY = CoreTextMetalRenderer.viewportLocalRowY(
                            localRow: Int(rowIndex), origin: scrollableWindowRowOffset,
                            cellHeight: displayCellH, scale: scale, motion: motion
                        )
                        let rowBottom = motion?.clipBottomPx(row: rowIndex, originPx: scrollableWindowRowOffset, pitchPx: rowPitchPx, paneBottom: contentBottomPx) ?? contentBottomPx
                        guard let clippedRow = CoreTextMetalRenderer.clipVerticalQuad(y: rowY, height: displayCellH * scale, top: contentTopPx, bottom: rowBottom) else { continue }
                        var cursorX = max(contentColOffset, rowEndX + Float(wcr.annotationGap) * scale)
                        if let diagnosticEnd, diagnosticEnd.row == rowIndex {
                            cursorX = max(cursorX, diagnosticEnd.x)
                        }

                        for (annIdx, ann) in rowAnnotations.enumerated() {
                            let annKey = AtlasKey.lineAnnotation(windowId: content.windowId, row: ann.row, subIndex: UInt16(min(annIdx, Int(UInt16.max))))

                            guard let annEntry = wcr.renderAnnotationToAtlas(
                                annotation: ann, key: annKey, atlas: atlas, metrics: &frameMetrics
                            ) else { continue }

                            let (uvOrigin, uvSize) = atlas.uvForSlot(annEntry.slotIndex, pixelWidth: annEntry.pixelWidth)
                            let visiblePixelWidth = min(Float(annEntry.pixelWidth), contentRightPx - cursorX)
                            guard visiblePixelWidth > 0 else { continue }
                            let rawLineY = rowY
                        let clippedTopPx = max(contentTopPx - rawLineY, 0)
                            let visiblePixelHeight = min(Float(annEntry.pixelHeight) - clippedTopPx, rowBottom - rawLineY)
                            guard visiblePixelHeight > 0 else { continue }
                            let visibleUVX = uvOrigin.x
                            let visibleUVWidth = uvSize.x * visiblePixelWidth / Float(annEntry.pixelWidth)
                            let visibleUVY = uvOrigin.y + uvSize.y * clippedTopPx / Float(annEntry.pixelHeight)
                            let visibleUVHeight = uvSize.y * visiblePixelHeight / Float(annEntry.pixelHeight)

                            var lineGPU = LineGPU()
                            lineGPU.position = SIMD2<Float>(cursorX, clippedRow.y)
                            lineGPU.size = SIMD2<Float>(visiblePixelWidth, visiblePixelHeight)
                            lineGPU.uvOrigin = SIMD2<Float>(visibleUVX, visibleUVY)
                            lineGPU.uvSize = SIMD2<Float>(visibleUVWidth, visibleUVHeight)
                            lineInstances.append(lineGPU)

                            cursorX += Float(annEntry.pixelWidth) + Float(wcr.annotationSpacing) * scale
                        }
                        visibleRowEnds[rowIndex] = max(visibleRowEnds[rowIndex] ?? 0, cursorX)
                    }
                }

                var rowChipEnds: [Int: Float] = [:]
                let orderedMarks = mingaMarks.sorted {
                    if $0.row != $1.row { return $0.row < $1.row }
                    if $0.x != $1.x { return $0.x < $1.x }
                    return $0.labelX < $1.labelX
                }
                for mark in orderedMarks {
                    let end = max(visibleRowEnds[mark.row] ?? mark.x,
                                  diagnosticEnd?.row == mark.row ? diagnosticEnd?.x ?? 0 : 0,
                                  rowChipEnds[mark.row] ?? 0)
                    let labelX = max(mark.labelX, end + Float(Spacing.sm) * scale)
                    let chipLabel = mark.cursor.label.isEmpty ? "Minga" : mark.cursor.label
                    let minChipWidth: CGFloat = 44
                    let desiredWidth: CGFloat
                    if chipLabel == "Minga" {
                        desiredWidth = minChipWidth
                    } else {
                        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: Typography.Step.small.rawValue)]
                        let line = CTLineCreateWithAttributedString(NSAttributedString(string: chipLabel, attributes: attrs))
                        let measured = ceil(CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)))
                        desiredWidth = max(minChipWidth, measured + Spacing.md * 2)
                    }
                    let chipHeight = min(CGFloat(displayCellH), 16)
                    let ink = themeColors?.roleColorRGB(.minga) ?? wcr.defaultFgRGB
                    var quad = QuadGPU()
                    quad.position = SIMD2<Float>(mark.x, mark.y + scale)
                    quad.size = SIMD2<Float>(min(2 * scale, contentRightPx - mark.x), max(rowPitchPx - 2 * scale, 1))
                    quad.color = colorFromU24(ink, default: SIMD3<Float>(0.7, 0.5, 0.9))
                    quad.alpha = 1
                    textMarkQuads.append(quad)
                    let availableWidth = CGFloat((contentRightPx - labelX) / scale)
                    if availableWidth >= minChipWidth {
                        let chipWidth = min(desiredWidth, availableWidth)
                        mingaCursors.append(.init(windowID: content.windowId,
                            label: CGRect(x: CGFloat(labelX / scale), y: CGFloat(mark.y / scale) + (CGFloat(displayCellH) - chipHeight) / 2,
                                          width: chipWidth, height: chipHeight), cursor: mark.cursor))
                        rowChipEnds[mark.row] = labelX + Float(chipWidth) * scale
                    }
                }

                // Diagnostic underline quads (drawn after text).
                let residentDiagnostics: [(row: Int, underline: GUIDiagnosticUnderline)]
                if preparedSurface.surface.residentSemantics != nil {
                    residentDiagnostics = preparedSurface.residentSemanticRows.flatMap { row in
                        row.diagnostics.map { diagnostic in
                            let underline = GUIDiagnosticUnderline(startRow: 0, startCol: diagnostic.startRow < row.absoluteRow ? 0 : diagnostic.startCol, endRow: 0, endCol: diagnostic.endRow > row.absoluteRow ? UInt16.max : diagnostic.endCol, severity: diagnostic.severity)
                            return (row.presentationRow, underline)
                        }
                    }
                } else { residentDiagnostics = content.diagnosticUnderlines.map { (Int($0.startRow), $0) } }
                for residentDiagnostic in residentDiagnostics {
                    let diag = residentDiagnostic.underline
                    guard diag.endCol > diag.startCol else { continue }
                    let colors = frameState.gutterColors
                    let (tone, alpha): (UInt32, Float) = switch diag.severity {
                    case .error: (colors.errorFg, 1)
                    case .warning: (colors.warningFg, 0.7)
                    case .info, .hint: (colors.hintFg, 0.55)
                    }

                    let diagY = CoreTextMetalRenderer.viewportLocalRowY(
                        localRow: residentDiagnostic.row, origin: scrollableWindowRowOffset,
                        cellHeight: displayCellH, scale: scale, motion: motion
                    ) + displayCellH * scale - 3.0 * scale
                    let diagBottom = motion?.clipBottomPx(row: residentDiagnostic.row, originPx: scrollableWindowRowOffset, pitchPx: rowPitchPx, paneBottom: contentBottomPx) ?? contentBottomPx
                    let rawDiagX: Float
                    let rawDiagRight: Float
                    if renderingPrompt,
                       let textRow = textRows.first(where: { $0.presentationRow == residentDiagnostic.row }),
                       let command = preparedRows.commands.first(where: { $0.presentationRow == residentDiagnostic.row }),
                       let range = textRow.xRange(
                           columns: Int(diag.startCol)..<Int(diag.endCol),
                           columnMap: GUIDisplayColumnMap(command.row.text),
                           startColumn: command.composedStartColumn
                       ) {
                        rawDiagX = Float(range.lowerBound) * scale
                        rawDiagRight = Float(range.upperBound) * scale
                    } else {
                        rawDiagX = contentColOffset + Float(diag.startCol) * cellW * scale - hScrollPx - scrollableWindowColOffset
                        rawDiagRight = rawDiagX + Float(diag.endCol - diag.startCol) * cellW * scale
                    }
                    let diagX = max(rawDiagX, contentColOffset)
                    let diagRight = min(rawDiagRight, contentRightPx)
                    guard diagRight > diagX,
                          let clipped = CoreTextMetalRenderer.clipVerticalQuad(y: diagY, height: 3.0 * scale, top: contentTopPx, bottom: diagBottom) else { continue }

                    var quad = QuadGPU()
                    quad.position = SIMD2<Float>(diagX, clipped.y)
                    quad.size = SIMD2<Float>(diagRight - diagX, clipped.height)
                    quad.color = colorFromU24(tone, default: .zero)
                    quad.alpha = alpha
                    quad.paint = (diag.severity == .error || diag.severity == .warning ? QuadPaint.wave : .dots).rawValue
                    quad.paintOffset = SIMD2<Float>(diagX - rawDiagX, clipped.y - diagY)
                    textMarkQuads.append(quad)
                }


        buffers.bgQuads = bgQuads
        buffers.lineInstances = lineInstances
        buffers.semanticOverlayQuads = semanticOverlayQuads
        buffers.foldCapsuleQuads = foldCapsuleQuads
        buffers.foldSummaries = foldSummaries
        buffers.mingaCursors = mingaCursors
        buffers.foldCapsuleRects = foldCapsuleRects
        buffers.textMarkQuads = textMarkQuads
        buffers.inlineObjectQuads = inlineObjectQuads
        buffers.inlineObjects = inlineObjects
        buffers.textPanes = textPanes
        buffers.blockCursorFillsObject = blockCursorFillsObject
        buffers.resolvedCursor = resolvedCursor
    }

    func encodeBackgroundAndOverlayPasses(
        _ ctx: RenderPassEncodingContext,
        buffers: RenderPassBuffers,
        uniforms: inout CTUniformsGPU,
        defaultBgParams: inout BgParamsGPU,
        quadWriteOffset: inout Int
    ) {
        let encoder = ctx.encoder
        let candidateQuadBuffer = ctx.candidateQuadBuffer
        let preparedSurfaces = ctx.preparedSurfaces
        let frameState = ctx.frameState
        let metadata = ctx.metadata
        let cellW = ctx.cellW
        let displayCellH = ctx.displayCellH
        let scale = ctx.scale
        let sourceClipExtentPx = ctx.sourceClipExtentPx
        let gutterLeftMarginPx = ctx.gutterLeftMarginPx
        let gutterPaddingPx = ctx.gutterPaddingPx
        let scrollTargetWindowId = ctx.scrollTargetWindowId
        let smoothScrollOffsetPx = ctx.smoothScrollOffsetPx
        let foldMotion = ctx.foldMotion
        let bgQuads = buffers.bgQuads
        let semanticOverlayQuads = buffers.semanticOverlayQuads
        let foldCapsuleQuads = buffers.foldCapsuleQuads
        let inlineObjectQuads = buffers.inlineObjectQuads

        encoder.setFragmentBytes(&defaultBgParams, length: MemoryLayout<BgParamsGPU>.size, index: 0)

        // Pass 1: Background fills.
        if !bgQuads.isEmpty {
            encoder.setRenderPipelineState(bgPipeline)
            drawQuadBatches(bgQuads, buffer: candidateQuadBuffer,
                            writeOffset: &quadWriteOffset,
                            encoder: encoder, uniforms: &uniforms)
        }

        // Pass 1.25: Indent guides (vertical lines at indentation levels).
        // Drawn after bg fills but before text, cursor, and selection overlays.
        // When per-line indent levels are available, draw segments only in
        // leading whitespace so guides don't bleed through text content.
        for preparedSurface in preparedSurfaces {
            let surface = preparedSurface.surface
            guard let guideData = preparedSurface.presentedIndentGuides else { continue }

            let gutter = surface.renderGutter
            let paneGeometry = surface.paneGeometry
            let windowContentColOffset = Float(paneGeometry.textRect.col) * cellW * scale + gutterLeftMarginPx + gutterPaddingPx
            let windowBounds = CoreTextMetalRenderer.windowHorizontalBounds(
                geometry: paneGeometry,
                gutter: gutter,
                frameCols: frameState.cols,
                cellW: cellW,
                scale: scale,
                viewportWidth: Float(sourceClipExtentPx.width)
            )
            let contentRightPx = windowBounds.x + windowBounds.width
            let lineCellH = displayCellH * scale
            let inactiveFg = colorFromU24(frameState.gutterColors.fg, default: SIMD3<Float>(0.33, 0.33, 0.33))
            let tabW = max(UInt16(guideData.tabWidth), 1)
            let guideScrollLeft = surface.content.scrollLeft
            let guideScrollOffset = CoreTextMetalRenderer.presentationScrollOffset(
                scrollLeft: guideScrollLeft,
                scrollOffsetPx: CoreTextMetalRenderer.smoothScrollOffset(
                    for: guideData.windowId,
                    targetWindowId: scrollTargetWindowId,
                    scrollOffsetPx: smoothScrollOffsetPx
                )
            )
            let guideScrollOffsetY = guideScrollOffset.y
            let guideScrollOffsetX = guideScrollOffset.x
            let surfaceBoundsPt = CoreTextMetalRenderer.paneContentBoundsPt(
                surface: surface,
                frameCols: frameState.cols,
                frameRows: frameState.rows,
                metadata: metadata,
                cellW: cellW,
                displayCellH: displayCellH,
                viewportSizePx: sourceClipExtentPx,
                scale: scale
            )
            let guideTopY = Float(surfaceBoundsPt.contentFrame.minY) * scale
            let guideHeightPx = Float(max(Int(paneGeometry.textRect.height), 0)) * lineCellH
            let guideBottomY = min(guideTopY + guideHeightPx, min(Float(surfaceBoundsPt.contentFrame.maxY) * scale, Float(sourceClipExtentPx.height)))
            let textRightPx = contentRightPx

            var guideQuads: [QuadGPU] = []

            if guideData.rows == nil {
                guideQuads.reserveCapacity(guideData.guideCols.count)
                let baseY = guideTopY - guideScrollOffsetY
                for col in guideData.guideCols {
                    let guideX = windowContentColOffset - guideScrollOffsetX + Float(col) * cellW * scale
                    guard let vertical = CoreTextMetalRenderer.clipVerticalQuad(y: baseY, height: guideHeightPx, top: guideTopY, bottom: guideBottomY),
                          let horizontal = CoreTextMetalRenderer.clipHorizontalRect(x: guideX, width: 1.0 * scale, left: windowContentColOffset, right: textRightPx) else { continue }
                    let isActive = col == guideData.activeGuideCol
                    var quad = QuadGPU()
                    quad.position = SIMD2<Float>(horizontal.x, vertical.y)
                    quad.size = SIMD2<Float>(horizontal.width, vertical.height)
                    quad.color = inactiveFg
                    quad.alpha = isActive ? 0.4 : 0.15
                    guideQuads.append(quad)
                }
            } else if let guideRows = guideData.rows {
                guideQuads.reserveCapacity(guideData.guideCols.count * guideRows.count)
                let motion = foldMotion?.windowId == surface.windowId ? foldMotion : nil
                for guideRow in guideRows {
                    let lineY = CoreTextMetalRenderer.viewportLocalRowY(
                        localRow: guideRow.presentationRow, origin: guideTopY - guideScrollOffsetY,
                        cellHeight: displayCellH, scale: scale, motion: motion
                    )
                    let rowBottomY = motion?.clipBottomPx(
                        row: guideRow.presentationRow, originPx: guideTopY - guideScrollOffsetY, pitchPx: lineCellH, paneBottom: guideBottomY
                    ) ?? guideBottomY
                    for col in guideData.guideCols {
                        let guideLevel = col / tabW
                        // Strict < so guides appear only in whitespace, not at the text-start column.
                        guard guideLevel < guideRow.level else { continue }
                        let guideX = windowContentColOffset - guideScrollOffsetX + Float(col) * cellW * scale
                        guard let vertical = CoreTextMetalRenderer.clipVerticalQuad(y: lineY, height: lineCellH, top: guideTopY, bottom: rowBottomY),
                              let horizontal = CoreTextMetalRenderer.clipHorizontalRect(x: guideX, width: 1.0 * scale, left: windowContentColOffset, right: textRightPx) else { continue }
                        let isActive = col == guideData.activeGuideCol
                        var quad = QuadGPU()
                        quad.position = SIMD2<Float>(horizontal.x, vertical.y)
                        quad.size = SIMD2<Float>(horizontal.width, vertical.height)
                        quad.color = inactiveFg
                        quad.alpha = isActive ? 0.4 : 0.15
                        guideQuads.append(quad)
                    }
                }
            }

            if !guideQuads.isEmpty {
                encoder.setRenderPipelineState(bgPipeline)
                drawQuadBatches(guideQuads, buffer: candidateQuadBuffer,
                                                writeOffset: &quadWriteOffset,
                                                encoder: encoder, uniforms: &uniforms)
            }
        }



        // Pass 1.5: Semantic overlay quads (search matches, selection).
        if !semanticOverlayQuads.isEmpty {
            encoder.setRenderPipelineState(bgPipeline)
            drawQuadBatches(semanticOverlayQuads, buffer: candidateQuadBuffer,
                            writeOffset: &quadWriteOffset,
                            encoder: encoder, uniforms: &uniforms)
        }

        // Pass 1.6: Closed folds' capsules.
        if !foldCapsuleQuads.isEmpty {
            encoder.setRenderPipelineState(bgPipeline)
            drawQuadBatches(foldCapsuleQuads, buffer: candidateQuadBuffer,
                            writeOffset: &quadWriteOffset,
                            encoder: encoder, uniforms: &uniforms)
        }
        if !inlineObjectQuads.isEmpty {
            encoder.setRenderPipelineState(bgPipeline)
            drawQuadBatches(inlineObjectQuads, buffer: candidateQuadBuffer,
                            writeOffset: &quadWriteOffset,
                            encoder: encoder, uniforms: &uniforms)
        }
    }

    /// Paints the native preedit without shifting any committed glyphs or touching text hit tests.
    func encodeMarkedText(
        _ marked: MarkedEditorText, at caret: RenderCursor, in ctx: RenderPassEncodingContext,
        background: SIMD3<Float>, textYOffset: Float, uniforms: inout CTUniformsGPU,
        metrics: inout FrameMetrics
    ) {
        guard let surface = ctx.cursorSurface else { return }
        let offset = Self.presentationScrollOffset(
            scrollLeft: surface.content.scrollLeft,
            scrollOffsetPx: Self.smoothScrollOffset(for: caret.windowId, targetWindowId: ctx.scrollTargetWindowId,
                                                   scrollOffsetPx: ctx.smoothScrollOffsetPx)
        )
        let horizontal = Self.textHorizontalBounds(
            geometry: surface.paneGeometry, gutter: surface.renderGutter, frameCols: ctx.frameState.cols,
            cellW: ctx.cellW, scale: ctx.scale, gutterLeftMarginPx: ctx.caretGutterLeftMarginPx,
            gutterPaddingPx: ctx.caretGutterPaddingPx, viewportWidth: Float(ctx.sourceClipExtentPx.width)
        )
        guard let vertical = Self.paneVerticalBounds(
            surface: surface, frameState: ctx.frameState, metadata: ctx.metadata,
            cellW: ctx.cellW, displayCellH: ctx.displayCellH, scale: ctx.scale, viewportSize: ctx.sourceClipExtentPx
        ) else { return }
        let x = Self.snapToPixel(caret.x - offset.x)
        let y = Self.snapToPixel(caret.y - offset.y + ctx.cursorFoldShiftPx)
        let bottom = min(vertical.bottom, ctx.cursorFoldClipBottomPx - offset.y)
        guard x < horizontal.x + horizontal.width,
              let row = Self.clipVerticalQuad(y: y, height: ctx.displayCellH * ctx.scale, top: vertical.top, bottom: bottom),
              let entry = ctx.candidateWindowRenderer.renderMarkedText(marked, atlas: ctx.candidateAtlas, metrics: &metrics),
              let texture = ctx.candidateAtlas.texture else { return }

        let width = Float(entry.pixelWidth)
        let height = Float(entry.pixelHeight)
        let glyphY = Self.snapToPixel(y + textYOffset)
        let uv = ctx.candidateAtlas.uvForSlot(entry.slotIndex, pixelWidth: entry.pixelWidth)
        guard var glyph = Self.clippedHorizontalLineGPU(
            x: x, y: glyphY, width: width, height: height, uvOrigin: uv.0, uvSize: uv.1,
            clipLeft: horizontal.x, clipRight: horizontal.x + horizontal.width
        ), let ink = Self.clipVerticalQuad(y: glyphY, height: height, top: vertical.top, bottom: bottom) else { return }

        var paper = QuadGPU()
        paper.position = SIMD2<Float>(glyph.position.x, row.y)
        paper.size = SIMD2<Float>(glyph.size.x, row.height)
        paper.color = background
        glyph.position.y = ink.y
        glyph.size.y = ink.height
        glyph.uvOrigin.y += glyph.uvSize.y * (ink.y - glyphY) / height
        glyph.uvSize.y *= ink.height / height
        if let transform = ctx.caretTransform {
            Self.placePromptQuad(&paper, transform: transform, scale: ctx.scale)
            Self.placePromptLine(&glyph, transform: transform, scale: ctx.scale)
        }

        let encoder = ctx.encoder
        var params = BgParamsGPU(scale: ctx.scale)
        encoder.setRenderPipelineState(bgPipeline)
        encoder.setVertexBytes(&paper, length: MemoryLayout<QuadGPU>.stride, index: 0)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<CTUniformsGPU>.size, index: 1)
        encoder.setFragmentBytes(&params, length: MemoryLayout<BgParamsGPU>.size, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: 1)

        encoder.setRenderPipelineState(linePipeline)
        encoder.setVertexBytes(&glyph, length: MemoryLayout<LineGPU>.stride, index: 0)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: 1)
    }

    func encodeCursorAndChromePasses(
        _ ctx: RenderPassEncodingContext,
        buffers: RenderPassBuffers,
        uniforms: inout CTUniformsGPU,
        defaultBgParams: inout BgParamsGPU,
        quadWriteOffset: inout Int,
        frameMetrics: inout FrameMetrics
    ) {
        let encoder = ctx.encoder
        let candidateAtlas = ctx.candidateAtlas
        let candidateInstanceBuffer = ctx.candidateInstanceBuffer
        let candidateQuadBuffer = ctx.candidateQuadBuffer
        let gutterChromeQuads = ctx.gutterChromeQuads
        let surfaces = ctx.surfaces
        let frameState = ctx.frameState
        let metadata = ctx.metadata
        let themeColors = ctx.themeColors
        let cellW = ctx.cellW
        let displayCellH = ctx.displayCellH
        let scale = ctx.scale
        let sourceClipExtentPx = ctx.sourceClipExtentPx
        let gutterLeftMarginPx = ctx.gutterLeftMarginPx
        let gutterPaddingPx = ctx.gutterPaddingPx
        let scrollTargetWindowId = ctx.scrollTargetWindowId
        let smoothScrollOffsetPx = ctx.smoothScrollOffsetPx
        let cursorBlinkVisible = ctx.cursorBlinkVisible
        let renderCursor = ctx.renderCursor
        let cursorSurface = ctx.cursorSurface
        let caretTransform = ctx.caretTransform
        let caretGutterLeftMarginPx = ctx.caretGutterLeftMarginPx
        let caretGutterPaddingPx = ctx.caretGutterPaddingPx
        let cursorFoldShiftPx = ctx.cursorFoldShiftPx
        let cursorFoldClipBottomPx = ctx.cursorFoldClipBottomPx

        let lineInstances = buffers.lineInstances
        let gutterMarkInstances = buffers.gutterMarkInstances
        let gutterMarkQuads = buffers.gutterMarkQuads
        let textMarkQuads = buffers.textMarkQuads
        let blockCursorFillsObject = buffers.blockCursorFillsObject

        if let renderCursor, cursorBlinkVisible, renderCursor.shape == .block, !blockCursorFillsObject {
            let cursorScrollLeft = cursorSurface?.content.scrollLeft ?? 0
            let cursorScrollOffsetPx = CoreTextMetalRenderer.presentationScrollOffset(
                scrollLeft: cursorScrollLeft,
                scrollOffsetPx: CoreTextMetalRenderer.smoothScrollOffset(
                    for: renderCursor.windowId,
                    targetWindowId: scrollTargetWindowId,
                    scrollOffsetPx: smoothScrollOffsetPx
                )
            )
            let isPromptCaret = renderCursor.windowId == 65_534
            let cursorWidth = CoreTextMetalRenderer.snapToPixel(
                isPromptCaret ? (ctx.promptBlockCursorWidthPx ?? 7.5 * scale) : (cellW * scale)
            )
            let cursorHeight = CoreTextMetalRenderer.snapToPixel(
                isPromptCaret ? (min(displayCellH, Float(ConversationMetrics.proseLineHeight)) * scale) : (displayCellH * scale)
            )
            let promptOffsetY = isPromptCaret ? CoreTextMetalRenderer.snapToPixel((displayCellH * scale - cursorHeight) * 0.5) : 0
            let cursorX = renderCursor.x - cursorScrollOffsetPx.x
            let cursorY = renderCursor.y - cursorScrollOffsetPx.y + cursorFoldShiftPx + promptOffsetY
            var cursorQuad = QuadGPU()
            let cursorWindowBounds: (x: Float, width: Float)?
            if let caretTransform {
                let clip = caretTransform.sourceClip
                cursorWindowBounds = (Float(clip.minX) * scale, Float(clip.width) * scale)
            } else {
                cursorWindowBounds = cursorSurface.map { surface in
                    CoreTextMetalRenderer.textHorizontalBounds(
                        geometry: surface.paneGeometry,
                        gutter: surface.renderGutter,
                        frameCols: frameState.cols,
                        cellW: cellW,
                        scale: scale,
                        gutterLeftMarginPx: caretGutterLeftMarginPx,
                        gutterPaddingPx: caretGutterPaddingPx,
                        viewportWidth: Float(sourceClipExtentPx.width)
                    )
                }
            }
            let cursorBounds = cursorSurface.flatMap { surface in
                CoreTextMetalRenderer.paneVerticalBounds(
                    surface: surface,
                    frameState: frameState,
                    metadata: metadata,
                    cellW: cellW,
                    displayCellH: displayCellH,
                    scale: scale,
                    viewportSize: sourceClipExtentPx
                )
            }
            var shouldDrawCursor = true
            if let cursorWindowBounds, let cursorBounds {
                if let horizontal = CoreTextMetalRenderer.clipHorizontalRect(x: cursorX, width: cursorWidth, left: cursorWindowBounds.x, right: cursorWindowBounds.x + cursorWindowBounds.width), let clipped = CoreTextMetalRenderer.clipVerticalQuad(y: cursorY, height: cursorHeight, top: cursorBounds.top, bottom: min(cursorBounds.bottom, cursorFoldClipBottomPx - cursorScrollOffsetPx.y)) {
                    cursorQuad.position = SIMD2<Float>(CoreTextMetalRenderer.snapToPixel(horizontal.x), CoreTextMetalRenderer.snapToPixel(clipped.y))
                    cursorQuad.size = SIMD2<Float>(CoreTextMetalRenderer.snapToPixel(horizontal.width), CoreTextMetalRenderer.snapToPixel(clipped.height))
                } else {
                    shouldDrawCursor = false
                }
            } else {
                cursorQuad.position = SIMD2<Float>(CoreTextMetalRenderer.snapToPixel(cursorX), CoreTextMetalRenderer.snapToPixel(cursorY))
                cursorQuad.size = SIMD2<Float>(cursorWidth, cursorHeight)
            }
            cursorQuad.color = cursorColor
            cursorQuad.alpha = 1.0

            if shouldDrawCursor {
                if let caretTransform {
                    Self.placePromptQuad(&cursorQuad, transform: caretTransform, scale: scale)
                }
                var cursorBgParams = BgParamsGPU(cornerRadius: 0.0)
                encoder.setRenderPipelineState(bgPipeline)
                encoder.setVertexBytes(&cursorQuad, length: MemoryLayout<QuadGPU>.stride, index: 0)
                encoder.setVertexBytes(&uniforms, length: MemoryLayout<CTUniformsGPU>.size, index: 1)
                encoder.setFragmentBytes(&cursorBgParams, length: MemoryLayout<BgParamsGPU>.size, index: 0)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: 1)
            }

            // Restore default (no rounding) for subsequent draws.
            encoder.setFragmentBytes(&defaultBgParams, length: MemoryLayout<BgParamsGPU>.size, index: 0)
        }


        // Pass 3: Line textures — one instanced draw call with the atlas texture.
        if let atlasTexture = candidateAtlas.texture, let buffer = candidateInstanceBuffer {
            drawLineTextures(lineInstances, in: buffer, byteOffset: 0,
                             texture: atlasTexture, encoder: encoder, uniforms: &uniforms)
        }

        // Pass 3.5: Text marks drawn after the block caret and glyphs.
        // Diagnostics stay below the glyphs; the exact hover source marks their top edge.
        if !textMarkQuads.isEmpty {
            encoder.setRenderPipelineState(bgPipeline)
            drawQuadBatches(textMarkQuads, buffer: candidateQuadBuffer,
                                            writeOffset: &quadWriteOffset,
                                            encoder: encoder, uniforms: &uniforms)
        }

        // Pass 4/5: Gutter gap fills and separator lines.
        if !gutterChromeQuads.isEmpty {
            encoder.setRenderPipelineState(bgPipeline)
            drawQuadBatches(gutterChromeQuads, buffer: candidateQuadBuffer,
                                            writeOffset: &quadWriteOffset,
                                            encoder: encoder, uniforms: &uniforms)
        }

        // Paint marks over the opaque gutter gap, which intentionally still masks text overflow.
        if !gutterMarkQuads.isEmpty {
            encoder.setRenderPipelineState(bgPipeline)
            drawQuadBatches(gutterMarkQuads, buffer: candidateQuadBuffer,
                            writeOffset: &quadWriteOffset, encoder: encoder, uniforms: &uniforms)
        }
        if let atlasTexture = candidateAtlas.texture, let buffer = candidateInstanceBuffer {
            drawLineTextures(gutterMarkInstances, in: buffer,
                             byteOffset: lineInstances.count * MemoryLayout<LineGPU>.stride,
                             texture: atlasTexture, encoder: encoder, uniforms: &uniforms)
        }

        // Pass 5.5: Split separators are geometry only.
        if metadata.splitBorderColor != 0 {
            let sepColor = colorFromU24(metadata.splitBorderColor, default: SIMD3<Float>(0.3, 0.3, 0.3))

            // Vertical separators: 1px-wide lines spanning startRow..endRow cleanly through the 32 pt Jump Bar
            // so the vertical divider intersects the header's bottom hairline in an unbroken "+".
            for vert in metadata.verticalSeparators {
                let sepY = Float(vert.startRow) * displayCellH * scale
                let sepX = Float(vert.col) * cellW * scale
                let sepBottomY = Float(vert.endRow &+ 1) * displayCellH * scale
                let sepH = max(0, sepBottomY - sepY)
                guard sepH > 0 else { continue }

                var vertQuad = QuadGPU()
                vertQuad.position = SIMD2<Float>(sepX, sepY)
                vertQuad.size = SIMD2<Float>(1.0, sepH)
                vertQuad.color = sepColor
                vertQuad.alpha = 1.0

                encoder.setRenderPipelineState(bgPipeline)
                encoder.setVertexBytes(&vertQuad, length: MemoryLayout<QuadGPU>.stride, index: 0)
                encoder.setVertexBytes(&uniforms, length: MemoryLayout<CTUniformsGPU>.size, index: 1)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: 1)
            }

            // Horizontal separators: 1px-high line positioned flush above splitY so SwiftUI split headers starting at splitY never clip it.
            for horiz in metadata.horizontalSeparators {
                let hY = Float(horiz.row) * displayCellH * scale + (displayCellH * scale * 0.5) - 1.0
                let hX = Float(horiz.col) * cellW * scale
                let hW = Float(horiz.width) * cellW * scale

                // Line spanning the separator's reserved width.
                var horizQuad = QuadGPU()
                horizQuad.position = SIMD2<Float>(hX, hY)
                horizQuad.size = SIMD2<Float>(hW, 1.0)
                horizQuad.color = sepColor
                horizQuad.alpha = 1.0

                encoder.setRenderPipelineState(bgPipeline)
                encoder.setVertexBytes(&horizQuad, length: MemoryLayout<QuadGPU>.stride, index: 0)
                encoder.setVertexBytes(&uniforms, length: MemoryLayout<CTUniformsGPU>.size, index: 1)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: 1)
            }
        }

        // Pass 6: Cursor overlay for beam and underline shapes.
        // Block cursor is drawn in pass 2 (before text) so text shows on top.
        // Beam and underline are drawn AFTER text so they overlay it.
        if let renderCursor, cursorBlinkVisible, renderCursor.shape != .block {
            let cursorScrollLeft = cursorSurface?.content.scrollLeft ?? 0
            let cursorScrollOffsetPx = CoreTextMetalRenderer.presentationScrollOffset(
                scrollLeft: cursorScrollLeft,
                scrollOffsetPx: CoreTextMetalRenderer.smoothScrollOffset(
                    for: renderCursor.windowId,
                    targetWindowId: scrollTargetWindowId,
                    scrollOffsetPx: smoothScrollOffsetPx
                )
            )
            let cursorX = renderCursor.x - cursorScrollOffsetPx.x
            let cursorY = renderCursor.y - cursorScrollOffsetPx.y + cursorFoldShiftPx
            let cursorWindowBounds: (x: Float, width: Float)?
            if let caretTransform {
                let clip = caretTransform.sourceClip
                cursorWindowBounds = (Float(clip.minX) * scale, Float(clip.width) * scale)
            } else {
                cursorWindowBounds = cursorSurface.map { surface in
                    CoreTextMetalRenderer.textHorizontalBounds(
                        geometry: surface.paneGeometry,
                        gutter: surface.renderGutter,
                        frameCols: frameState.cols,
                        cellW: cellW,
                        scale: scale,
                        gutterLeftMarginPx: caretGutterLeftMarginPx,
                        gutterPaddingPx: caretGutterPaddingPx,
                        viewportWidth: Float(sourceClipExtentPx.width)
                    )
                }
            }
            var cursorQuad = QuadGPU()
            cursorQuad.color = cursorColor
            cursorQuad.alpha = 1.0
            var shouldDrawCursor = true

            let cursorBounds = cursorSurface.flatMap { surface in
                CoreTextMetalRenderer.paneVerticalBounds(
                    surface: surface,
                    frameState: frameState,
                    metadata: metadata,
                    cellW: cellW,
                    displayCellH: displayCellH,
                    scale: scale,
                    viewportSize: sourceClipExtentPx
                )
            }

            switch renderCursor.shape {
            case .block:
                break  // Handled in pass 2.

            case .beam:
                let isPromptCaret = renderCursor.windowId == 65_534
                let beamWidth: Float = 2.0 * scale
                let beamHeight = CoreTextMetalRenderer.snapToPixel(
                    isPromptCaret ? (min(displayCellH, Float(ConversationMetrics.proseLineHeight)) * scale) : (displayCellH * scale)
                )
                let beamY = isPromptCaret ? (cursorY + CoreTextMetalRenderer.snapToPixel((displayCellH * scale - beamHeight) * 0.5)) : cursorY
                if let cursorWindowBounds, let cursorBounds {
                    if let horizontal = CoreTextMetalRenderer.clipHorizontalRect(x: cursorX, width: beamWidth, left: cursorWindowBounds.x, right: cursorWindowBounds.x + cursorWindowBounds.width), let clipped = CoreTextMetalRenderer.clipVerticalQuad(y: beamY, height: beamHeight, top: cursorBounds.top, bottom: min(cursorBounds.bottom, cursorFoldClipBottomPx - cursorScrollOffsetPx.y)) {
                        cursorQuad.position = SIMD2<Float>(CoreTextMetalRenderer.snapToPixel(horizontal.x), CoreTextMetalRenderer.snapToPixel(clipped.y))
                        cursorQuad.size = SIMD2<Float>(CoreTextMetalRenderer.snapToPixel(horizontal.width), CoreTextMetalRenderer.snapToPixel(clipped.height))
                    } else {
                        shouldDrawCursor = false
                    }
                } else {
                    cursorQuad.position = SIMD2<Float>(CoreTextMetalRenderer.snapToPixel(cursorX), CoreTextMetalRenderer.snapToPixel(beamY))
                    cursorQuad.size = SIMD2<Float>(CoreTextMetalRenderer.snapToPixel(beamWidth), beamHeight)
                }

            case .underline:
                let ulHeight: Float = 2.0 * scale
                let cellBottom = cursorY + displayCellH * scale
                if let cursorWindowBounds, let cursorBounds {
                    if let horizontal = CoreTextMetalRenderer.clipHorizontalRect(x: cursorX, width: cellW * scale, left: cursorWindowBounds.x, right: cursorWindowBounds.x + cursorWindowBounds.width), let clipped = CoreTextMetalRenderer.clipVerticalQuad(y: cellBottom - ulHeight, height: ulHeight, top: cursorBounds.top, bottom: min(cursorBounds.bottom, cursorFoldClipBottomPx - cursorScrollOffsetPx.y)) {
                        cursorQuad.position = SIMD2<Float>(CoreTextMetalRenderer.snapToPixel(horizontal.x), CoreTextMetalRenderer.snapToPixel(clipped.y))
                        cursorQuad.size = SIMD2<Float>(CoreTextMetalRenderer.snapToPixel(horizontal.width), CoreTextMetalRenderer.snapToPixel(clipped.height))
                    } else {
                        shouldDrawCursor = false
                    }
                } else {
                    cursorQuad.position = SIMD2<Float>(CoreTextMetalRenderer.snapToPixel(cursorX), CoreTextMetalRenderer.snapToPixel(cellBottom - ulHeight))
                    cursorQuad.size = SIMD2<Float>(CoreTextMetalRenderer.snapToPixel(cellW * scale), CoreTextMetalRenderer.snapToPixel(ulHeight))
                }
            }

            if shouldDrawCursor {
                if let caretTransform {
                    Self.placePromptQuad(&cursorQuad, transform: caretTransform, scale: scale)
                }
                encoder.setRenderPipelineState(bgPipeline)
                encoder.setVertexBytes(&cursorQuad, length: MemoryLayout<QuadGPU>.stride, index: 0)
                encoder.setVertexBytes(&uniforms, length: MemoryLayout<CTUniformsGPU>.size, index: 1)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: 1)
            }
        }


    }

    func encodeScrollIndicatorPass(
        _ ctx: RenderPassEncodingContext,
        uniforms: inout CTUniformsGPU
    ) {
        let encoder = ctx.encoder
        let frameState = ctx.frameState
        let activeSurface = ctx.activeSurface
        let displayCellH = ctx.displayCellH
        let scale = ctx.scale
        let viewportSize = ctx.viewportSize
        let presentationWindowId = ctx.presentationWindowId
        let scrollOffset = ctx.scrollOffset
        let defaultBg = ctx.defaultBg

        // Pass 7: Scroll indicator (overlay scrollbar).
        // A thin rect on the right edge showing viewport position within the document.
        // Only shown when the document is taller than the viewport.
        let localTransform = presentationWindowId.map {
            EditorLocalPresentationTransform(
                windowId: $0,
                offset: CGPoint(x: CGFloat(scrollOffset.x), y: CGFloat(scrollOffset.y))
            )
        }
        let scrollSurface = activeSurface?.windowId == 65534 ? nil : activeSurface
        let fullViewportPt = CGRect(
            x: 0,
            y: 0,
            width: viewportSize.width / CGFloat(scale),
            height: viewportSize.height / CGFloat(scale)
        )
        let contentBoundsPt: CGRect = if let scrollSurface, scrollSurface.content.fileIdentity?.showsLabel == true {
            Self.paneContentBoundsPt(
                surface: scrollSurface,
                frameCols: frameState.cols,
                frameRows: frameState.rows,
                metadata: ctx.metadata,
                cellW: ctx.cellW,
                displayCellH: displayCellH,
                viewportSizePx: viewportSize,
                scale: scale
            ).contentFrame
        } else {
            fullViewportPt
        }
        let trackTopPx = Float(contentBoundsPt.minY) * scale
        let trackHeightPt = contentBoundsPt.height
        let trackHeightPx = Float(trackHeightPt) * scale
        let scrollMetrics = scrollSurface.flatMap {
            EditorScrollTrack.metrics(
                surface: $0, localTransform: localTransform,
                rowPitch: CGFloat(displayCellH)
            )
        }

        // The diagnostic overview stays on the track while the thumb fades, so the file's problems are always in view.
        var overviewQuads: [QuadGPU] = []
        if let scrollMetrics, scrollMetrics.canScroll, let surface = scrollSurface,
           let overview = surface.renderGutter.diagnosticOverview {
            let viewHeight = trackHeightPt
            let content = surface.content
            let key = EditorScrollTrack.OverviewPlacementKey(
                windowId: surface.windowId, revision: overview.revision, metrics: scrollMetrics,
                viewHeight: viewHeight, content: content
            )
            let marks: [EditorScrollTrack.OverviewMark]
            if let placed = overviewPlacement, placed.key == key {
                marks = placed.marks
            } else {
                marks = EditorScrollTrack.overviewMarks(overview, viewHeight: viewHeight, metrics: scrollMetrics) {
                    EditorScrollTrack.trackPosition(ofSourceLine: $0, in: content, metrics: scrollMetrics)
                }
                overviewPlacement = (key, marks)
            }
            let colors = frameState.gutterColors
            let markWidth: Float = 6.0 * scale
            let markX = Float(viewportSize.width) - markWidth - 2.0 * scale
            overviewQuads = marks.map { mark in
                // The same severity roles and weights as the underlines in the text.
                let (tone, alpha): (UInt32, Float) = switch mark.severity {
                case .error: (colors.errorFg, 1)
                case .warning: (colors.warningFg, 0.7)
                case .info, .hint: (colors.hintFg, 0.55)
                }
                var quad = QuadGPU()
                quad.position = SIMD2<Float>(markX, trackTopPx + Float(mark.y) * scale)
                quad.size = SIMD2<Float>(markWidth, Float(EditorScrollTrack.overviewMarkHeight) * scale)
                quad.color = colorFromU24(tone, default: .zero)
                quad.alpha = alpha
                quad.paint = QuadPaint.capsule.rawValue
                return quad
            }
        }

        if let scrollMetrics,
           let thumb = EditorScrollTrack.thumb(
               viewHeight: trackHeightPt,
               metrics: scrollMetrics
           ),
           scrollIndicatorAlpha > 0 {
            let indicatorWidth: Float = 6.0 * scale
            let indicatorMargin: Float = 2.0 * scale
            let trackHeight = trackHeightPx

            let thumbHeight = Float(thumb.height) * scale
            let thumbY = trackTopPx + Float(thumb.y) * scale

            let thumbX = Float(viewportSize.width) - indicatorWidth - indicatorMargin

            var trackQuad = QuadGPU()
            trackQuad.position = SIMD2<Float>(thumbX - indicatorMargin, trackTopPx)
            trackQuad.size = SIMD2<Float>(indicatorWidth + indicatorMargin * 2, trackHeight)
            trackQuad.color = defaultBg
            trackQuad.alpha = scrollIndicatorAlpha

            encoder.setRenderPipelineState(bgPipeline)
            encoder.setVertexBytes(&trackQuad, length: MemoryLayout<QuadGPU>.stride, index: 0)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<CTUniformsGPU>.size, index: 1)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: 1)
            drawOverview(overviewQuads, encoder: encoder, uniforms: &uniforms)

            var scrollQuad = QuadGPU()
            scrollQuad.position = SIMD2<Float>(thumbX, thumbY)
            scrollQuad.size = SIMD2<Float>(indicatorWidth, thumbHeight)
            // Use gutter fg color at reduced alpha for the indicator.
            scrollQuad.color = colorFromU24(frameState.scrollIndicatorColor, default: SIMD3<Float>(0.4, 0.4, 0.4))
            scrollQuad.alpha = 0.4 * scrollIndicatorAlpha
            scrollQuad.paint = QuadPaint.capsule.rawValue

            encoder.setVertexBytes(&scrollQuad, length: MemoryLayout<QuadGPU>.stride, index: 0)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<CTUniformsGPU>.size, index: 1)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: 1)
        } else {
            // With the thumb faded out the marks stand alone on the track.
            drawOverview(overviewQuads, encoder: encoder, uniforms: &uniforms)
        }


    }
}
