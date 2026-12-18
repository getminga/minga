import Foundation
import MingaProtocol
import MingaRustCore
import Testing

/// Compares the core-backed `MingaWindowProjection` with what Swift's `GUIWindowContent` and `ResidentRowStore` give for the same wire bytes, field by field and query by query.
///
/// Where the two legitimately differ, the comparison says why rather than bending either side:
/// - `lastTextSourceLine` of a windowed store: the core takes the viewport's last line, Swift the sum of the windowed rows' counts. Only a resident store's value is used (to rebase a pending scroll line after an exact splice), so only that is compared.
/// - `sourceLineShiftsKnown` is the core's own record of an exact row splice; Swift derives it from `rowsUpdate == .splices`. Both are compared only for a resident store, where Swift reads them, and after an overlay delta the core knows the shifts are none where Swift keeps the previous frame's kind.
/// - A row's text: the core holds checked UTF-8 and Swift a `String`, compared byte for byte.
/// - Accessibility: a delta without an accessibility section keeps the window's accessibility in the core, where Swift's content then holds none, and a label that is not UTF-8 reads with U+FFFD from the core where Swift drops it. Both are behaviour changes #5941 makes visible, so only a content that carries a section, and a label the core read without U+FFFD, is compared.
/// - Pane labels: the core keeps text it cannot read as UTF-8 with U+FFFD, and a review source path as the BEAM's bytes, where Swift holds a `String`; the path is compared as its UTF-8.
enum WindowProjectionParity {
    /// How much of each window to compare. `exhaustive` checks every line, rank and offset; otherwise a spread of them, so a large window stays fast.
    struct Coverage {
        var exhaustive = true
        var offsets = 0...3

        func samples(_ range: ClosedRange<Int>) -> [Int] {
            guard !exhaustive, range.count > 64 else { return Array(range) }
            let step = max(range.count / 48, 1)
            var values = Array(stride(from: range.lowerBound, through: range.upperBound, by: step))
            values += Array(range.lowerBound...min(range.lowerBound + 8, range.upperBound))
            values += Array(max(range.upperBound - 8, range.lowerBound)...range.upperBound)
            return Array(Set(values)).sorted()
        }
    }

    /// The gutter entry Swift's renderer draws on store row `rowIndex` (`Wire.GutterEntries.entry(visualRow:rowIndex:)`).
    static func swiftGutterEntry(_ gutter: Wire.WindowGutter, row: GUIVisualRow, rowIndex: Int) -> Wire.GutterEntry? {
        guard gutter.entries.residentIdentity != nil else { return gutter.entries.entry(rowIndex: rowIndex) }
        guard row.sourceLineCount > 0 else { return nil }
        return gutter.entries.entry(rowIndex: Int(row.bufLine))
    }

    static func describe(_ entry: Wire.GutterEntry?) -> String? {
        entry.map { "\($0.bufLine) \($0.displayType.rawValue) \($0.signType.rawValue) \($0.foldEndLine.map(String.init) ?? "-") \($0.signType == .annotation ? $0.signFg : 0) \($0.signText)" }
    }

    static func describe(_ entry: MingaGutterEntry?) -> String? {
        entry.map { "\($0.bufLine) \($0.displayType) \($0.signType) \($0.foldEnd.map(String.init) ?? "-") \($0.signType == 8 ? $0.signRGB : 0) \($0.signText)" }
    }

    static func describe(_ row: MingaWindowRow?) -> String? {
        row.map { "\($0.storeIndex) \($0.rowID) \($0.rowType) \($0.bufLine) \($0.contentHash) \($0.sourceLineCount) \($0.text)" }
    }

    static func describe(storeIndex: Int, _ row: GUIVisualRow?) -> String? {
        row.map { "\(storeIndex) \($0.rowId) \($0.rowType.rawValue) \($0.bufLine) \($0.contentHash) \($0.sourceLineCount) \($0.text)" }
    }

