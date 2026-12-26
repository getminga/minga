import MingaCore
import MingaProtocol
import Testing

@Suite("Renderer resident row slicing")
@MainActor struct RendererResidentSliceTests {
    @Test("resident gutter resolves retained suffix rows by final row-store index")
    func residentGutterUsesFinalRowStoreIndex() throws {
        let entries = try #require(Wire.GutterEntries.resident(
            contentEpoch: 8,
            lineCount: 100_000,
            overrides: [Wire.GutterEntry(
                bufLine: 42, displayType: .foldOpen, signType: .gitModified
            )]
        ))

        let retainedSuffixRow = GUIVisualRow(
            kind: .normal, rowId: 42, bufLine: 41,
            contentHash: 42, text: "retained suffix", spans: []
        )
        let finalRowStoreIndex = 42
        let gutter = try #require(entries.entry(rowIndex: finalRowStoreIndex))
        #expect(entries.count == 100_000)
        #expect(retainedSuffixRow.bufLine == 41)
        #expect(gutter.bufLine == 42)
        #expect(gutter.displayType == .foldOpen)
        #expect(gutter.signType == .gitModified)
        #expect(entries.entry(rowIndex: 99_999)?.signType == Wire.GutterSignType.none)
    }

    @Test("wrapped EOF projects one absolute origin for text, overlays, gutter, and accessibility", arguments: [false, true])
    func wrappedEOFProjection(earlierSourceLine: Bool) throws {
        let fixture = earlierSourceLine
            ? WrappedScrollFixture(groups: [4, 1, 1], fittedRows: 4)
            : WrappedScrollFixture()
        let top: UInt32 = earlierSourceLine ? 0 : 2
        let continuation: UInt16 = earlierSourceLine ? 2 : 1
        let value = try fixture.content(top: top, continuation: continuation)
        let anchor = fixture.rows.count - Int(fixture.fittedRows)
        let rank = UInt32(anchor)
        let count = UInt32(fixture.rows.count)
        let update = GUIResidentSemanticsUpdate(
            version: 1, mode: 0, windowId: 1, contentEpoch: 8, baseRevision: 0, revision: 1, targetRowRevision: 1,
            rowCount: count, firstRowId: 1, lastRowId: UInt64(count),
            cursor: GUIResidentCursor(eligible: true, row: rank, col: 0),
            cursorline: GUIResidentCursorline(row: rank, bg: 0x223344),
            selection: GUIResidentSelection(type: .char, startRow: rank, startCol: 0, endRow: rank + 1, endCol: 1),
            tabWidth: 2, activeGuideCol: 0, guideCols: [0], rowSplices: [],
            guideReplacements: [GUIResidentGuideReplacement(start: 0, end: count, runs: [
                GUIResidentGuideRun(start: 0, end: count, level: 2)
            ])],
            diagnostics: .replace([GUIResidentDiagnostic(
                startRow: rank, startCol: 0, endRow: rank, endCol: 1, severity: .error
            )]),
            annotations: .replace([GUIResidentAnnotation(
                row: count - 1, kind: .inlineText, fg: 0, bg: 0, text: "last"
            )])
        )
        let entries = try #require(Wire.GutterEntries.resident(
            contentEpoch: 8, lineCount: 3,
            overrides: [Wire.GutterEntry(bufLine: 2, displayType: .normal, signType: .gitAdded)]
        ))
        let gutter = Wire.WindowGutter(
            windowId: 1, contentRow: 0, contentCol: 0, contentHeight: fixture.fittedRows,
            isActive: true, contentWidth: 80, cursorLine: top, lineNumberStyle: .absolute,
            lineNumberWidth: 1, signColWidth: 0, entries: entries
        )
        let surface = committedSurface(content: value, gutter: gutter, semantics: update)
        let content = surface.content
        let semantics = try #require(surface.residentSemantics)
        let prepared = RenderRowPreparation.prepare(
            window: content, fallbackVisibleRows: Int(fixture.fittedRows), overscanRows: 0
        )
        let presented = PreparedPresentedSurface(surface: surface, prepared: prepared)
        let ax = EditorAccessibilityProjection.build(
            surface: surface, connectionID: 1, isActivePane: true, localTransform: nil, cellWidth: 8, cellHeight: 20
        )

        #expect(content.wrappedResidentAnchor == anchor)
        #expect(surface.visibleRanks == anchor..<fixture.rows.count)
        #expect(prepared.visibleRanks == surface.visibleRanks)
        #expect(prepared.commands.map(\.rowIndex) == (anchor..<fixture.rows.count).map { UInt32($0) })
        #expect(prepared.commands.first?.presentationRow == 0)
        #expect(prepared.commands.first?.row.rowType == .wrapContinuation)
        #expect(surface.gutterEntry(atRowIndex: anchor) == nil)
        if earlierSourceLine {
            #expect(surface.gutterEntry(atRowIndex: anchor + 3)?.signType == .gitAdded)
        }
        #expect(presented.residentSemanticSlice?.cursor?.row == rank)
        #expect(presented.residentSemanticSlice?.cursorline?.row == rank)
        #expect(presented.residentSemanticRows.first?.presentationRow == 0)
        #expect(presented.residentSemanticRows.first?.guideLevel == 2)
        #expect(presented.residentSemanticRows.first?.diagnostics.first?.severity == .error)
        #expect(presented.residentSemanticRows.last?.annotations.map(\.text) == ["last"])
        #expect(CoreTextMetalRenderer.projectedSelection(
            semantics.selection, hiddenRows: .empty, visibleStart: anchor, visibleRows: Int(fixture.fittedRows)
        )?.startRow == 0)
        #expect(ax.value == (earlierSourceLine ? "row 3row 4\nrow 5\nrow 6" : "row 6row 7row 8"))
        #expect(ax.rows.map(\.absoluteRow) == Array(prepared.visibleRanks))
        #expect(ax.hasSelection)
    }

    @Test("fixed viewport visits the same rows for 5,000 and 65,536 row documents")
    func boundedVisitedRows() throws {
        let small = try committed(content(rowCount: 5_000, visibleStart: 2_000, visibleRows: 40))
        let large = try committed(content(rowCount: 65_536, visibleStart: 2_000, visibleRows: 40))

        let smallSlice = RendererSignposts.visibleSlice(for: small, fallbackVisibleRows: 40)
        let largeSlice = RendererSignposts.visibleSlice(for: large, fallbackVisibleRows: 40)

        #expect(smallSlice.rows.count == 44)
        #expect(largeSlice.rows.count == 44)
        #expect(smallSlice.rowsVisited == largeSlice.rowsVisited)
        #expect(smallSlice.rows.first?.bufLine == 1_998)
        #expect(largeSlice.rows.last?.bufLine == 2_041)
    }

    @Test("content, gutters, and atlas demand stay bounded to one identical range")
    func boundedCompletePreparation() throws {
        let entries = (0..<65_536).map {
            Wire.GutterEntry(bufLine: UInt32($0), displayType: .normal, signType: $0.isMultiple(of: 7) ? .gitAdded : .none)
        }
        let frame = FrameState(cols: 80, rows: 40)
        func prepared(rowCount: Int) throws -> PreparedPresentedSurface {
            let surface = committedSurface(
                content: try content(rowCount: rowCount, visibleStart: 2_000, visibleRows: 40, visualOffset: 3),
                // A dense gutter section is at most 65,535 bytes on the wire, so the gutter carries the entries around the viewport, as the BEAM sends a windowed gutter.
                gutter: gutter(entries: Array(entries[1_900..<2_100])), frameState: frame
            )
            let rows = RenderRowPreparation.prepare(
                window: surface.content, fallbackVisibleRows: 40,
                overscanRows: RendererSignposts.configuredOverscanRows, scrollLeft: 0, viewportCols: 80
            )
            return PreparedPresentedSurface(surface: surface, prepared: rows)
        }
        let small = try prepared(rowCount: 5_000)
        let large = try prepared(rowCount: 65_536)

        #expect(small.slice.visibleRanks == 2_001..<2_045)
        #expect(large.slice.visibleRanks == small.slice.visibleRanks)
        #expect(large.surface.content.cursorRow == 0)
        #expect(large.surface.content.selection?.startRow == 0)
        #expect(large.surface.content.lineAnnotations[0].row == 0)

        let smallDemand = CoreTextMetalRenderer.atlasSlotDemand(preparedSurfaces: [small])
        let largeDemand = CoreTextMetalRenderer.atlasSlotDemand(preparedSurfaces: [large])
        #expect(smallDemand == largeDemand)
        #expect(largeDemand < 200)

        let prepared = large.prepared
        let nativeDemand = try NativeRenderDemand.checked(
            textureWidth: 640, slotHeight: 20, atlasSlots: largeDemand,
            lineInstances: prepared.commands.count, lineStride: MemoryLayout<LineGPU>.stride,
            quadInstances: largeDemand * 4, quadStride: MemoryLayout<QuadGPU>.stride,
            quadBufferCount: 3, policy: .default,
            deviceTextureWidth: 16_384, deviceTextureHeight: 16_384,
            deviceMaxBufferLength: 1_073_741_824
        )
        #expect(prepared.commands.count == 44)
        #expect(nativeDemand.atlasSlots == largeDemand)
        #expect(nativeDemand.textureHeight < 16_384)
        #expect(nativeDemand.aggregateDrawBufferBytes < NativeRendererLimits.default.aggregateDrawBufferBytes)
    }

    @Test("shared CoreText preparation clips text and spans with bounded gutter commands")
    func sharedCommandPreparationParity() throws {
        let resident = try committed(content(rowCount: 65_536, visibleStart: 2_000, visibleRows: 40))
        let prepared = RenderRowPreparation.prepare(
            window: resident, fallbackVisibleRows: 40, overscanRows: 2,
            scrollLeft: 2, viewportCols: 4
        )

        #expect(prepared.commands.count == 44)
        #expect(prepared.commands.count == prepared.rows.count)
        #expect(prepared.commands.first?.presentationRow == -2)
        #expect(prepared.commands.first?.gutterBufferLine == prepared.rows.first?.bufLine)
        #expect(prepared.commands.allSatisfy { $0.row.text.count <= 4 })
        #expect(prepared.decorationsVisited == 2)

        let styled = GUIVisualRow(
            kind: .normal, rowId: 1, bufLine: 7, contentHash: 9,
            text: "abcdef", spans: [GUIHighlightSpan(
                startCol: 1, endCol: 5, fg: 1, bg: 2,
                attrs: 0, fontWeight: 0, fontId: 0
            )]
        )
        let clipped = RenderRowPreparation.clip(row: RenderRow(styled), scrollLeft: 2, viewportCols: 3)
        #expect(clipped.text == "cde")
        #expect(clipped.spans.first?.startCol == 0)
        #expect(clipped.spans.first?.endCol == 3)
    }

    @Test("shared preparation feeds atlas demand and row counters once")
    func sharedPreparationCounterParity() throws {
        let frame = FrameState(cols: 80, rows: 40)
        let surface = committedSurface(
            content: try content(rowCount: 65_536, visibleStart: 2_000, visibleRows: 40), gutter: gutter(entries: []), frameState: frame
        )
        let prepared = RenderRowPreparation.prepare(
            window: surface.content, fallbackVisibleRows: 40, overscanRows: RendererSignposts.configuredOverscanRows,
            scrollLeft: 0, viewportCols: 80
        )
        var metrics = FrameMetrics()
        RendererSignposts.recordVisibleSlice(RendererSignposts.rowSlice(for: prepared), in: &metrics)

        let demand = CoreTextMetalRenderer.atlasSlotDemand(
            preparedSurfaces: [PreparedPresentedSurface(surface: surface, prepared: prepared)]
        )

        #expect(prepared.rows.count == 44)
        #expect(metrics.editorRowsVisited == 44)
        #expect(demand > prepared.rows.count)
    }

    @Test("far-down resident viewport keeps cursor, selection, and annotation rows viewport-local")
    func viewportLocalOverlayCoordinates() throws {
        let residentValue = try content(rowCount: 65_536, visibleStart: 50_000, visibleRows: 40, visualOffset: 3)
        let resident = try committed(residentValue)
        let slice = RendererSignposts.visibleSlice(for: resident, fallbackVisibleRows: 40)
        #expect(slice.originRank == 50_003)

        let gutters = [UInt16(1): gutter(entries: [])]
        let cursor = try #require(CoreTextMetalRenderer.resolveCursor(
            windowContents: [1: residentValue],
            gutters: gutters,
            cellW: 8,
            displayCellH: 20,
            scale: 1,
            gutterLeftMarginPx: 0,
            gutterPaddingPx: 0
        ))
        #expect(cursor.y == 0)

        let locallyScrolledOrigin: Float = -7
        let selectionRow = Int(try #require(resident.selection?.startRow))
        let annotationRow = Int(try #require(resident.lineAnnotations.first?.row))
        #expect(CoreTextMetalRenderer.viewportLocalRowY(
            localRow: selectionRow, origin: locallyScrolledOrigin, cellHeight: 20, scale: 1
        ) == -7)
        #expect(CoreTextMetalRenderer.viewportLocalRowY(
            localRow: annotationRow, origin: locallyScrolledOrigin, cellHeight: 20, scale: 1
        ) == -7)
    }

    @Test("slice origin preserves wraps and decorations sharing a buffer line")
    func wrappedRows() throws {
        let rows = [
            row(id: 1, line: 9),
            row(id: 2, line: 10),
            row(id: 3, line: 10, type: .wrapContinuation),
            row(id: 4, line: 10, type: .virtualLine),
            row(id: 5, line: 11),
            row(id: 6, line: 12)
        ]
        let content = try committed(GUIWindowContent(
            windowId: 1, fullRefresh: true, contentEpoch: 8,
            cursorRow: 0, cursorCol: 0, cursorShape: .block,
            rows: rows, selection: nil, searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [],
            scrollPresentation: presentation(visibleStart: 10, visibleRows: 2, totalRows: 6)
        ))

        let slice = RendererSignposts.visibleSlice(for: content, fallbackVisibleRows: 2, overscanRows: 0)
        #expect(slice.originRank == 1)
        #expect(slice.rows.map(\.rowId) == [2, 3])
        #expect(slice.overscanBeforeRows == 0)
    }

    @Test("local viewport preparation stays bounded in both directions and at fractional offsets", arguments: [-1500.5, -22, -0.5, 0, 0.5, 22, 1500.5])
    func localViewportPreparation(offsetRows: Double) throws {
        for rowCount in [5_000, 65_536] {
            let resident = try committed(content(rowCount: rowCount, visibleStart: 2_000, visibleRows: 40))
            let prepared = RenderRowPreparation.prepare(window: resident, fallbackVisibleRows: 40, overscanRows: 2, localOffsetRows: offsetRows)
            let firstVisible = Int((2_000 + offsetRows).rounded(.down))
            let endVisible = Int((2_040 + offsetRows).rounded(.up))
            #expect(prepared.visibleRanks == (firstVisible - 2)..<(endVisible + 2))
            #expect(prepared.rows.count <= 45)
            #expect(prepared.commands.first?.presentationRow == firstVisible - 2 - 2_000)
            #expect(prepared.commands.last?.gutterBufferLine == UInt32(endVisible + 1))
            let slice = RendererSignposts.rowSlice(for: prepared)
            #expect(slice.overscanBeforeRows == 2_000 - prepared.visibleRanks.lowerBound)
        }
    }

    @Test("a draw of the same committed rows reads no row from the core, and a commit that keeps the rows keeps them")
    func preparedRowsAreKeptAcrossDraws() throws {
        let resident = try committed(content(rowCount: 5_000, visibleStart: 2_000, visibleRows: 40))
        var cache = PreparedRowCache()
        func prepare(_ window: CommittedWindow, offset: Double = 0, scrollLeft: Int = 0) -> RenderPreparationResult {
            RenderRowPreparation.prepare(window: window, fallbackVisibleRows: 40, overscanRows: 2,
                                         localOffsetRows: offset, scrollLeft: scrollLeft, viewportCols: 80, cache: &cache)
        }
        func drawn(_ result: RenderPreparationResult) -> [String] {
            result.commands.map { "\($0.rowIndex) \($0.presentationRow) \($0.gutterBufferLine) \($0.composedUTF16Start) \($0.composedUTF16End) \($0.row.rowId) \($0.row.contentHash) \($0.row.text)" }
        }
        let fresh = RenderRowPreparation.prepare(window: resident, fallbackVisibleRows: 40, overscanRows: 2, viewportCols: 80)

        let first = prepare(resident)
        #expect(cache.lastMisses == 44)
        #expect(drawn(first) == drawn(fresh))
        let again = prepare(resident)
        #expect(cache.lastMisses == 0, "a draw with no new commit reads no row")
        #expect(drawn(again) == drawn(fresh))
        #expect(again.visibleRanks == fresh.visibleRanks)

        // A local scroll reads only the rows it brings into view, and keeps one viewport's rows.
        let scrolled = prepare(resident, offset: 3)
        #expect(cache.lastMisses == 3)
        #expect(cache.count == 44)
        #expect(drawn(scrolled) == drawn(RenderRowPreparation.prepare(window: resident, fallbackVisibleRows: 40, overscanRows: 2, localOffsetRows: 3, viewportCols: 80)))

        // A commit that left the rows alone keeps them without reading anything; one that changed rows reads each row's header and only the rows it does not hold.
        _ = prepare(resident)
        _ = prepare(CommittedWindow(projection: resident.projection, rowsIdentity: resident.rowsIdentity))
        #expect(cache.lastMisses == 0 && cache.lastHeaderReads == 0)
        _ = prepare(CommittedWindow(projection: resident.projection))
        #expect(cache.lastMisses == 0 && cache.lastHeaderReads == 44)
        // Another clip re-clips the rows it holds.
        let clippedLeft = prepare(resident, scrollLeft: 2)
        #expect(cache.lastMisses == 0)
        #expect(drawn(clippedLeft) == drawn(RenderRowPreparation.prepare(window: resident, fallbackVisibleRows: 40, overscanRows: 2, scrollLeft: 2, viewportCols: 80)))
    }

    @Test("a draw after an edit reads the edited row, and rows a splice moved keep their rendering on their new lines")
    func preparedRowsFollowAnEdit() throws {
        var lines = (0..<5_000).map { row(id: UInt64($0 + 1), line: UInt32($0)) }
        let before = try committed(content(rowCount: 5_000, visibleStart: 2_000, visibleRows: 40, rows: lines))
        lines[2_010] = GUIVisualRow(kind: .normal, rowId: 2_011, bufLine: 2_010, contentHash: 77_777, text: "edited 界 row", spans: [])
        let edited = try committed(content(rowCount: 5_000, visibleStart: 2_000, visibleRows: 40, rows: lines))
        // A line inserted above the viewport moves every shown row down one line, with the same ids and content.
        let inserted = [row(id: 90_000, line: 0)] + lines.map { GUIVisualRow(kind: $0.kind, rowId: $0.rowId, bufLine: $0.bufLine + 1, contentHash: $0.contentHash, text: $0.text, spans: $0.spans) }
        let moved = try committed(content(rowCount: 5_001, visibleStart: 2_001, visibleRows: 40, rows: inserted))
        var cache = PreparedRowCache()
        func drawn(_ window: CommittedWindow, cached: Bool) -> [String] {
            let result = cached
                ? RenderRowPreparation.prepare(window: window, fallbackVisibleRows: 40, overscanRows: 2, viewportCols: 80, cache: &cache)
                : RenderRowPreparation.prepare(window: window, fallbackVisibleRows: 40, overscanRows: 2, viewportCols: 80)
            return result.commands.map { "\($0.rowIndex) \($0.presentationRow) \($0.gutterBufferLine) \($0.row.bufLine) \($0.composedUTF16End) \($0.row.rowId) \($0.row.contentHash) \($0.row.text)" }
        }
        _ = drawn(before, cached: true)
        #expect(drawn(edited, cached: true) == drawn(edited, cached: false))
        #expect(cache.lastMisses == 1, "an edit reads only the edited row in full")
        #expect(drawn(moved, cached: true) == drawn(moved, cached: false))
        #expect(cache.lastMisses == 0, "rows a splice moved keep their rendering")
    }

    @Test("the gutter keeps the marks the core kept, and reads the ones a frame sends again")
    func gutterMarksFollowTheCore() throws {
        let rect = GUICellRect(row: 0, col: 0, width: 80, height: 4)
        let window = GUIWindowContent(
            windowId: 1, fullRefresh: true, contentEpoch: 8, cursorRow: 0, cursorCol: 0, cursorShape: .block,
            rows: (0..<4).map { row(id: UInt64($0 + 1), line: UInt32($0)) },
            selection: nil, searchMatches: [], diagnosticUnderlines: [], documentHighlights: [],
            paneGeometry: GUIPaneGeometry(
                windowId: 1, totalRect: rect, contentRect: rect,
                textRect: GUICellRect(row: 0, col: 2, width: 78, height: 4), gutterRect: GUICellRect(row: 0, col: 0, width: 2, height: 4),
                clipRect: rect,
                viewport: GUIViewportSummary(top: 0, left: 0, rows: 4, cols: 78, totalLines: 4, visualRowOffset: 0, totalVisualRows: 4),
                gutterMetrics: GUIGutterMetrics(lineNumberWidth: 2, signColWidth: 0), hitRegions: []
            )
        )
        func gutter(_ overview: Wire.DiagnosticOverviewUpdate?, review: [UInt64: Wire.GutterReviewMark]) -> FrameCommand {
            .guiGutter(data: Wire.WindowGutterUpdate(
                windowId: 1, contentRow: 0, contentCol: 0, contentHeight: 4, isActive: true, contentWidth: 80,
                cursorLine: 0, lineNumberStyle: .absolute, lineNumberWidth: 2, signColWidth: 0,
                entryUpdate: .replace(Wire.GutterEntries([])), diagnosticOverviewUpdate: overview, reviewMarks: review
            ))
        }
        let frames = CoreEditorFrames()
        func marks(_ snapshot: CommittedEditorSnapshot?) throws -> (overview: [UInt32], review: [UInt64]) {
            let committed = try #require(snapshot?.windowGutters[1], "the core replied \(frames.lastRefusal ?? "nothing")")
            return ((committed.diagnosticOverview?.marks ?? []).map(\.line), committed.reviewMarks.keys.sorted())
        }
        let sent = Wire.DiagnosticOverview(revision: 7, marks: [.init(line: 1, severity: .error), .init(line: 3, severity: .warning)])
        let first = try marks(frames.keyframe([.guiWindowContent(data: window), gutter(.replace(sent), review: [2: .added, 4: .removed])]))
        #expect(first.overview == [1, 3] && first.review == [2, 4])
        // A retain keeps the overview; review marks come with every gutter.
        let retained = try marks(frames.delta([gutter(.retain(revision: 7), review: [2: .added, 4: .removed])]))
        #expect(retained.overview == [1, 3] && retained.review == [2, 4])
        // New marks under the same revision are new marks.
        let resent = try marks(frames.delta([gutter(.replace(Wire.DiagnosticOverview(revision: 7, marks: [.init(line: 2, severity: .hint)])), review: [3: .added])]))
        #expect(resent.overview == [2] && resent.review == [3])
        // A frame that sends no gutter keeps every mark.
        let kept = try marks(frames.delta([.guiTextPresentation(windowID: 1, presentationID: 9)]))
        #expect(kept.overview == [2] && kept.review == [3])
        let cleared = try marks(frames.delta([gutter(nil, review: [:])]))
        #expect(cleared.overview.isEmpty && cleared.review.isEmpty)
    }

    @Test("clipping preserves grapheme and wide-character boundaries", arguments: ["abcdef", "a界b", "é🙂z", "", "界界abc"])
    func clippingBoundaries(text: String) {
        let source = GUIVisualRow(kind: .normal, rowId: 1, bufLine: 0, contentHash: 1, text: text, spans: [])
        // Explicit expected display columns include duplicate indices for wide glyphs.
        let columns: [String]
        switch text {
        case "a界b": columns = ["a界b", "界b", "界b", "b", ""]
        case "é🙂z": columns = ["é🙂z", "🙂z", "🙂z", "z", ""]
        case "界界abc": columns = ["界界abc", "界界abc", "界abc", "界abc", "abc", "bc", "c", ""]
        default: columns = (0...text.count).map { String(text.dropFirst($0)) }
        }
        for (left, expected) in columns.enumerated() {
            #expect(RenderRowPreparation.clip(row: RenderRow(source), scrollLeft: left, viewportCols: 80).text == expected)
        }
        #expect(RenderRowPreparation.clip(row: RenderRow(source), scrollLeft: 0, viewportCols: 0).text.isEmpty)
        #expect(RenderRowPreparation.clip(row: RenderRow(source), scrollLeft: 100, viewportCols: 4).text.isEmpty)
        let wide = GUIVisualRow(kind: .normal, rowId: 2, bufLine: 0, contentHash: 2, text: "a界b", spans: [])
        #expect(RenderRowPreparation.clip(row: RenderRow(wide), scrollLeft: 0, viewportCols: 2).text == "a")
        #expect(RenderRowPreparation.clip(row: RenderRow(wide), scrollLeft: 0, viewportCols: 3).text == "a界")
    }

    @Test("a slice starting inside a wide glyph keeps its original display origin and style")
    func horizontalSlicePreservesWideGlyphOrigin() throws {
        let row = GUIVisualRow(
            kind: .normal, rowId: 1, bufLine: 0, contentHash: 1, text: "a界bc",
            spans: [GUIHighlightSpan(startCol: 1, endCol: 3, fg: 1, bg: 2, attrs: 0, fontWeight: 0, fontId: 0)]
        )
        let content = try committed(GUIWindowContent(
            windowId: 1, fullRefresh: true, cursorRow: 0, cursorCol: 0, cursorShape: .block,
            rows: [row], selection: nil, searchMatches: [], diagnosticUnderlines: [], documentHighlights: []
        ))
        for left in [1, 2] {
            let command = try #require(RenderRowPreparation.prepare(
                window: content, fallbackVisibleRows: 1, overscanRows: 0, scrollLeft: left, viewportCols: 4
            ).commands.first)
            #expect(command.row.text == "界bc")
            #expect(command.composedStartColumn == 1)
            #expect(command.composedUTF16Start == 1)
            #expect(command.row.spans.first?.startCol == 0)
            #expect(command.row.spans.first?.endCol == 2)
        }
    }

    @Test("resident selection projects continuation edges into a local slice")
    func residentSelectionProjection() throws {
        let selection = GUIResidentSelection(type: .char, startRow: 2, startCol: 7, endRow: 12, endCol: 3)
        let projected = try #require(CoreTextMetalRenderer.projectedSelection(selection, hiddenRows: .empty, visibleStart: 5, visibleRows: 4))
        #expect(projected.startRow == 0)
        #expect(projected.startCol == nil)
        #expect(projected.endRow == 3)
        #expect(projected.endCol == nil)
        #expect(CoreTextMetalRenderer.projectedSelection(selection, hiddenRows: .empty, visibleStart: 20, visibleRows: 4) == nil)

        let block = GUIResidentSelection(type: .block, startRow: 2, startCol: 3, endRow: 12, endCol: 7)
        let clippedBlock = try #require(CoreTextMetalRenderer.projectedSelection(block, hiddenRows: .empty, visibleStart: 5, visibleRows: 4))
        #expect(clippedBlock.startRow == 0)
        #expect(clippedBlock.endRow == 3)
        #expect(clippedBlock.startCol == 3)
        #expect(clippedBlock.endCol == 7)
    }

    @Test("resident semantics feed every prepared surface after local scrolling")
    func residentSemanticPresentationAfterLocalScroll() throws {
        let content = try content(
            rowCount: 8, visibleStart: 0, visibleRows: 3,
            rowStoreMode: .resident
        )
        let update = GUIResidentSemanticsUpdate(
            version: 1, mode: 0, windowId: 1, contentEpoch: 8,
            baseRevision: 0, revision: 1, targetRowRevision: 1,
            rowCount: 8, firstRowId: 1, lastRowId: 8,
            cursor: GUIResidentCursor(eligible: true, row: 4, col: 3),
            cursorline: GUIResidentCursorline(row: 4, bg: 0x223344),
            selection: GUIResidentSelection(type: .char, startRow: 4, startCol: 2, endRow: 6, endCol: 1),
            tabWidth: 2, activeGuideCol: 0, guideCols: [0], rowSplices: [],
            guideReplacements: [GUIResidentGuideReplacement(start: 0, end: 8, runs: [
                GUIResidentGuideRun(start: 0, end: 4, level: 0),
                GUIResidentGuideRun(start: 4, end: 6, level: 2),
                GUIResidentGuideRun(start: 6, end: 8, level: 0)
            ])],
            diagnostics: .replace([GUIResidentDiagnostic(startRow: 4, startCol: 4, endRow: 5, endCol: 1, severity: .error)]),
            annotations: .replace((0..<5).map { index in
                GUIResidentAnnotation(row: 4, kind: .inlineText, fg: 0xABCDEF, bg: 0, text: "hint \(index)")
            })
        )
        let rect = GUICellRect(row: 0, col: 0, width: 12, height: 3)
        let geometry = GUIPaneGeometry(
            windowId: 1, totalRect: rect, contentRect: rect, textRect: rect,
            gutterRect: GUICellRect(row: 0, col: 0, width: 0, height: 3), clipRect: rect,
            viewport: GUIViewportSummary(top: 0, left: 0, rows: 3, cols: 12, totalLines: 8, visualRowOffset: 0, totalVisualRows: 8),
            gutterMetrics: GUIGutterMetrics(lineNumberWidth: 0, signColWidth: 0), hitRegions: []
        )
        let surface = committedSurface(content: content.replacingPaneGeometry(geometry), semantics: update, frameState: FrameState(cols: 12, rows: 3))
        let semantics = try #require(surface.residentSemantics)
        let prepared = RenderRowPreparation.prepare(window: surface.content, fallbackVisibleRows: 3, overscanRows: 2, localOffsetRows: 3)
        let presented = PreparedPresentedSurface(surface: surface, prepared: prepared)
        let semanticRow = try #require(presented.residentSemanticRows.first { $0.absoluteRow == 4 })

        #expect(semanticRow.presentationRow == 4)
        #expect(semanticRow.guideLevel == 2)
        #expect(semanticRow.annotations.map(\.text) == ["hint 0", "hint 1", "hint 2", "hint 3", "hint 4"])
        #expect(semanticRow.diagnostics.map(\.severity) == [.error])
        #expect(presented.residentSemanticSlice?.cursorline?.row == 4)
        #expect(CoreTextMetalRenderer.projectedSelection(semantics.selection, hiddenRows: .empty, visibleStart: 3, visibleRows: 3)?.startRow == 1)
        #expect(CoreTextMetalRenderer.resolveCursor(preparedSurfaces: [presented], activeWindowId: 1, cellW: 8, displayCellH: 20, scale: 1, gutterLeftMarginPx: 0, gutterPaddingPx: 0)?.y == 80)
        #expect(CoreTextMetalRenderer.atlasSlotDemand(
            preparedSurfaces: [presented]
        ) == presented.slice.rows.count + semanticRow.annotations.count)
    }

    private func content(
        rowCount: Int, visibleStart: Int, visibleRows: Int,
        visualOffset: Int = 0, rowStoreMode: ResidentRowStoreMode = .windowed,
        rows: [GUIVisualRow]? = nil
    ) throws -> GUIWindowContent {
        GUIWindowContent(
            windowId: 1, fullRefresh: true, contentEpoch: 8,
            cursorRow: 0, cursorCol: 0, cursorShape: .block,
            rowStoreMode: rowStoreMode,
            rows: rows ?? (0..<rowCount).map { row(id: UInt64($0 + 1), line: UInt32($0)) },
            selection: GUISelectionOverlay(type: .char,
                startRow: 0, startCol: 0,
                endRow: 0, endCol: 1),
            searchMatches: [], diagnosticUnderlines: [], documentHighlights: [],
            lineAnnotations: [GUILineAnnotation(row: 0,
                kind: .inlineText, fg: 0xFFFFFF, bg: 0, text: "hint")],
            scrollPresentation: presentation(
                visibleStart: visibleStart,
                visibleRows: visibleRows,
                totalRows: rowCount,
                visualOffset: visualOffset
            )
        )
    }

    private func presentation(visibleStart: Int, visibleRows: Int, totalRows: Int, visualOffset: Int = 0) -> GUIScrollPresentation {
        GUIScrollPresentation(
            windowId: 1,
            resetRequired: false,
            anchorTop: UInt32(visibleStart),
            anchorLeft: 0,
            anchorVisualRowOffset: UInt16(visualOffset),
            visibleStartLine: UInt32(visibleStart),
            visibleEndLine: UInt32(visibleStart + visibleRows),
            overscanStartLine: 0,
            overscanEndLine: UInt32(totalRows),
            contentEpoch: 8,
            layoutGeneration: 1
        )
    }

    private func gutter(entries: [Wire.GutterEntry]) -> Wire.WindowGutter {
        Wire.WindowGutter(windowId: 1, contentRow: 0, contentCol: 0, contentHeight: 40,
            isActive: true, contentWidth: 80, cursorLine: 2_003, lineNumberStyle: .absolute,
            lineNumberWidth: 5, signColWidth: 2, entries: entries)
    }

    private func row(id: UInt64, line: UInt32, type: GUIVisualRow.Kind = .normal) -> GUIVisualRow {
        GUIVisualRow(
            kind: type, rowId: id, bufLine: line,
            contentHash: UInt32(truncatingIfNeeded: id), text: "row \(id)", spans: []
        )
    }
}

