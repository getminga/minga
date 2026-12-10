import Foundation
import QuartzCore
import MingaCore
import MingaProtocol
import MingaUI
import Testing

@MainActor
func rendererSnapshot(
    generation: UInt32 = 1,
    frameSeq: UInt32 = 1,
    frameState: FrameState,
    themeColors: ThemeColors? = nil,
    windowContents: [UInt16: GUIWindowContent],
    windowGutters: [UInt16: Wire.WindowGutter] = [:],
    windowIndentGuides: [UInt16: IndentGuideData] = [:],
    metadata: EditorSnapshotMetadata = .empty
) -> CommittedEditorSnapshot {
    let normalizedContents = Dictionary(uniqueKeysWithValues: windowContents.map { windowId, content in
        (windowId, normalizedRendererContent(content, gutters: windowGutters, frameState: frameState))
    })

    switch CommittedEditorSnapshot.make(
        generation: generation,
        frameSeq: frameSeq,
        frameState: frameState,
        themeColors: themeColors,
        windowContents: normalizedContents,
        windowGutters: windowGutters,
        windowIndentGuides: windowIndentGuides,
        metadata: metadata
    ) {
    case .success(let snapshot):
        return snapshot
    case .failure(let rejection):
        let message = "Invalid renderer snapshot fixture: \(String(describing: rejection.logDescription))"
        Issue.record(Comment(rawValue: message))
        fatalError(message)
    }
}

private func normalizedRendererContent(_ content: GUIWindowContent, gutters: [UInt16: Wire.WindowGutter], frameState: FrameState) -> GUIWindowContent {
    guard content.paneGeometry == nil,
          let gutter = gutters[content.windowId] else { return content }

    let geometry = rendererPaneGeometry(windowId: content.windowId, gutter: gutter, frameState: frameState)
    let rows = content.rows.map(GUIWindowRowDeltaEntry.full)
    let delta = GUIWindowRowsDelta(
        windowId: content.windowId,
        contentEpoch: content.contentEpoch,
        cursorVisible: content.cursorVisible,
        cursorRow: content.cursorRow,
        cursorCol: content.cursorCol,
        cursorShape: content.cursorShape,
        scrollLeft: content.scrollLeft,
        rows: rows,
        selection: content.selection,
        searchMatches: content.searchMatches,
        diagnosticUnderlines: content.diagnosticUnderlines,
        documentHighlights: content.documentHighlights,
        lineAnnotations: content.lineAnnotations,
        paneGeometry: geometry,
        cursorline: content.cursorline,
        scrollPresentation: content.scrollPresentation
    )
    return content.applyingRowsDelta(delta) ?? content
}

private func rendererPaneGeometry(windowId: UInt16, gutter: Wire.WindowGutter, frameState: FrameState) -> GUIPaneGeometry {
    let gutterWidth = min(UInt16(gutter.lineNumberWidth) + UInt16(gutter.signColWidth), gutter.contentWidth)
    let totalRect = GUICellRect(row: gutter.contentRow, col: gutter.contentCol, width: max(gutter.contentWidth, 1), height: gutter.contentHeight)
    let textRect = GUICellRect(row: gutter.contentRow, col: gutter.contentCol + gutterWidth, width: gutter.contentWidth - gutterWidth, height: gutter.contentHeight)
    let gutterRect = GUICellRect(row: gutter.contentRow, col: gutter.contentCol, width: gutterWidth, height: gutter.contentHeight)
    let viewportRows = gutter.contentHeight == 0 ? frameState.rows : gutter.contentHeight
    let totalLines = max(frameState.totalLineCount, UInt32(viewportRows))
    let hitRegions = gutterWidth == 0 ? [] : [GUIHitRegion(kind: .gutter, rect: gutterRect, windowId: windowId)]

    return GUIPaneGeometry(
        windowId: windowId,
        totalRect: totalRect,
        contentRect: totalRect,
        textRect: textRect,
        gutterRect: gutterRect,
        clipRect: totalRect,
        viewport: GUIViewportSummary(top: 0, left: 0, rows: viewportRows, cols: textRect.width, totalLines: totalLines, visualRowOffset: 0, totalVisualRows: totalLines),
        gutterMetrics: GUIGutterMetrics(lineNumberWidth: UInt16(gutter.lineNumberWidth), signColWidth: UInt16(gutter.signColWidth)),
        hitRegions: hitRegions
    )
}