    /// Checks the projection of `content`'s window in `snapshot` against `content` and the gutter Swift committed beside it. Returns the number of queries compared.
    @discardableResult
    static func assertParity(
        content: GUIWindowContent, gutter: Wire.WindowGutter?, snapshot: MingaEditorSnapshot, context: String,
        coverage: Coverage = Coverage(), semantics: ResidentSemanticStore? = nil, indentGuides: IndentGuideData? = nil
    ) -> Int {
        let id = content.windowId
        guard let projection = MingaWindowProjection(snapshot: snapshot, windowID: id) else {
            Issue.record("\(context): no projection for window \(id)")
            return 0
        }
        var compared = 0
        func check<Value: Equatable>(_ name: String, _ core: Value, _ swift: Value) {
            compared += 1
            if core != swift { Issue.record("\(context): projection \(name): core \(core) != swift \(swift)") }
        }
        let store = content.rowStore

        // Window scalars and lists.
        check("mode", projection.mode.rawValue, store.mode == .windowed ? 0 : store.mode == .resident ? 1 : 2)
        check("contentEpoch", projection.contentEpoch, content.contentEpoch)
        check("cursor", [projection.cursorRow, projection.cursorCol], [content.cursorRow, content.cursorCol])
        check("cursorVisible", projection.cursorVisible, content.cursorVisible)
        check("cursorShape", projection.cursorShape, content.cursorShape.rawValue)
        check("scrollLeft", projection.scrollLeft, content.scrollLeft)
        check("rowCount", projection.rowCount, store.count)
        check("sourceLineCount", projection.sourceLineCount, store.sourceLineCount)
        check("hiddenRows", projection.hiddenRows.storeRanges, content.hiddenRows.storeRanges)
        check("selection", projection.selection.map { [UInt16($0.type), $0.startRow, $0.startCol, $0.endRow, $0.endCol] },
              content.selection.map { [UInt16($0.type.rawValue), $0.startRow, $0.startCol, $0.endRow, $0.endCol] })
        check("cursorline", projection.cursorline.map { "\($0.row) \($0.rgb)" }, content.cursorline.map { "\($0.row) \($0.bg)" })
        check("searchMatches", projection.searchMatches.map { [$0.startRow, $0.startCol, $0.endCol, UInt16($0.kind)] },
              content.searchMatches.map { [$0.row, $0.startCol, $0.endCol, $0.isCurrent ? 1 : 0] })
        check("diagnostics", projection.diagnostics.map { [$0.startRow, $0.startCol, $0.endRow, $0.endCol, UInt16($0.kind)] },
              content.diagnosticUnderlines.map { [$0.startRow, $0.startCol, $0.endRow, $0.endCol, UInt16($0.severity.rawValue)] })
        check("documentHighlights", projection.documentHighlights.map { [$0.startRow, $0.startCol, $0.endRow, $0.endCol, UInt16($0.kind)] },
              content.documentHighlights.map { [$0.startRow, $0.startCol, $0.endRow, $0.endCol, UInt16($0.kind.rawValue)] })
        check("annotations", projection.annotations.map { "\($0.row) \($0.kind) \($0.fg) \($0.bg) \($0.text)" },
              content.lineAnnotations.map { "\($0.row) \($0.kind.rawValue) \($0.fg) \($0.bg) \($0.text)" })
        check("viewport", projection.geometry.map { [$0.viewportTop, UInt32($0.viewportRows), $0.viewportTotalLines, $0.viewportTotalVisualRows] },
              content.paneGeometry.map { [$0.viewport.top, UInt32($0.viewport.rows), $0.viewport.totalLines, $0.viewport.totalVisualRows] })
        check("scroll anchor", projection.scrollPresentation.map { [$0.anchorTop, UInt32($0.anchorVisualRowOffset), $0.visibleStartLine, UInt32($0.flags)] },
              content.scrollPresentation.map { [$0.anchorTop, UInt32($0.anchorVisualRowOffset), $0.visibleStartLine,
                                                 ($0.resetRequired ? 1 : 0) | ($0.isWrapped ? 2 : 0) | ($0.canPanHorizontally ? 4 : 0)] })
        check("task cursors", (projection.paneChrome?.taskCursors ?? []).map { "\($0.rowID) \($0.column) \($0.labelColumn) \($0.title) \($0.label)" },
              content.mingaCursors.map { "\($0.rowID) \($0.column) \($0.labelColumn) \($0.title) \($0.label)" })
        let pane = projection.paneChrome
        check("fileIdentity", pane?.fileIdentity.map { "\($0.basename) \($0.directory) \($0.qualifier) \($0.flags)" },
              content.fileIdentity.map { "\($0.basename) \($0.directory) \($0.qualifier) \(($0.isFocused ? 1 : 0) | ($0.isModified ? 2 : 0) | ($0.showsLabel ? 4 : 0))" })
        check("fileIcon", pane?.fileIcon.map { "\($0.icon) \($0.rgb)" }, content.fileIcon.map { "\($0.icon) \($0.color)" })
        check("reviewSource", pane?.reviewSource.map { "\($0.ordinal) \($0.total) \(String(decoding: $0.path, as: UTF8.self))" },
              content.reviewSource.map { "\($0.ordinal) \($0.total) \($0.path)" })
        let carriesAccessibility = content.accessibilityGeneration != 0 || !content.accessibilityLabel.isEmpty
            || !content.accessibilitySelectionRanges.isEmpty || content.accessibilityCursor != nil
        if carriesAccessibility {
            check("accessibilityGeneration", pane?.accessibilityGeneration ?? 0, content.accessibilityGeneration)
            if !(pane?.accessibility?.label ?? "").contains("\u{FFFD}") {
                check("accessibilityLabel", pane?.accessibility?.label ?? "", content.accessibilityLabel)
            }
            check("accessibilityRanges", (pane?.accessibility?.ranges ?? []).map { [UInt32($0.row), $0.startUTF16, $0.endUTF16] },
                  content.accessibilitySelectionRanges.map { [UInt32($0.row), $0.startUTF16, $0.endUTF16] })
            check("accessibilityCursor", pane?.accessibleCursor.map { "\($0.row) \($0.utf16)" }, content.accessibilityCursor.map { "\($0.row) \($0.utf16)" })
        }
        if let indentGuides {
            check("indentGuides", projection.indentGuides.map { "\($0.tabWidth) \($0.activeGuideCol) \($0.guideCols) \($0.indentLevels ?? [])" },
                  "\(indentGuides.tabWidth) \(indentGuides.activeGuideCol) \(indentGuides.guideCols) \(indentGuides.lineIndentLevels)")
        }
        if store.mode.isResident {
            check("sourceLineShifts", projection.sourceLineShifts.map { "\($0.startLine) \($0.deletedLines) \($0.insertedLines) \($0.previousLastTextLine)" },
                  content.sourceLineShifts.map { "\($0.startLine) \($0.deletedLines) \($0.insertedLines) \($0.previousLastTextLine)" })
            // An overlay delta (0xA0) moves no line, so the core records its shifts as known to be none, where Swift keeps the rows update of the frame before it. Swift reads the flag only with a changed buffer sequence, which an overlay delta never carries, so nothing differs on screen.
            if content.rowsUpdate == .splices || !projection.sourceLineShiftsKnown {
                check("sourceLineShiftsKnown", projection.sourceLineShiftsKnown, content.rowsUpdate == .splices)
            } else {
                check("sourceLineShifts known after an overlay delta", projection.sourceLineShifts.isEmpty, true)
            }
            check("lastTextSourceLine", projection.lastTextSourceLine, content.lastTextSourceLine)
        }

        // Per-frame scroll facts.
        check("presentationRowCount", projection.presentationRowCount, content.presentationRowCount)
        check("residentAnchorRank", projection.residentAnchorRank, content.residentAnchorRank)
        check("wrappedResidentAnchor", projection.wrappedResidentAnchor, content.wrappedResidentAnchor)
        check("presentationRowOrigin", projection.presentationRowOrigin, content.presentationRowOrigin)
        check("residentMaxTop", projection.residentMaxTop, content.residentMaxTop)
        check("lastTextLineRank", projection.lastTextLineRank, content.lastTextLineRank)
        check("windowedLastTextLineIndex", projection.windowedLastTextLineIndex, content.windowedLastTextLineIndex)

        // Rows, read in place, on their current lines.
        let rowIndices = coverage.samples(0...max(store.count - 1, 0)).filter { $0 < store.count }
        for index in rowIndices {
            check("row \(index)", describe(projection.row(at: index)), describe(storeIndex: index, store.row(at: index)))
            if let row = projection.row(at: index), let swift = store.row(at: index) {
                check("row \(index) bytes", row.withText { Array($0) }, Array(swift.text.utf8))
                check("row \(index) spans", row.spans.map { [UInt32($0.startCol), UInt32($0.endCol), $0.fg, $0.bg, UInt32($0.attrs), UInt32($0.fontWeight), UInt32($0.fontID)] },
                      swift.spans.map { [UInt32($0.startCol), UInt32($0.endCol), $0.fg, $0.bg, UInt32($0.attrs), UInt32($0.fontWeight), UInt32($0.fontId)] })
                check("row \(index) inline objects", row.inlineObjects.map { "\($0.startCol) \($0.endCol) \($0.kind) \($0.objectID) \($0.label)" },
                      swift.inlineObjects.map { "\($0.startCol) \($0.endCol) \($0.kind.rawValue) \($0.objectId) \($0.label)" })
                check("row \(index) shows source", row.showsSourceText, swift.showsSourceText)
            }
            if let semantics {
                check("semantic guide level at row \(index)", projection.semanticGuideLevel(row: index), semantics.guideLevel(at: index))
                check("semantic diagnostics at row \(index)", projection.semanticDiagnostics(row: index).map { "\($0.startRow) \($0.startCol) \($0.endRow) \($0.endCol) \($0.severity)" },
                      semantics.diagnostics(at: index).map { "\($0.startRow) \($0.startCol) \($0.endRow) \($0.endCol) \($0.severity.rawValue)" })
                check("semantic annotations at row \(index)", projection.semanticAnnotations(row: index).map { "\($0.row) \($0.kind) \($0.fg) \($0.bg) \($0.text)" },
                      semantics.annotations(at: index).map { "\($0.row) \($0.kind.rawValue) \($0.fg) \($0.bg) \($0.text)" })
            }
            if let gutter {
                let swiftEntry = store.row(at: index).flatMap { swiftGutterEntry(gutter, row: $0, rowIndex: index) }
                check("gutter entry at row \(index)", describe(projection.gutterEntry(atStoreIndex: index)), describe(swiftEntry))
            }
        }
        check("row past the end", describe(projection.row(at: store.count)), describe(storeIndex: store.count, store.row(at: store.count)))

        if let semantics {
            let core = projection.semantics
            check("semantics", core.map { [UInt64($0.contentEpoch), UInt64($0.revision), UInt64($0.rowRevision), UInt64($0.rowCount), $0.firstRowID, $0.lastRowID, UInt64($0.tabWidth), UInt64($0.activeGuideCol)] },
                  [UInt64(semantics.contentEpoch), UInt64(semantics.revision), UInt64(semantics.rowRevision), UInt64(semantics.rowCount), semantics.firstRowId, semantics.lastRowId, UInt64(semantics.tabWidth), UInt64(semantics.activeGuideCol)])
            check("semantic guide columns", core?.guideCols, semantics.guideCols)
            for range in [0..<store.count, 0..<min(store.count, 10), max(store.count - 5, 0)..<store.count] {
                let slice = projection.semanticSlice(range)
                let swift = semantics.slice(range)
                check("semantic slice \(range) cursor", slice?.cursor.map { "\($0.row) \($0.col)" }, swift.cursor.map { "\($0.row) \($0.col)" })
                check("semantic slice \(range) cursorline", slice?.cursorline.map { "\($0.row) \($0.rgb)" }, swift.cursorline.map { "\($0.row) \($0.bg)" })
                check("semantic slice \(range) selection", slice?.selection.map { "\($0.type) \($0.startRow) \($0.startCol) \($0.endRow) \($0.endCol)" },
                      swift.selection.map { "\($0.type.rawValue) \($0.startRow) \($0.startCol) \($0.endRow) \($0.endCol)" })
            }
        }

        // The rows a viewport draws, by visible rank.
        let count = content.presentationRowCount
        var windows: [Range<Int>] = [0..<count, content.presentationRowOrigin..<(content.presentationRowOrigin + Int(content.paneGeometry?.viewport.rows ?? 0)), -3..<2, (count - 2)..<(count + 3)]
        if count > 40 { windows.append((count / 2)..<(count / 2 + 30)) }
        for ranks in windows where coverage.exhaustive || ranks.count <= 64 {
            let core = projection.presentedRows(visibleRanks: ranks)
            let swift = content.presentedRows(visibleRanks: ranks)
            check("presented ranks \(ranks)", core.visibleRanks, swift.visibleRanks)
            check("presented rows \(ranks)", core.rows.map { describe($0) }, zip(swift.storeIndices, swift.rows).map { describe(storeIndex: $0, $1) })
        }
        for presentationRow in [-1, 0, 1, 5, 23, 24] {
            let swift = content.row(atPresentationRow: presentationRow)
            check("row at presentation row \(presentationRow)", describe(projection.row(atPresentationRow: presentationRow)),
                  swift.flatMap { describe(storeIndex: $0.storeIndex, $0.row) })
        }

        // Every scroll query, at many ranks and lines.
        for rank in coverage.samples(-2...(count + 1)) {
            let core = projection.scrollTarget(atVisibleRank: rank)
            let swift = content.scrollTarget(atVisibleRank: rank)
            check("scrollTarget(\(rank))", core.map { "\($0.line) \($0.offset) \($0.rowID)" }, swift.map { "\($0.line) \($0.offset) \($0.rowID)" })
            if rank >= 0 && rank < count {
                let coreLine = projection.residentLineScrollTarget(nearRank: rank)
                let swiftLine = content.residentLineScrollTarget(nearRank: rank)
                check("residentLineScrollTarget(\(rank))", coreLine.map { "\($0.rank) \($0.line)" }, swiftLine.map { "\($0.rank) \($0.line)" })
            }
        }
        let lines = store.sourceLineCount
        let lineSamples = coverage.samples(0...(lines + 1))
        for line in lineSamples {
            let lineU32 = UInt32(line)
            let coreGroup = projection.group(containingSourceLine: line)
            let swiftGroup = store.group(containingSourceLine: line)
            check("group(\(line))", coreGroup.map { [$0.firstRow, $0.countRow, $0.firstLine, $0.lineCount] },
                  swiftGroup.map { [$0.firstRank, $0.countRowRank, $0.firstLine, $0.lineCount] })
            check("lowerBound(\(line))", projection.lowerBound(bufferLine: lineU32), store.lowerBound(bufferLine: lineU32))
            check("shownCountRow(\(line))", describe(projection.shownCountRow(ofSourceLine: line)),
                  content.shownCountRow(ofSourceLine: line).flatMap { describe(storeIndex: $0.storeIndex, $0.row) })
            check("shownSourceLine(\(line))", projection.shownSourceLine(lineU32), content.shownSourceLine(lineU32))
            for offset in coverage.offsets {
                check("anchorRank(\(line), \(offset))", projection.anchorRank(sourceLine: line, visualRowOffset: offset),
                      store.mode.isResident ? store.anchorRank(sourceLine: line, visualRowOffset: offset) : nil)
                check("residentStoreIndex(\(line), \(offset))", projection.residentStoreIndex(anchorLine: lineU32, visualRowOffset: offset),
                      content.residentStoreIndex(anchorLine: lineU32, visualRowOffset: offset))
                check("residentRank(\(line), \(offset))", projection.residentRank(anchorLine: lineU32, visualRowOffset: offset),
                      content.residentRank(anchorLine: lineU32, visualRowOffset: offset))
                let core = projection.residentClampedRank(anchorLine: lineU32, visualRowOffset: offset)
                let swift = content.residentClampedRank(anchorLine: lineU32, visualRowOffset: offset)
                check("residentClampedRank(\(line), \(offset))", core.map { "\($0.rank) \($0.clampedOffset)" }, swift.map { "\($0.rank) \($0.clampedOffset)" })
            }
        }
        // Lines past any the store holds clamp or refuse the same way.
        for line in [UInt32(lines + 5), UInt32.max] {
            check("residentClampedRank(\(line), 0)", projection.residentClampedRank(anchorLine: line, visualRowOffset: 0).map { "\($0.rank) \($0.clampedOffset)" },
                  content.residentClampedRank(anchorLine: line, visualRowOffset: 0).map { "\($0.rank) \($0.clampedOffset)" })
            check("lowerBound(\(line))", projection.lowerBound(bufferLine: line), store.lowerBound(bufferLine: line))
        }

        // Visible ranks and store indices agree on every presented row.
        for rank in coverage.samples(0...(count + 2)) {
            check("storeIndex(ofVisibleRank: \(rank))", projection.hiddenRows.storeIndex(ofVisibleRank: rank), content.hiddenRows.storeIndex(ofVisibleRank: rank))
        }
        for index in rowIndices {
            check("visibleRank(ofStoreIndex: \(index))", projection.hiddenRows.visibleRank(ofStoreIndex: index), content.hiddenRows.visibleRank(ofStoreIndex: index))
        }
        return compared
    }
}