/// Whole-source groups and payload-relative windowed equivalents for wrapped scroll regressions.
struct WrappedScrollFixture {
    var groups = [3, 1, 4]
    var fittedRows: UInt16 = 3
    var gutterColumns: UInt16 = 0
    var layoutGeneration: UInt32 = 1
    var scrollAck: UInt32 = 0

    var rows: [GUIVisualRow] {
        var result: [GUIVisualRow] = []
        for (line, groupCount) in groups.enumerated() {
            for ordinal in 0..<groupCount {
                let id = result.count + 1
                result.append(GUIVisualRow(
                    kind: ordinal == 0 ? .normal : .wrapContinuation,
                    rowId: UInt64(id), bufLine: UInt32(line), contentHash: UInt32(id),
                    text: "row \(id)", spans: []
                ))
            }
        }
        return result
    }

    func geometry(top: UInt32, continuation: UInt16, totalVisualRows: UInt32? = nil) -> GUIPaneGeometry {
        let rect = GUICellRect(row: 0, col: 0, width: 80, height: fittedRows)
        let text = GUICellRect(row: 0, col: gutterColumns, width: 80 - gutterColumns, height: fittedRows)
        return GUIPaneGeometry(
            windowId: 1, totalRect: rect, contentRect: rect, textRect: text,
            gutterRect: GUICellRect(row: 0, col: 0, width: gutterColumns, height: fittedRows), clipRect: rect,
            viewport: GUIViewportSummary(
                top: top, left: 0, rows: fittedRows, cols: 80, totalLines: UInt32(groups.count),
                visualRowOffset: UInt32(continuation), totalVisualRows: totalVisualRows ?? UInt32(groups.reduce(0, +))
            ),
            gutterMetrics: GUIGutterMetrics(lineNumberWidth: gutterColumns, signColWidth: 0), hitRegions: []
        )
    }

