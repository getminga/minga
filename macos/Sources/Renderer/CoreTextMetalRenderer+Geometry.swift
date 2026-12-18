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
    package nonisolated static func smoothScrollOffset(for windowId: UInt16?, targetWindowId: UInt16?, scrollOffsetPx: SIMD2<Float>) -> SIMD2<Float> {
        guard let windowId, let targetWindowId, windowId == targetWindowId else { return .zero }
        return scrollOffsetPx
    }

    package nonisolated static func presentationScrollOffset(scrollLeft: UInt16, scrollOffsetPx: SIMD2<Float>) -> SIMD2<Float> {
        let x = scrollLeft == 0 && scrollOffsetPx.x < 0 ? 0 : scrollOffsetPx.x
        return SIMD2<Float>(x, scrollOffsetPx.y)
    }

    nonisolated static func scrollOverscanBefore(_ presentation: GUIScrollPresentation?) -> Int {
        guard let presentation, presentation.visibleStartLine > presentation.overscanStartLine else { return 0 }
        return Int(presentation.visibleStartLine - presentation.overscanStartLine)
    }

    /// Visible rows a local scroll may move up before the committed origin: the origin's visible rank.
    package nonisolated static func presentationOverscanBeforeRows(_ content: CommittedWindow) -> Int {
        content.presentationRowOrigin
    }

    nonisolated static func presentationPayloadOverscanBeforeRows(rows: [GUIVisualRow], scrollPresentation: GUIScrollPresentation?) -> Int {
        guard let scrollPresentation else { return 0 }
        let anchor = lowerBound(rows: rows, bufferLine: scrollPresentation.anchorTop)
        let anchoredVisualOrigin = min(anchor + Int(scrollPresentation.anchorVisualRowOffset), rows.count)
        if anchoredVisualOrigin < rows.count { return anchoredVisualOrigin }
        let visible = lowerBound(rows: rows, bufferLine: scrollPresentation.visibleStartLine)
        return visible < rows.count ? visible : scrollOverscanBefore(scrollPresentation)
    }

    private nonisolated static func lowerBound(rows: [GUIVisualRow], bufferLine: UInt32) -> Int {
        var low = 0
        var high = rows.count
        while low < high {
            let middle = (low + high) / 2
            if rows[middle].bufLine < bufferLine { low = middle + 1 } else { high = middle }
        }
        return low
    }

    package nonisolated static func paneContentBoundsPt(
        surface: PresentedWindowSurface,
        frameCols: UInt16,
        frameRows: UInt16,
        metadata: EditorSnapshotMetadata,
        cellW: Float,
        displayCellH: Float,
        viewportSizePx: CGSize,
        scale: Float
    ) -> (paneFrame: CGRect, headerFrame: CGRect?, contentFrame: CGRect) {
        let hasHeader = surface.content.fileIdentity?.showsLabel == true
        let s = max(CGFloat(scale), 1)
        let cw = CGFloat(cellW)
        let rp = CGFloat(displayCellH)
        let vp = CGSize(width: viewportSizePx.width / s, height: viewportSizePx.height / s)
        if frameCols > 0, frameRows > 0, vp.width > 0, vp.height > 0, surface.paneGeometry.totalRect.height > 0 {
            let geo = ConversationPaneGeometry(
                cellWidth: cw,
                rowPitch: rp,
                columns: frameCols,
                rows: frameRows,
                verticalSeparators: metadata.verticalSeparators,
                horizontalSeparators: metadata.horizontalSeparators
            )
            let paneFrame = geo.frame(for: surface.paneGeometry.totalRect, viewport: vp, displayScale: s)
            let split = geo.splitHeaderFrames(for: paneFrame, hasHeader: hasHeader)
            return (paneFrame, split.headerFrame, split.contentFrame)
        }
        let headerH: CGFloat = hasHeader ? PaneHeaderMetrics.height : 0
        let total = surface.paneGeometry.totalRect
        let top = CGFloat(surface.paneGeometry.textRect.row) * rp
        let paneFrame = CGRect(
            x: CGFloat(total.col) * cw,
            y: top,
            width: CGFloat(total.width) * cw,
            height: CGFloat(total.height) * rp
        )
        let bodyOffset = total.row == surface.paneGeometry.textRect.row ? headerH : 0
        let bodyTop = top + bodyOffset
        let contentFrame = CGRect(
            x: paneFrame.minX,
            y: bodyTop,
            width: paneFrame.width,
            height: max(0, paneFrame.maxY - bodyTop)
        )
        let headerFrame = hasHeader
            ? CGRect(x: paneFrame.minX, y: paneFrame.minY, width: paneFrame.width, height: min(headerH, paneFrame.height))
            : nil
        return (paneFrame, headerFrame, contentFrame)
    }

    package nonisolated static func gutterChromeRects(
        frameState: FrameState,
        metadata: EditorSnapshotMetadata = .empty,
        surfaces: [PresentedWindowSurface],
        cellW: Float,
        cellH: Float,
        scale: Float,
        gutterLeftMarginPx: Float,
        gutterPaddingPx: Float,
        viewportHeight: Float,
        viewportWidth: Float = 0
    ) -> (leftFills: [(x: Float, y: Float, width: Float, height: Float)], rightFills: [(x: Float, y: Float, width: Float, height: Float)], separators: [(x: Float, y: Float, width: Float, height: Float)]) {
        guard gutterLeftMarginPx > 0 || gutterPaddingPx > 0 || frameState.gutterSeparatorColor != 0 else { return ([], [], []) }
        var leftFills: [(x: Float, y: Float, width: Float, height: Float)] = []
        var rightFills: [(x: Float, y: Float, width: Float, height: Float)] = []
        var separators: [(x: Float, y: Float, width: Float, height: Float)] = []

        if !surfaces.isEmpty {
            let vpPx = CGSize(width: CGFloat(viewportWidth), height: CGFloat(viewportHeight))
            for surface in surfaces.sorted(by: { $0.windowId < $1.windowId }) {
                let gutter = surface.renderGutter
                let gutterWidthCols = Int(gutter.lineNumberWidth) + Int(gutter.signColWidth)
                guard gutterWidthCols > 0 else { continue }
                let top: Float
                let height: Float
                if viewportWidth > 0 {
                    let bounds = paneContentBoundsPt(
                        surface: surface,
                        frameCols: frameState.cols,
                        frameRows: frameState.rows,
                        metadata: metadata,
                        cellW: cellW,
                        displayCellH: cellH,
                        viewportSizePx: vpPx,
                        scale: scale
                    )
                    top = Float(bounds.contentFrame.minY) * scale
                    height = Float(bounds.contentFrame.height) * scale
                } else {
                    top = Float(gutter.contentRow) * cellH * scale
                    height = Float(gutter.contentHeight) * cellH * scale
                }
                guard let vertical = clipVerticalQuad(y: top, height: height, top: 0, bottom: viewportHeight) else { continue }
                let gutterLeftX = Float(gutter.contentCol) * cellW * scale
                if gutterLeftMarginPx > 0 {
                    leftFills.append((x: gutterLeftX, y: vertical.y, width: gutterLeftMarginPx, height: vertical.height))
                }
                let gutterRightX = Float(Int(gutter.contentCol) + gutterWidthCols) * cellW * scale + gutterLeftMarginPx
                if gutterPaddingPx > 0 {
                    rightFills.append((x: gutterRightX, y: vertical.y, width: gutterPaddingPx, height: vertical.height))
                }
                if frameState.gutterSeparatorColor != 0 {
                    separators.append((x: gutterRightX + gutterPaddingPx * 0.5, y: vertical.y, width: 1.0, height: vertical.height))
                }
            }
            return (leftFills, rightFills, separators)
        }

        guard metadata.gutterCol > 0 else { return ([], [], []) }
        if gutterLeftMarginPx > 0 {
            leftFills.append((x: 0, y: 0, width: gutterLeftMarginPx, height: viewportHeight))
        }
        if gutterPaddingPx > 0 {
            rightFills.append((x: Float(metadata.gutterCol) * cellW * scale + gutterLeftMarginPx, y: 0, width: gutterPaddingPx, height: viewportHeight))
        }
        if frameState.gutterSeparatorColor != 0 {
            let gutterRightX = Float(metadata.gutterCol) * cellW * scale + gutterLeftMarginPx
            separators.append((x: gutterRightX + gutterPaddingPx * 0.5, y: 0, width: 1.0, height: viewportHeight))
        }
        return (leftFills, rightFills, separators)
    }

    nonisolated static func gutterChromeQuads(
        frameState: FrameState,
        metadata: EditorSnapshotMetadata = .empty,
        surfaces: [PresentedWindowSurface],
        cellW: Float,
        cellH: Float,
        scale: Float,
        gutterLeftMarginPx: Float,
        gutterPaddingPx: Float,
        viewportHeight: Float,
        viewportWidth: Float = 0,
        defaultBg: SIMD3<Float>,
        separatorColor: SIMD3<Float>
    ) -> [QuadGPU] {
        let rects = gutterChromeRects(
            frameState: frameState,
            metadata: metadata,
            surfaces: surfaces,
            cellW: cellW,
            cellH: cellH,
            scale: scale,
            gutterLeftMarginPx: gutterLeftMarginPx,
            gutterPaddingPx: gutterPaddingPx,
            viewportHeight: viewportHeight,
            viewportWidth: viewportWidth
        )
        var quads: [QuadGPU] = []
        for rect in rects.leftFills + rects.rightFills {
            var quad = QuadGPU()
            quad.position = SIMD2<Float>(rect.x, rect.y)
            quad.size = SIMD2<Float>(rect.width, rect.height)
            quad.color = defaultBg
            quad.alpha = 1.0
            quads.append(quad)
        }
        for rect in rects.separators {
            var quad = QuadGPU()
            quad.position = SIMD2<Float>(rect.x, rect.y)
            quad.size = SIMD2<Float>(rect.width, rect.height)
            quad.color = separatorColor
            quad.alpha = 1.0
            quads.append(quad)
        }
        return quads
    }

    /// Converts a wire-contract viewport-local display row to its draw origin, moved by a fold in motion when there is one.
    package nonisolated static func viewportLocalRowY(
        localRow: Int,
        origin: Float,
        cellHeight: Float,
        scale: Float,
        motion: FoldMotionFrame? = nil
    ) -> Float {
        let pitch = cellHeight * scale
        return origin + Float(localRow) * pitch + (motion?.shiftPx(row: localRow, pitchPx: pitch) ?? 0)
    }

    /// The height of `row` a pointer can hit: its pitch, or for a fold row in motion only the part above the gap's bottom edge, which may be none.
    nonisolated static func presentedRowHitHeight(row: Int, pitch: Float, motion: FoldMotionFrame?) -> Float {
        guard let gapBelow = motion?.gapBottomBelowRowTopPx(row: row, pitchPx: pitch) else { return pitch }
        return min(pitch, max(gapBelow, 0))
    }

    package nonisolated static func committedVisibleRows(paneGeometry: GUIPaneGeometry?, gutter: CommittedGutter, fallback: Int) -> Int {
        if let paneGeometry {
            let rows = Int(paneGeometry.textRect.height)
            if rows > 0 { return rows }
        }
        if gutter.contentHeight > 0 {
            return Int(gutter.contentHeight)
        }
        return fallback
    }

    package nonisolated static func paneVerticalBounds(
        surface: PresentedWindowSurface,
        frameState: FrameState,
        metadata: EditorSnapshotMetadata,
        cellW: Float,
        displayCellH: Float,
        scale: Float,
        viewportSize: CGSize
    ) -> (top: Float, bottom: Float)? {
        let bounds = paneContentBoundsPt(
            surface: surface,
            frameCols: frameState.cols,
            frameRows: frameState.rows,
            metadata: metadata,
            cellW: cellW,
            displayCellH: displayCellH,
            viewportSizePx: viewportSize,
            scale: scale
        )
        let top = Float(bounds.contentFrame.minY) * scale
        let contentBottom = min(Float(bounds.contentFrame.maxY) * scale, Float(viewportSize.height))
        let rows = max(Int(surface.paneGeometry.textRect.height), 0)
        let rowBottom = top + Float(rows) * displayCellH * scale
        let bottom = min(rowBottom, contentBottom)
        return bottom > top ? (top, bottom) : nil
    }

    package nonisolated static func paneVerticalBounds(
        geometry: GUIPaneGeometry,
        displayCellH: Float,
        scale: Float,
        viewportHeight: Float
    ) -> (top: Float, bottom: Float)? {
        let top = Float(geometry.textRect.row) * displayCellH * scale
        let rows = max(Int(geometry.textRect.height), 0)
        let bottom = min(top + Float(rows) * displayCellH * scale, viewportHeight)
        return bottom > top ? (top, bottom) : nil
    }

    /// Vertical span (in device pixels) of a window's editor-background fill.
    ///
    /// Fills from the pane's top row down to its bottom. A pane whose bottom row
    /// reaches (or passes) the grid bottom owns the leftover strip down to the
    /// drawable edge, so the remainder below the last text row is painted the
    /// editor background instead of exposing the clear color. This covers both
    /// the raw-cell remainder (view height not a multiple of the cell height) and
    /// the effective-rows remainder (spaced rows * displayCellH < view height).
    /// Interior panes stop at their neighbor's top so split separators and the
    /// agent-panel edge have no band above them.
    ///
    /// - Parameters:
    ///   - paneTopRow: The pane's top text row in grid rows.
    ///   - paneRows: The pane's committed visible rows (spaced grid rows).
    ///   - totalRows: The editor grid's total spaced rows (`frameState.rows`).
    ///   - displayCellH: Spaced cell height in points (`cellH * lineSpacing`).
    ///   - scale: Backing scale factor.
    ///   - viewportHeight: Drawable height in device pixels.
    /// - Returns: The fill's `(top, bottom)` in device pixels, or nil when empty.
    package nonisolated static func windowBackgroundFillBounds(
        paneTopRow: Int,
        paneRows: Int,
        totalRows: Int,
        displayCellH: Float,
        scale: Float,
        viewportHeight: Float
    ) -> (top: Float, bottom: Float)? {
        let top = min(Float(max(paneTopRow, 0)) * displayCellH * scale, viewportHeight)
        let paneBottomRow = max(paneTopRow, 0) + max(paneRows, 0)
        let bottom: Float
        if paneBottomRow >= totalRows {
            // Bottom-most pane: absorb the remainder down to the drawable edge.
            bottom = viewportHeight
        } else {
            bottom = min(Float(paneBottomRow) * displayCellH * scale, viewportHeight)
        }
        guard bottom > top else { return nil }
        return (top, bottom)
    }

    nonisolated static func windowWidthCols(gutter: CommittedGutter, frameCols: UInt16) -> Int {
        if gutter.contentWidth > 0 {
            return Int(gutter.contentWidth)
        }

        return max(Int(frameCols) - Int(gutter.contentCol), 1)
    }

    package nonisolated static func visibleTextCols(
        geometry: GUIPaneGeometry?,
        gutter: CommittedGutter,
        frameCols: UInt16,
        cellW: Float,
        scale: Float,
        gutterLeftMarginPx: Float,
        gutterPaddingPx: Float
    ) -> Int {
        if let geometry {
            let cellWidthPx = max(cellW * scale, 1)
            let paddingCols = Int(ceil((gutterLeftMarginPx + gutterPaddingPx) / cellWidthPx))
            return max(Int(geometry.textRect.width) - paddingCols, 1)
        }

        let gutterCols = Int(gutter.lineNumberWidth) + Int(gutter.signColWidth)
        let availableCols = max(windowWidthCols(gutter: gutter, frameCols: frameCols) - gutterCols, 1)
        let cellWidthPx = max(cellW * scale, 1)
        let paddingCols = Int(ceil((gutterLeftMarginPx + gutterPaddingPx) / cellWidthPx))
        return max(availableCols - paddingCols, 1)
    }

    nonisolated static func windowHorizontalBounds(
        geometry: GUIPaneGeometry?,
        gutter: CommittedGutter,
        frameCols: UInt16,
        cellW: Float,
        scale: Float,
        viewportWidth: Float
    ) -> (x: Float, width: Float) {
        if let geometry {
            let left = Float(geometry.clipRect.col) * cellW * scale
            let right = min(left + Float(geometry.clipRect.width) * cellW * scale, viewportWidth)
            return (x: left, width: max(right - left, 0))
        }

        let left = Float(gutter.contentCol) * cellW * scale
        let right = min(left + Float(windowWidthCols(gutter: gutter, frameCols: frameCols)) * cellW * scale, viewportWidth)
        return (x: left, width: max(right - left, 0))
    }

    package nonisolated static func textHorizontalBounds(
        geometry: GUIPaneGeometry?,
        gutter: CommittedGutter,
        frameCols: UInt16,
        cellW: Float,
        scale: Float,
        gutterLeftMarginPx: Float,
        gutterPaddingPx: Float,
        viewportWidth: Float
    ) -> (x: Float, width: Float) {
        let windowBounds = windowHorizontalBounds(
            geometry: geometry,
            gutter: gutter,
            frameCols: frameCols,
            cellW: cellW,
            scale: scale,
            viewportWidth: viewportWidth
        )
        let fallbackTextCol = UInt16(Int(gutter.contentCol) + Int(gutter.lineNumberWidth) + Int(gutter.signColWidth))
        let textCol = Float(geometry?.textRect.col ?? fallbackTextCol)
        let left = max(windowBounds.x, textCol * cellW * scale + gutterLeftMarginPx + gutterPaddingPx)
        let right = windowBounds.x + windowBounds.width
        return (x: left, width: max(right - left, 0))
    }

    private static func promptBounds(
        _ position: SIMD2<Float>, size: SIMD2<Float>,
        transform: AgentPromptPresentationTransform, scale: Float
    ) -> (position: SIMD2<Float>, size: SIMD2<Float>, cropped: SIMD2<Float>) {
        let translated = position + SIMD2(Float(transform.offset.x) * scale, Float(transform.offset.y) * scale)
        let clip = transform.clip
        let left = SIMD2(Float(clip.minX) * scale, Float(clip.minY) * scale)
        let right = SIMD2(Float(clip.maxX) * scale, Float(clip.maxY) * scale)
        let start = SIMD2(max(translated.x, left.x), max(translated.y, left.y))
        let end = SIMD2(min(translated.x + size.x, right.x), min(translated.y + size.y, right.y))
        return (start, SIMD2(max(0, end.x - start.x), max(0, end.y - start.y)), start - translated)
    }

    static func placePromptQuad(_ quad: inout QuadGPU, transform: AgentPromptPresentationTransform, scale: Float) {
        let bounds = promptBounds(quad.position, size: quad.size, transform: transform, scale: scale)
        quad.paintOffset += bounds.cropped
        quad.position = bounds.position
        quad.size = bounds.size
    }

    static func placePromptLine(_ line: inout LineGPU, transform: AgentPromptPresentationTransform, scale: Float) {
        let bounds = promptBounds(line.position, size: line.size, transform: transform, scale: scale)
        guard line.size.x > 0, line.size.y > 0 else { return }
        line.uvOrigin += line.uvSize * (bounds.cropped / line.size)
        line.uvSize *= bounds.size / line.size
        line.position = bounds.position
        line.size = bounds.size
    }

    package nonisolated static func clipVerticalQuad(y: Float, height: Float, top: Float, bottom: Float) -> (y: Float, height: Float)? {
        let clippedTop = max(y, top)
        let clippedBottom = min(y + height, bottom)
        guard clippedBottom > clippedTop else { return nil }
        return (clippedTop, clippedBottom - clippedTop)
    }

    package nonisolated static func clipHorizontalRect(x: Float, width: Float, left: Float, right: Float) -> (x: Float, width: Float)? {
        let clippedLeft = max(x, left)
        let clippedRight = min(x + width, right)
        guard clippedRight > clippedLeft else { return nil }
        return (clippedLeft, clippedRight - clippedLeft)
    }

    package nonisolated static func clippedHorizontalLineGPU(
        x: Float,
        y: Float,
        width: Float,
        height: Float,
        uvOrigin: SIMD2<Float>,
        uvSize: SIMD2<Float>,
        clipLeft: Float,
        clipRight: Float
    ) -> LineGPU? {
        guard width > 0, let clipped = clipHorizontalRect(x: x, width: width, left: clipLeft, right: clipRight) else { return nil }
        let clippedLeftPx = clipped.x - x
        let visibleRatio = clipped.width / width
        let leftRatio = clippedLeftPx / width
        var lineGPU = LineGPU()
        lineGPU.position = SIMD2<Float>(clipped.x, y)
        lineGPU.size = SIMD2<Float>(clipped.width, height)
        lineGPU.uvOrigin = SIMD2<Float>(uvOrigin.x + uvSize.x * leftRatio, uvOrigin.y)
        lineGPU.uvSize = SIMD2<Float>(uvSize.x * visibleRatio, uvSize.y)
        return lineGPU
    }

}