extension CoreTextMetalRenderer {
    @MainActor
    @discardableResult
    func render(
        frameState: FrameState,
        fontManager: FontManager,
        cursorBlinkVisible: Bool = true,
        windowContents: [UInt16: GUIWindowContent] = [:],
        windowGutters: [UInt16: Wire.WindowGutter] = [:],
        windowIndentGuides: [UInt16: IndentGuideData] = [:],
        metadata: EditorSnapshotMetadata = .empty,
        themeColors: ThemeColors? = nil,
        isMouseInGutter: Bool = false,
        gutterHoverWindowId: UInt16? = nil,
        gutterHoverRowIndex: Int? = nil,
        drawableProvider: @escaping @MainActor () -> CAMetalDrawable?,
        viewportSize: CGSize,
        contentScale: Float,
        scrollOffset: SIMD2<Float> = .zero,
        presentationWindowId: UInt16? = nil,
        foldMotion: FoldMotionFrame? = nil,
        presentationInputSeq: UInt32 = 0,
        presentationFrame: GUICommittedFrame? = nil,
        latencyRecorder: LatencyRecorder? = nil,
        connectionID: UInt64 = 0,
        isPresentationCurrent: @escaping @MainActor () -> Bool = { true },
        onPresented: @escaping @MainActor (CommittedEditorSnapshot) -> Void = { _ in }
    ) -> NativeRenderSubmissionOutcome {
        let snapshot = rendererSnapshot(
            generation: presentationFrame?.generation ?? 1,
            frameSeq: presentationFrame?.frameSeq ?? presentationInputSeq,
            frameState: frameState,
            themeColors: themeColors,
            windowContents: windowContents,
            windowGutters: windowGutters,
            windowIndentGuides: windowIndentGuides,
            metadata: metadata
        )
        return render(
            snapshot: snapshot,
            fontManager: fontManager,
            cursorBlinkVisible: cursorBlinkVisible,
            isMouseInGutter: isMouseInGutter,
            gutterHoverWindowId: gutterHoverWindowId,
            gutterHoverRowIndex: gutterHoverRowIndex,
            drawableProvider: drawableProvider,
            viewportSize: viewportSize,
            contentScale: contentScale,
            scrollOffset: scrollOffset,
            presentationWindowId: presentationWindowId,
            foldMotion: foldMotion,
            presentationInputSeq: presentationInputSeq,
            latencyRecorder: latencyRecorder,
            connectionID: connectionID,
            isPresentationCurrent: isPresentationCurrent,
            onPresented: onPresented
        )
    }

    nonisolated static func atlasSlotDemand(
        frameState: FrameState,
        windowContents: [UInt16: GUIWindowContent],
        gutters: [UInt16: Wire.WindowGutter],
        preparedRows: [UInt16: ResidentRenderPreparationResult]
    ) -> Int {
        let slices = Dictionary(uniqueKeysWithValues: preparedRows.map { windowID, prepared in
            (windowID, RendererSignposts.rowSlice(for: prepared))
        })
        return atlasSlotDemand(frameState: frameState, windowContents: windowContents, gutters: gutters, visibleSlices: slices)
    }

    nonisolated static func atlasSlotDemand(
        frameState: FrameState,
        windowContents: [UInt16: GUIWindowContent],
        gutters: [UInt16: Wire.WindowGutter],
        visibleSlices: [UInt16: RendererRowSlice]
    ) -> Int {
        let bufferRows = visibleSlices.values.reduce(0) { $0 + $1.rows.count }

        let lineAnnotations = windowContents.values.reduce(0 as Int) { total, content in
            guard let slice = visibleSlices[content.windowId] else { return total }
            let fallback = max(slice.rows.count - slice.overscanBeforeRows, 0)
            let paneRows = Int(content.paneGeometry?.textRect.height ?? 0)
            let visibleRows = paneRows > 0 ? paneRows : fallback
            return total + content.lineAnnotations.filter {
                $0.kind != .gutterIcon && Int($0.row) < visibleRows
            }.count
        }

        let gutterTextures = gutters.values.reduce(0 as Int) { total, gutter in
            guard let slice = visibleSlices[gutter.windowId] else { return total }
            return total + gutterTextureDemand(gutter, slice: slice)
        }

        let labels = windowContents.values.reduce(0) { total, content in
            guard visibleSlices[content.windowId] != nil, let geometry = content.paneGeometry else { return total }
            return total + (PresentedWindowSurface.fileLabel(in: content, geometry: geometry) == nil ? 0 : 1)
        }
        let demand = bufferRows + lineAnnotations + gutterTextures + labels
        let slack = max(Int(frameState.rows), 32)
        return max(demand + slack, 1)
    }