    func scroll(top: UInt32, continuation: UInt16, scrollSeq: UInt32 = 0) -> GUIScrollPresentation {
        GUIScrollPresentation(
            windowId: 1, resetRequired: false, anchorTop: top, anchorLeft: 0, anchorVisualRowOffset: continuation,
            visibleStartLine: top, visibleEndLine: UInt32(groups.count), overscanStartLine: 0,
            overscanEndLine: UInt32(groups.count), contentEpoch: 8, layoutGeneration: layoutGeneration,
            scrollSeq: scrollSeq, isWrapped: true, scrollAck: scrollAck
        )
    }

    func content(top: UInt32, continuation: UInt16, resident: Bool = true, rowPayload: [GUIVisualRow]? = nil) throws -> GUIWindowContent {
        let payload = rowPayload ?? rows
        let start = resident ? 0 : groups.prefix(Int(top)).reduce(Int(continuation), +)
        return GUIWindowContent(
            windowId: 1, fullRefresh: true, contentEpoch: 8,
            cursorRow: 0, cursorCol: 0, cursorShape: .block,
            rowStoreMode: resident ? .residentWrapped : .windowed, rows: Array(payload.dropFirst(start)),
            selection: nil, searchMatches: [], diagnosticUnderlines: [], documentHighlights: [],
            paneGeometry: geometry(top: top, continuation: continuation),
            scrollPresentation: scroll(top: top, continuation: resident ? continuation : 0)
        )
    }

