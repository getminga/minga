import Foundation
import MingaProtocol
import MingaRustCore

/// Rasterization-independent command for one row the CoreText renderer draws: the viewport-clipped row and where it goes, settled before any atlas lookup or Metal buffer allocation.
package struct PreparedRowCommand: Sendable {
    /// Store index of the row: the coordinate of wire row references, semantics lookups and pointer hits.
    package let rowIndex: UInt32
    package let composedUTF16Start: Int
    package let composedUTF16End: Int
    /// Display-column origin of the first retained glyph, which may straddle the slice start.
    package let composedStartColumn: Int
    package let displayRow: UInt16
    /// Visible rows from the committed origin to this row, negative above it. The row's y position follows from it.
    package let presentationRow: Int
    package let gutterBufferLine: UInt32
    package let row: RenderRow
}

/// The rows one window draws this frame, read from the core around the locally presented viewport.
package struct RenderPreparationResult: Sendable {
    /// Visible ranks of the selected rows. Rows a closed fold hides are not selected, so the rows' store indices may skip.
    package let visibleRanks: Range<Int>
    /// The selected rows whole, in visible order; `commands` holds one command per row, in the same order.
    package let rows: [RenderRow]
    package let commands: [PreparedRowCommand]
    /// Visible rank of the committed origin; local scrolling changes the selected ranks, not this origin.
    package let originRank: Int
    /// Signed distance from the selected ranks' start to the committed origin, negative when the selection starts below it.
    package let overscanBeforeRows: Int
    package let decorationsVisited: Int

    /// Store indices from the first selected row through the last. Hidden rows inside it are not drawn.
    package var storeSpan: Range<Int> {
        guard let first = commands.first, let last = commands.last else { return 0..<0 }
        return Int(first.rowIndex)..<(Int(last.rowIndex) + 1)
    }
}

