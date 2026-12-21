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
    /// Objects retained by the same horizontally clipped commands the renderer draws.
    package let inlineObjectCount: Int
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

/// The rows one window drew last, each read from the core and clipped once, so a later draw reads from the core only what changed.
///
/// A draw of the same committed rows (the window's `rowsIdentity`, which a commit that leaves the rows alone keeps) reads nothing from the core and decodes nothing. A draw after a commit that changed rows reads each shown row's header, one small read a row, and reads in full only a row whose id and content hash it does not hold, so an ordinary edit reads the edited row. A draw at another clip re-clips the rows it holds. Each draw keeps only the rows it drew, so the cache holds one viewport's rows, and the snapshots they borrow from, however far a local scroll travels.
package struct PreparedRowCache {
    fileprivate struct Entry {
        let storeIndex: Int
        let row: RenderRow
        let clipStart: Int
        let clipWidth: Int
        let slice: RenderRow
        let startUTF16: Int
        let utf16Count: Int
        let startColumn: Int
    }

    fileprivate var rowsIdentity: UUID?
    /// The rows the last draw drew, in visible order, so by ascending store index.
    fileprivate var entries: [Entry] = []
    /// Rows the last draw read in full from the core because it did not hold them.
    package fileprivate(set) var lastMisses = 0
    /// Row headers the last draw read from the core to match the rows it held after a commit that changed rows.
    package fileprivate(set) var lastHeaderReads = 0

    package init() {}

    /// Rows held for the next draw.
    package var count: Int { entries.count }
}

private extension PreparedRowCache.Entry {
    /// This entry for the same row moved to source line `line`, as a splice above it moves it.
    func placed(onLine line: UInt32) -> PreparedRowCache.Entry {
        PreparedRowCache.Entry(storeIndex: storeIndex, row: row.placed(onLine: line), clipStart: clipStart, clipWidth: clipWidth,
                               slice: slice.placed(onLine: line), startUTF16: startUTF16, utf16Count: utf16Count, startColumn: startColumn)
    }

    /// This entry for the same row at store index `index`, as a splice before it moves it.
    func at(_ index: Int) -> PreparedRowCache.Entry {
        index == storeIndex ? self : PreparedRowCache.Entry(storeIndex: index, row: row, clipStart: clipStart, clipWidth: clipWidth,
                                                            slice: slice, startUTF16: startUTF16, utf16Count: utf16Count, startColumn: startColumn)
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
        var cache = PreparedRowCache()
        return prepare(window: window, fallbackVisibleRows: fallbackVisibleRows, overscanRows: overscanRows,
                       localOffsetRows: localOffsetRows, scrollLeft: scrollLeft, viewportCols: viewportCols, cache: &cache)
    }