    func delta(
        top: UInt32, continuation: UInt16, scrollSeq: UInt32 = 0, baseRowCount: UInt32? = nil,
        rowSplices: [GUIWindowRowSplice] = []
    ) -> GUIWindowRowsDelta {
        let count = UInt32(groups.reduce(0, +))
        return GUIWindowRowsDelta(
            windowId: 1, contentEpoch: 8, cursorVisible: true, cursorRow: 0, cursorCol: 0,
            cursorShape: .block, scrollLeft: 0, baseRowCount: baseRowCount ?? count, resultRowCount: count,
            rowSplices: rowSplices, selection: nil, searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [], lineAnnotations: [], paneGeometry: geometry(top: top, continuation: continuation),
            cursorline: nil, scrollPresentation: scroll(top: top, continuation: continuation, scrollSeq: scrollSeq)
        )
    }

    func semantics(
        rows: [GUIVisualRow], splices: [GUIResidentRowSplice] = [],
        cursor: GUIResidentCursor = GUIResidentCursor(eligible: true, row: 0, col: 0), selection: GUIResidentSelection? = nil
    ) -> GUIResidentSemanticsUpdate {
        let seed = splices.isEmpty
        let count = UInt32(rows.count)
        return GUIResidentSemanticsUpdate(
            version: 1, mode: seed ? 0 : 1, windowId: 1, contentEpoch: 8,
            baseRevision: seed ? 0 : 1, revision: seed ? 1 : 2, targetRowRevision: seed ? 1 : 2,
            rowCount: count, firstRowId: rows.first?.rowId ?? 0, lastRowId: rows.last?.rowId ?? 0,
            cursor: cursor, cursorline: nil, selection: selection,
            tabWidth: 2, activeGuideCol: 0, guideCols: [], rowSplices: splices,
            guideReplacements: [GUIResidentGuideReplacement(start: 0, end: count, runs: [
                GUIResidentGuideRun(start: 0, end: count, level: 0)
            ])],
            diagnostics: .replace([]), annotations: .replace([])
        )
    }
}