    nonisolated static func gutterChromeRects(
        frameState: FrameState,
        metadata: EditorSnapshotMetadata = .empty,
        gutters: [UInt16: Wire.WindowGutter],
        cellW: Float,
        cellH: Float,
        scale: Float,
        gutterLeftMarginPx: Float,
        gutterPaddingPx: Float,
        viewportHeight: Float
    ) -> (leftFills: [(x: Float, y: Float, width: Float, height: Float)], rightFills: [(x: Float, y: Float, width: Float, height: Float)], separators: [(x: Float, y: Float, width: Float, height: Float)]) {
        guard gutterLeftMarginPx > 0 || gutterPaddingPx > 0 || frameState.gutterSeparatorColor != 0 else { return ([], [], []) }
        var leftFills: [(x: Float, y: Float, width: Float, height: Float)] = []
        var rightFills: [(x: Float, y: Float, width: Float, height: Float)] = []
        var separators: [(x: Float, y: Float, width: Float, height: Float)] = []

        if !gutters.isEmpty {
            for gutter in gutters.values.sorted(by: { $0.windowId < $1.windowId }) {
                let gutterWidthCols = Int(gutter.lineNumberWidth) + Int(gutter.signColWidth)
                guard gutterWidthCols > 0 else { continue }
                let top = Float(gutter.contentRow) * cellH * scale
                let height = Float(gutter.contentHeight) * cellH * scale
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

    nonisolated static func paneVerticalBounds(
        for windowId: UInt16?,
        windowContents: [UInt16: GUIWindowContent],
        gutters: [UInt16: Wire.WindowGutter],
        displayCellH: Float,
        scale: Float,
        viewportHeight: Float
    ) -> (top: Float, bottom: Float)? {
        guard let windowId else { return nil }
        if let geometry = windowContents[windowId]?.paneGeometry {
            return paneVerticalBounds(
                geometry: geometry,
                displayCellH: displayCellH,
                scale: scale,
                viewportHeight: viewportHeight
            )
        }
        if let gutter = gutters[windowId] {
            let top = Float(gutter.contentRow) * displayCellH * scale
            let rows = max(Int(gutter.contentHeight), 0)
            let bottom = min(top + Float(rows) * displayCellH * scale, viewportHeight)
            return bottom > top ? (top, bottom) : nil
        }
        return nil
    }

    nonisolated static func resolveCursor(
        windowContents: [UInt16: GUIWindowContent],
        gutters: [UInt16: Wire.WindowGutter],
        activeWindowId: UInt16? = nil,
        cellW: Float,
        displayCellH: Float,
        scale: Float,
        gutterLeftMarginPx: Float,
        gutterPaddingPx: Float
    ) -> RenderCursor? {
        for windowId in semanticCursorWindowIds(gutters, windowContents: windowContents, activeWindowId: activeWindowId) {
            guard let content = windowContents[windowId] else { continue }
            guard content.cursorVisible else { continue }

            let gutter = gutters[windowId]
            let textCol = content.paneGeometry?.textRect.col ?? gutter.map { UInt16(Int($0.contentCol) + Int($0.lineNumberWidth) + Int($0.signColWidth)) } ?? 0
            let contentColOffset = Float(textCol) * cellW * scale + gutterLeftMarginPx + gutterPaddingPx
            let hScrollPx = Float(content.scrollLeft) * cellW * scale
            let cursorCol = resolvedSemanticCursorCol(content)
            let x = contentColOffset + Float(cursorCol) * cellW * scale - hScrollPx
            let textRow = content.paneGeometry?.textRect.row ?? gutter?.contentRow ?? 0
            let y = viewportLocalRowY(
                localRow: Int(content.cursorRow),
                origin: Float(textRow) * displayCellH * scale,
                cellHeight: displayCellH,
                scale: scale
            )
            return RenderCursor(x: x, y: y, shape: content.cursorShape, windowId: windowId)
        }
        return nil
    }

    /// Returns active semantic cursor owners in deterministic priority order. The agent prompt uses a reserved window id and must win over the retained chat content when both are active during focus transitions.
    nonisolated static func semanticCursorWindowIds(
        _ gutters: [UInt16: Wire.WindowGutter],
        windowContents: [UInt16: GUIWindowContent] = [:],
        activeWindowId: UInt16? = nil
    ) -> [UInt16] {
        if let activeWindowId, windowContents[activeWindowId] != nil {
            return [activeWindowId]
        }

        let activeGutterWindowIds = gutters.values
            .filter(\.isActive)
            .map(\.windowId)
            .sorted { lhs, rhs in
                let leftPriority = semanticCursorPriority(windowId: lhs)
                let rightPriority = semanticCursorPriority(windowId: rhs)
                if leftPriority == rightPriority { return lhs < rhs }
                return leftPriority < rightPriority
            }

        if !activeGutterWindowIds.isEmpty { return activeGutterWindowIds }

        return windowContents.keys.sorted()
    }
}