    /// The rows `window` draws, reusing the ones `cache` holds from the last draw of the same committed rows at the same clip, and leaving in `cache` the ones this draw drew.
    package static func prepare(
        window: CommittedWindow,
        fallbackVisibleRows: Int,
        overscanRows: Int,
        localOffsetRows: Double = 0,
        scrollLeft: Int = 0,
        viewportCols: Int = Int(UInt16.max),
        cache: inout PreparedRowCache
    ) -> RenderPreparationResult {
        let origin = window.presentationRowOrigin
        let overscan = max(overscanRows, 0)
        // Select the local viewport in visible ranks, but keep row coordinates relative to the committed origin.
        // Fractional scrolling exposes one extra row. Work stays bounded regardless of travel distance or fold size.
        let localStart = Double(origin) + localOffsetRows
        let lower = Int(floor(localStart)) - overscan
        let upper = max(Int(ceil(localStart + Double(fallbackVisibleRows))) + overscan, lower)
        let shown = window.projection.clampedVisibleRanks(lower..<upper)
        let first = shown.lowerBound
        let clipStart = max(scrollLeft, 0)
        let clipWidth = max(viewportCols, 0)
        var kept: [PreparedRowCache.Entry] = []
        kept.reserveCapacity(shown.count)
        let held = cache.entries
        var misses = 0
        var headerReads = 0
        var rows: [RenderRow] = []
        var commands: [PreparedRowCommand] = []
        var inlineObjectCount = 0
        rows.reserveCapacity(shown.count)
        commands.reserveCapacity(shown.count)

        func clippedEntry(_ row: RenderRow, storeIndex: Int) -> PreparedRowCache.Entry {
            let slice = clipped(row: row, scrollLeft: clipStart, viewportCols: clipWidth, alignToGlyphStart: true)
            return PreparedRowCache.Entry(storeIndex: storeIndex, row: row, clipStart: clipStart, clipWidth: clipWidth, slice: slice.row,
                                          startUTF16: slice.startUTF16, utf16Count: slice.utf16Count, startColumn: slice.startColumn)
        }
        func append(_ held: PreparedRowCache.Entry, storeIndex: Int) {
            let entry = held.clipStart == clipStart && held.clipWidth == clipWidth ? held.at(storeIndex) : clippedEntry(held.row, storeIndex: storeIndex)
            kept.append(entry)
            let index = rows.count
            rows.append(entry.row)
            inlineObjectCount += entry.slice.inlineObjects.count
            commands.append(PreparedRowCommand(
                rowIndex: UInt32(storeIndex),
                composedUTF16Start: entry.startUTF16,
                composedUTF16End: entry.startUTF16 + entry.utf16Count,
                composedStartColumn: entry.startColumn,
                displayRow: UInt16(clamping: index),
                presentationRow: first + index - origin,
                gutterBufferLine: entry.row.bufLine,
                row: entry.slice
            ))
        }

        if cache.rowsIdentity == window.rowsIdentity {
            // The same committed rows: the ranks map to store rows through the hidden rows alone, the held rows are walked beside them in store order, and only a row the last draw did not draw is read.
            var next = 0
            for run in window.hiddenRows.storeRuns(showingVisibleRanks: shown) {
                for storeIndex in run {
                    while next < held.count, held[next].storeIndex < storeIndex { next += 1 }
                    if next < held.count, held[next].storeIndex == storeIndex {
                        append(held[next], storeIndex: storeIndex)
                    } else {
                        guard let coreRow = window.row(at: storeIndex) else { break }
                        misses += 1
                        append(clippedEntry(RenderRow(coreRow), storeIndex: storeIndex), storeIndex: storeIndex)
                    }
                }
            }
        } else {
            // Rows changed: match each shown row to a held one by its id and content hash, and read in full only the rows that do not match. Rows keep their order, so the held rows are walked beside the shown ones, and looked up by id only after a row the walk does not find.
            let headers = window.projection.presentedRowHeaders(visibleRanks: shown)
            headerReads = headers.count
            var next = 0
            var byID: [UInt64: Int]?
            for header in headers {
                var match: PreparedRowCache.Entry?
                if next < held.count, held[next].row.rowId == header.rowID {
                    match = held[next]
                    next += 1
                } else {
                    if byID == nil {
                        byID = Dictionary(held.enumerated().map { ($0.element.row.rowId, $0.offset) }, uniquingKeysWith: { first, _ in first })
                    }
                    if let found = byID?[header.rowID] {
                        match = held[found]
                        next = found + 1
                    }
                }
                if let entry = match, entry.row.contentHash == header.contentHash, entry.row.draws(rowType: header.rowType, sourceLines: header.sourceLines) {
                    append(entry.row.bufLine == header.line ? entry : entry.placed(onLine: header.line), storeIndex: header.storeIndex)
                } else if let coreRow = window.projection.row(at: header.storeIndex, line: header.line) {
                    misses += 1
                    append(clippedEntry(RenderRow(coreRow), storeIndex: header.storeIndex), storeIndex: header.storeIndex)
                }
            }
        }
        cache.rowsIdentity = window.rowsIdentity
        cache.entries = kept
        cache.lastMisses = misses
        cache.lastHeaderReads = headerReads
        return RenderPreparationResult(
            visibleRanks: shown,
            rows: rows,
            commands: commands,
            inlineObjectCount: inlineObjectCount,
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