/// Selects and clips the rows a window draws. A row that fits the viewport whole is drawn from the core's bytes without decoding them; only a row that must be cut, or whose columns its bytes do not give, is decoded here.
package enum RenderRowPreparation {
    package static func decorationCount(window: CommittedWindow) -> Int {
        (window.selection == nil ? 0 : 1) + window.searchMatches.count +
            window.diagnosticUnderlines.count + window.documentHighlights.count +
            window.lineAnnotations.count
    }

    package static func prepare(
        window: CommittedWindow,
        fallbackVisibleRows: Int,
        overscanRows: Int,
        localOffsetRows: Double = 0,
        scrollLeft: Int = 0,
        viewportCols: Int = Int(UInt16.max)
    ) -> RenderPreparationResult {
        let origin = window.presentationRowOrigin
        let overscan = max(overscanRows, 0)
        // Select the local viewport in visible ranks, but keep row coordinates relative to the committed origin.
        // Fractional scrolling exposes one extra row. Work stays bounded regardless of travel distance or fold size.
        let localStart = Double(origin) + localOffsetRows
        let lower = Int(floor(localStart)) - overscan
        let upper = max(Int(ceil(localStart + Double(fallbackVisibleRows))) + overscan, lower)
        let selected = window.presentedRows(visibleRanks: lower..<upper)
        let first = selected.visibleRanks.lowerBound
        let clipStart = max(scrollLeft, 0)
        let clipWidth = max(viewportCols, 0)
        var rows: [RenderRow] = []
        var commands: [PreparedRowCommand] = []
        rows.reserveCapacity(selected.rows.count)
        commands.reserveCapacity(selected.rows.count)
        for (index, coreRow) in selected.rows.enumerated() {
            let row = RenderRow(coreRow)
            let slice = clipped(row: row, scrollLeft: clipStart, viewportCols: clipWidth, alignToGlyphStart: true)
            rows.append(row)
            commands.append(PreparedRowCommand(
                rowIndex: UInt32(coreRow.storeIndex),
                composedUTF16Start: slice.startUTF16,
                composedUTF16End: slice.startUTF16 + slice.utf16Count,
                composedStartColumn: slice.startColumn,
                displayRow: UInt16(clamping: index),
                presentationRow: first + index - origin,
                gutterBufferLine: row.bufLine,
                row: slice.row
            ))
        }
        return RenderPreparationResult(
            visibleRanks: selected.visibleRanks,
            rows: rows,
            commands: commands,
            originRank: origin,
            overscanBeforeRows: origin - first,
            decorationsVisited: decorationCount(window: window)
        )
    }

    /// Shipping viewport clipping for CoreText rows and their style spans.
    package static func clip(row: RenderRow, scrollLeft: Int, viewportCols: Int) -> RenderRow {
        clipped(row: row, scrollLeft: scrollLeft, viewportCols: viewportCols).row
    }

    /// Whether `row` draws whole without reading its text: it is empty, or unscrolled printable ASCII (one column a byte) that fits, with every span inside it.
    private static func fitsWhole(_ row: RenderRow, scrollLeft: Int, viewportCols: Int) -> Bool {
        let bytes = row.textByteCount
        if bytes == 0 { return true }
        guard scrollLeft == 0, bytes <= viewportCols else { return false }
        guard row.spans.allSatisfy({ $0.startCol < $0.endCol && Int($0.endCol) <= bytes }) else { return false }
        return row.isPrintableASCII
    }

    private static func clipped(
        row: RenderRow, scrollLeft: Int, viewportCols: Int, alignToGlyphStart: Bool = false
    ) -> (row: RenderRow, startUTF16: Int, utf16Count: Int, startColumn: Int) {
        let clipStart = max(scrollLeft, 0)
        let clipWidth = max(viewportCols, 0)
        // ASCII is one UTF-16 unit a byte, so a whole row's extent needs no decoding.
        if fitsWhole(row, scrollLeft: clipStart, viewportCols: clipWidth) { return (row, 0, row.textByteCount, 0) }
        let text = row.text
        // UTF-8 byte count bounds display width for an unstyled row.
        // Retain a fitting unscrolled row without walking its graphemes.
        if clipStart == 0, row.spans.isEmpty, text.utf8.count <= clipWidth { return (row, 0, text.utf16.count, 0) }
        let clipLimit = clipStart + clipWidth
        var column = 0
        var index = text.startIndex
        var start = text.endIndex
        var firstGlyphColumn = clipStart
        var end = text.endIndex
        // Stop at the right edge, keeping zero-width graphemes at either slice boundary.
        while clipWidth > 0, index < text.endIndex {
            let nextColumn = column + GUIDisplayColumnMap.width(of: text[index])
            // Drop a glyph that crosses the right edge. Its columns cannot carry spans in the slice.
            if nextColumn > clipLimit {
                end = index
                break
            }
            if start == text.endIndex, column <= clipStart,
               clipStart < nextColumn || clipStart == column {
                start = index
                firstGlyphColumn = column
            }
            column = nextColumn
            index = text.index(after: index)
        }
        let clipEnd = column
        guard start < end else {
            return (rebuilt(row, text: "", spans: [], startColumn: clipStart, endColumn: clipStart,
                            startUTF16: text.utf16.count), text.utf16.count, 0, clipStart)
        }
        // Reuse a whole unscrolled row only when every span survives normalization.
        if clipStart == 0, start == text.startIndex, end == text.endIndex,
           row.spans.allSatisfy({ $0.startCol < $0.endCol && Int($0.endCol) <= clipEnd }) {
            return (row, 0, text.utf16.count, 0)
        }
        let clippedText = String(text[start..<end])
        let startColumn = alignToGlyphStart ? firstGlyphColumn : clipStart
        let clippedSpans = row.spans.compactMap { span -> GUIHighlightSpan? in
            let start = Int(span.startCol)
            let end = Int(span.endCol)
            guard end > startColumn, start < clipEnd else { return nil }
            let newStart = UInt16(clamping: max(start - startColumn, 0))
            let newEnd = UInt16(clamping: min(end - startColumn, clipEnd - startColumn))
            guard newStart < newEnd else { return nil }
            return GUIHighlightSpan(startCol: newStart, endCol: newEnd, fg: span.fg, bg: span.bg,
                                    attrs: span.attrs, fontWeight: span.fontWeight, fontId: span.fontId)
        }
        let startUTF16 = start.utf16Offset(in: text)
        return (rebuilt(row, text: clippedText, spans: clippedSpans,
                        startColumn: startColumn, endColumn: clipEnd, startUTF16: startUTF16),
                startUTF16, clippedText.utf16.count, startColumn)
    }

    /// A rebuilt row is a slice of its source, so its hash covers the slice's extent as well as the source content.
    /// Text layouts and atlas textures are retained by row identity and hash; a row clipped at a narrower pane width
    /// must not hash like the same row clipped wider, or a widened pane keeps drawing the narrow slice (#4791).
    private static func rebuilt(_ row: RenderRow, text: String,
                                spans: [GUIHighlightSpan], startColumn: Int, endColumn: Int,
                                startUTF16: Int) -> RenderRow {
        var hasher = Hasher()
        hasher.combine(row.contentHash)
        hasher.combine(startColumn)
        hasher.combine(endColumn)
        hasher.combine(startUTF16)
        hasher.combine(text.utf16.count)
        // An inline object draws only when the slice holds all of it; its columns move with the slice.
        let objects = row.inlineObjects.compactMap { object -> GUIInlineObject? in
            let start = Int(object.startCol) - startColumn
            let end = Int(object.endCol) - startColumn
            guard start >= 0, Int(object.endCol) <= endColumn else { return nil }
            return GUIInlineObject(startCol: UInt16(start), endCol: UInt16(end), kind: object.kind, objectId: object.objectId,
                                   label: object.label, accessibilityLabel: object.accessibilityLabel)
        }
        return RenderRow(rowId: row.rowId, bufLine: row.bufLine, kind: row.kind,
                         contentHash: UInt32(truncatingIfNeeded: hasher.finalize()), text: text, spans: spans,
                         inlineObjects: objects)
    }
}
