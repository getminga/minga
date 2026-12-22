import Foundation

extension MingaStoreMode {
    /// Whether the store is the whole document, addressed by source-line counts.
    public var isResident: Bool { self != .windowed }
}

/// The store rows of a window that closed folds hide, and the projection between its two coordinate spaces.
///
/// A *store index* is a row's position in the core's store, hidden rows included; wire references and row reads use it. A *visible rank* is a store index less the hidden rows before it, defined only for a row that shows. Every presentation quantity counts visible ranks. Each query is a binary search over the ranges, so a fold costs nothing per row it hides.
public struct MingaHiddenRows: Sendable, Equatable {
    private let starts: [Int]
    private let ends: [Int]
    /// `hiddenBefore[i]` is the number of rows the ranges before range `i` hide; the last entry is the total.
    private let hiddenBefore: [Int]
    /// `visibleStarts[i]` is the visible rank of the first row after range `i`.
    private let visibleStarts: [Int]

    /// No hidden rows: store index and visible rank are the same number.
    public static let empty = MingaHiddenRows(ranges: [])

    /// The hidden store ranges, ascending and apart, as the core committed them.
    public init(ranges: [Range<Int>]) {
        var hiddenBefore = [0]
        var visibleStarts: [Int] = []
        hiddenBefore.reserveCapacity(ranges.count + 1)
        visibleStarts.reserveCapacity(ranges.count)
        for range in ranges {
            let hidden = hiddenBefore[hiddenBefore.count - 1]
            visibleStarts.append(range.lowerBound - hidden)
            hiddenBefore.append(hidden + range.count)
        }
        starts = ranges.map(\.lowerBound)
        ends = ranges.map(\.upperBound)
        self.hiddenBefore = hiddenBefore
        self.visibleStarts = visibleStarts
    }

    init(_ ranges: [MingaHiddenRange]) {
        self.init(ranges: ranges.map { Int($0.startRow)..<Int($0.startRow + $0.rowCount) })
    }

    public var isEmpty: Bool { starts.isEmpty }

    /// Total number of hidden rows.
    public var hiddenRowCount: Int { hiddenBefore[hiddenBefore.count - 1] }

    /// The hidden ranges as half-open store-index ranges, ascending.
    public var storeRanges: [Range<Int>] { zip(starts, ends).map { $0..<$1 } }

    /// Rows a store of `storeRowCount` rows shows.
    public func visibleRowCount(storeRowCount: Int) -> Int { max(storeRowCount - hiddenRowCount, 0) }

    /// This list without `removed`, if it holds it, and with `added` hidden too, if it is not empty. A fold animation presents a fold partly open this way.
    public func replacing(_ removed: Range<Int>, with added: Range<Int>) -> MingaHiddenRows {
        var ranges = storeRanges.filter { $0 != removed }
        if !added.isEmpty {
            ranges.append(added)
            ranges.sort { $0.lowerBound < $1.lowerBound }
        }
        return MingaHiddenRows(ranges: ranges)
    }

    public func isHidden(storeIndex: Int) -> Bool {
        let range = rangesStarting(atOrBefore: storeIndex)
        return range > 0 && storeIndex < ends[range - 1]
    }

    /// The visible rank of the row at `storeIndex`, or nil when a fold hides it.
    public func visibleRank(ofStoreIndex storeIndex: Int) -> Int? {
        let range = rangesStarting(atOrBefore: storeIndex)
        if range > 0 && storeIndex < ends[range - 1] { return nil }
        return storeIndex - hiddenBefore[range]
    }

    /// The store index of the row at visible rank `rank`. A rank past the last visible row maps past the store's end by the same distance.
    public func storeIndex(ofVisibleRank rank: Int) -> Int {
        rank + hiddenBefore[Self.count(in: visibleStarts, atOrBelow: rank)]
    }

    /// The first row at or after `storeIndex` that shows.
    public func firstVisibleStoreIndex(atOrAfter storeIndex: Int) -> Int {
        let range = rangesStarting(atOrBefore: storeIndex)
        return range > 0 && storeIndex < ends[range - 1] ? ends[range - 1] : storeIndex
    }

    /// The last row at or before `storeIndex` that shows. Row 0 never hides, so this is total for a non-negative index.
    public func lastVisibleStoreIndex(atOrBefore storeIndex: Int) -> Int {
        let range = rangesStarting(atOrBefore: storeIndex)
        return range > 0 && storeIndex < ends[range - 1] ? starts[range - 1] - 1 : storeIndex
    }

    /// The runs of store indices that show the visible ranks `ranks`, in order, skipping hidden rows without visiting them.
    public func storeRuns(showingVisibleRanks ranks: Range<Int>) -> [Range<Int>] {
        guard !ranks.isEmpty else { return [] }
        var runs: [Range<Int>] = []
        var remaining = ranks.count
        var start = storeIndex(ofVisibleRank: ranks.lowerBound)
        var next = rangesStarting(atOrBefore: start)
        while remaining > 0 {
            let end = next < starts.count ? min(starts[next], start + remaining) : start + remaining
            runs.append(start..<end)
            remaining -= end - start
            guard next < starts.count else { break }
            start = ends[next]
            next += 1
        }
        return runs
    }

    private func rangesStarting(atOrBefore storeIndex: Int) -> Int { Self.count(in: starts, atOrBelow: storeIndex) }

    private static func count(in values: [Int], atOrBelow value: Int) -> Int {
        var low = 0
        var high = values.count
        while low < high {
            let mid = (low + high) / 2
            if values[mid] <= value { low = mid + 1 } else { high = mid }
        }
        return low
    }
}

/// One store row of a window, read in place from the snapshot that holds it. Its text is never copied unless `text` is asked for: `withText` lends the core's own bytes, so a texture cache keyed by `contentHash` can be consulted before any decoding.
public struct MingaWindowRow: Sendable {
    let snapshot: MingaEditorSnapshot
    let windowID: UInt16
    /// The row's position in the store, hidden rows included.
    public let storeIndex: Int
    /// The wire row type: 0 normal, 1 fold header, 2 virtual line, 3 block, 4 wrap continuation.
    public let rowType: UInt8
    public let rowID: UInt64
    /// The source line the row is on now: the line it was sent with in a windowed store, its group's first line in a resident one.
    public let bufLine: UInt32
    /// The line the row was sent with, which a resident store's later splices may have moved it from.
    public let sentBufLine: UInt32
    public let contentHash: UInt32
    /// The source lines the row stands for: 1 for a normal row, the lines a fold header covers, 0 for every other row.
    public let sourceLineCount: Int
    public let spanCount: Int
    public let inlineObjectCount: Int
    /// The length of the row's UTF-8 text in bytes.
    public let textByteCount: Int

    /// Lends the row's UTF-8 text, which the core already checked. The buffer must not escape `body`.
    public func withText<Result>(_ body: (UnsafeBufferPointer<UInt8>) throws -> Result) rethrows -> Result {
        if let result = try snapshot.withRow(windowID: windowID, index: storeIndex, { _, bytes in try body(bytes) }) {
            return result
        }
        return try body(UnsafeBufferPointer(start: nil, count: 0))
    }

    /// The row's text, decoded.
    public var text: String { withText { String(decoding: $0, as: UTF8.self) } }

    /// The row's highlight spans.
    public var spans: [RowSpan] { snapshot.rowSpans(windowID: windowID, index: storeIndex, count: spanCount) }

    /// The row's inline objects.
    public var inlineObjects: [MingaInlineObject] {
        inlineObjectCount == 0 ? [] : snapshot.inlineObjects(windowID: windowID, index: storeIndex)
    }

    /// Whether the row shows source text: a normal row, a fold header or a wrap continuation.
    public var showsSourceText: Bool { rowType == 0 || rowType == 1 || rowType == 4 }

    /// Whether the row shows source line `line`. A fold header shows every line it stands for.
    public func showsSource(line: UInt32) -> Bool {
        switch rowType {
        case 0, 4: line == bufLine
        case 1: line >= bufLine && Int(line - bufLine) < sourceLineCount
        default: false
        }
    }
}

/// The rows a window presents for a run of visible ranks: row `i` shows rank `visibleRanks.lowerBound + i`.
public struct MingaPresentedRows: Sendable {
    /// The ranks the rows show, clamped to the rows the store presents.
    public let visibleRanks: Range<Int>
    /// The rows in visible order; each carries its store index and current source line.
    public let rows: [MingaWindowRow]
}

/// One store row read without its text or spans: where it is, and what identifies its rendering.
public struct MingaPresentedRowHeader: Sendable, Equatable {
    public let storeIndex: Int
    /// The row's current source line, as `MingaWindowRow.bufLine` gives it.
    public let line: UInt32
    public let rowID: UInt64
    public let contentHash: UInt32
    /// The wire row type: 0 normal, 1 fold start, 2 virtual line, 3 block, 4 wrap continuation.
    public let rowType: UInt8
    public let sourceLines: UInt32
}

/// What a resident window's semantics hold for a range of store rows: the cursor and cursor line when they fall in it, and the selection.
public struct MingaSemanticSlice: Sendable, Equatable {
    public let range: Range<Int>
    public let cursor: (row: UInt32, col: UInt16)?
    public let cursorline: MingaResidentSemantics.Cursorline?
    public let selection: MingaResidentSemantics.Selection?

    public static func == (lhs: MingaSemanticSlice, rhs: MingaSemanticSlice) -> Bool {
        lhs.range == rhs.range && lhs.cursor?.row == rhs.cursor?.row && lhs.cursor?.col == rhs.cursor?.col
            && lhs.cursorline == rhs.cursorline && lhs.selection == rhs.selection
    }
}

/// Everything one editor window draws, built from an immutable `MingaEditorSnapshot` and a window id.
///
/// It is a value of the snapshot alone, with no main-actor state, so it can be built on any thread. Building it reads the window's scalars, overlays, geometry, scroll presentation, hidden rows, gutter, guides, semantics and pane chrome once, and computes the per-frame scroll facts (presentation origin, anchor rank, last text line, maximum top) once. Rows are read in place, and every scroll query goes through the core's line index, so each costs time logarithmic in the row count (plus, for the queries that clamp inside a line, the rows of that line's group).
///
/// The queries keep the names and answers of `GUIWindowContent` in MingaProtocol, so the renderer can move onto this value without changing what it draws.
public struct MingaWindowProjection: Sendable {
    public let snapshot: MingaEditorSnapshot
    public let windowID: UInt16
    public let window: MingaEditorWindow
    public let mode: MingaStoreMode
    public let geometry: MingaPaneGeometry?
    public let scrollPresentation: MingaScrollPresentation?
    public private(set) var hiddenRows: MingaHiddenRows
    public let searchMatches: [MingaOverlayRange]
    public let diagnostics: [MingaOverlayRange]
    public let documentHighlights: [MingaOverlayRange]
    public let annotations: [MingaWindowAnnotation]
    public let sourceLineShifts: [MingaSourceLineShift]
    public let semantics: MingaResidentSemantics?
    /// The text presentation identity, pane labels, accessibility and task cursors the chrome keeps beside the window.
    public let paneChrome: MingaPaneChrome?
    public let gutter: MingaEditorGutter?
    public let indentGuides: MingaIndentGuides?
    public let authorship: MingaAuthorship?

    /// Visible rank of the committed anchor in a resident store of either mode. Nil for a windowed store, an anchor the store cannot place, or one a fold hides. Local scrolling in a resident store counts from it.
    public private(set) var residentAnchorRank: Int?
    /// Visible rank of the committed origin: presentation row 0 shows the row at this rank.
    public private(set) var presentationRowOrigin: Int
    /// Visible rank of the row that carries the document's last line of text in a resident store, or nil for a windowed or empty store. A line a fold hides answers with the row that shows it.
    public private(set) var lastTextLineRank: Int?
    /// Last visible rank a local scroll may bring to the top of a resident store, or nil for a windowed store or a window without geometry.
    public private(set) var residentMaxTop: Int?
    /// Store index of the row that carries the document's last line of text in a windowed store whose rows reach the end of the document, or nil.
    public private(set) var windowedLastTextLineIndex: Int?

    /// The projection of window `windowID` of `snapshot`, or nil when the snapshot holds no such window.
    public init?(snapshot: MingaEditorSnapshot, windowID: UInt16) {
        guard let window = snapshot.window(id: windowID) else { return nil }
        self.snapshot = snapshot
        self.windowID = windowID
        self.window = window
        mode = MingaStoreMode(rawValue: window.storeMode) ?? .windowed
        geometry = snapshot.geometry(windowID: windowID)
        scrollPresentation = snapshot.scrollPresentation(windowID: windowID)
        hiddenRows = window.hiddenRangeCount == 0 ? .empty : MingaHiddenRows(snapshot.hiddenRanges(windowID: windowID))
        searchMatches = window.searchMatchCount == 0 ? [] : snapshot.searchMatches(windowID: windowID)
        diagnostics = window.diagnosticCount == 0 ? [] : snapshot.diagnostics(windowID: windowID)
        documentHighlights = window.documentHighlightCount == 0 ? [] : snapshot.documentHighlights(windowID: windowID)
        annotations = window.annotationCount == 0 ? [] : snapshot.annotations(windowID: windowID)
        sourceLineShifts = window.sourceLineShiftCount == 0 ? [] : snapshot.sourceLineShifts(windowID: windowID)
        semantics = window.hasSemantics ? snapshot.semantics(windowID: windowID) : nil
        paneChrome = snapshot.paneChrome(windowID: windowID)
        let gutter = snapshot.gutter(windowID: windowID)
        self.gutter = gutter
        indentGuides = snapshot.indentGuides(windowID: windowID)
        authorship = gutter?.hasAuthorship == true ? snapshot.authorship(windowID: windowID) : nil

        // The per-frame facts, each computed once here; they read only what is set above.
        residentAnchorRank = nil
        presentationRowOrigin = 0
        lastTextLineRank = nil
        residentMaxTop = nil
        windowedLastTextLineIndex = nil
        computeFrameFacts()
    }

    /// Computes the per-frame facts from what is set; each reads only the facts computed before it.
    private mutating func computeFrameFacts() {
        residentAnchorRank = Self.residentAnchor(of: self)
        presentationRowOrigin = Self.origin(of: self)
        lastTextLineRank = Self.lastTextLineRank(of: self)
        residentMaxTop = Self.maxTop(of: self)
        windowedLastTextLineIndex = Self.windowedLastTextLineIndex(of: self)
    }

    /// This window drawn with `presented` hiding rows instead of the committed list, as a fold that is still opening or closing presents it for a moment. Nothing reads it as editor state.
    public func presenting(hiddenRows presented: MingaHiddenRows) -> MingaWindowProjection {
        var copy = self
        copy.hiddenRows = presented
        copy.computeFrameFacts()
        return copy
    }

    // MARK: Window scalars

    public var contentEpoch: UInt32 { window.contentEpoch }
    public var cursorVisible: Bool { window.cursorVisible }
    public var cursorRow: UInt16 { window.cursorRow }
    public var cursorCol: UInt16 { window.cursorCol }
    /// The cursor shape wire byte: 0 block, 1 beam, 2 underline.
    public var cursorShape: UInt8 { window.cursorShape }
    public var scrollLeft: UInt16 { window.scrollLeft }
    public var selection: MingaEditorWindow.Selection? { window.selection }
    public var cursorline: MingaEditorWindow.Cursorline? { window.cursorline }
    /// Whether `sourceLineShifts` are an exact row splice's rather than a replacement's.
    public var sourceLineShiftsKnown: Bool { window.sourceLineShiftsKnown }
    /// The document's last line of text, as the core rebases a pending scroll line by it.
    public var lastTextSourceLine: UInt32 { window.lastTextLine }

    /// Store rows, hidden rows included.
    public var rowCount: Int { window.rowCount }
    /// The sum of the rows' source-line counts.
    public var sourceLineCount: Int { Int(clamping: window.lineTotal) }
    /// Rows the store presents: its rows less the ones closed folds hide.
    public var presentationRowCount: Int { hiddenRows.visibleRowCount(storeRowCount: rowCount) }
    /// The committed anchor's rank in a wrapped resident store, which hides no rows.
    public var wrappedResidentAnchor: Int? { mode == .residentWrapped ? residentAnchorRank : nil }
    /// Whether the BEAM presents this window wrapped.
    public var isWrapped: Bool { (scrollPresentation?.flags ?? 0) & 0x02 != 0 }

    /// Visible ranks of the committed viewport's rows.
    public var visibleRanks: Range<Int> {
        let start = presentationRowOrigin
        let end = start + Int(geometry?.viewportRows ?? 0)
        return start..<max(min(end, presentationRowCount), start)
    }

    // MARK: Rows

    /// Store row `storeIndex`, hidden or not, on its current source line.
    public func row(at storeIndex: Int) -> MingaWindowRow? {
        guard storeIndex >= 0, storeIndex < rowCount, let line = snapshot.rowLine(windowID: windowID, index: storeIndex) else { return nil }
        return makeRow(storeIndex, line: line)
    }

    private func makeRow(_ storeIndex: Int, line: UInt32) -> MingaWindowRow? {
        snapshot.withRow(windowID: windowID, index: storeIndex) { view, text in
            MingaWindowRow(
                snapshot: snapshot, windowID: windowID, storeIndex: storeIndex, rowType: view.rowType, rowID: view.rowID,
                bufLine: line, sentBufLine: view.bufLine, contentHash: view.contentHash, sourceLineCount: Int(view.sourceLines),
                spanCount: view.spanCount, inlineObjectCount: view.inlineObjectCount, textByteCount: text.count
            )
        }
    }

    /// The rows shown at the visible ranks `ranks`, clamped to the rows the store presents. Each visible run costs one line lookup and then walks its rows, so it never visits a hidden row and never sums the rows above it.
    public func presentedRows(visibleRanks ranks: Range<Int>) -> MingaPresentedRows {
        let shown = clampedVisibleRanks(ranks)
        var rows: [MingaWindowRow] = []
        rows.reserveCapacity(shown.count)
        forEachPresentedRow(visibleRanks: shown) { index, line, _ in
            guard let made = makeRow(index, line: line) else { return true }
            rows.append(made)
            return true
        }
        return MingaPresentedRows(visibleRanks: shown, rows: rows)
    }

    /// The header of each row the visible ranks `ranks` show, with its store index and current source line, in visible order, read with one call for each run of rows a closed fold does not split, without their text or spans. A reader that already holds a row's rendering by its id and content hash reads nothing more for it.
    public func presentedRowHeaders(visibleRanks ranks: Range<Int>) -> [MingaPresentedRowHeader] {
        let shown = clampedVisibleRanks(ranks)
        var headers: [MingaPresentedRowHeader] = []
        headers.reserveCapacity(shown.count)
        for run in hiddenRows.storeRuns(showingVisibleRanks: shown) {
            snapshot.appendRowHeaders(windowID: windowID, rows: run, to: &headers)
        }
        return headers
    }

    /// Store row `storeIndex` on source line `line`, as `presentedRowHeaders(visibleRanks:)` placed it.
    public func row(at storeIndex: Int, line: UInt32) -> MingaWindowRow? {
        guard storeIndex >= 0, storeIndex < rowCount else { return nil }
        return makeRow(storeIndex, line: line)
    }

    /// The visible ranks of `ranks` the store has.
    public func clampedVisibleRanks(_ ranks: Range<Int>) -> Range<Int> {
        let count = presentationRowCount
        let lower = min(max(ranks.lowerBound, 0), count)
        return lower..<min(max(ranks.upperBound, lower), count)
    }

    /// Visits each store row the visible ranks show, carrying each run's source line forward from its first row, until `body` returns false. A run stops at a row it cannot read.
    private func forEachPresentedRow(visibleRanks ranks: Range<Int>, _ body: (Int, UInt32, WindowRowView) -> Bool) {
        runs: for run in hiddenRows.storeRuns(showingVisibleRanks: ranks) {
            guard let first = run.first, var line = snapshot.rowLine(windowID: windowID, index: first) else { continue }
            var linesBefore = mode.isResident ? snapshot.linesBefore(windowID: windowID, index: first) : 0
            for index in run {
                guard let row = snapshot.withRow(windowID: windowID, index: index, { view, _ in view }) else { continue runs }
                if mode.isResident {
                    if row.sourceLines > 0 { line = UInt32(clamping: linesBefore) }
                    linesBefore += Int(row.sourceLines)
                } else {
                    line = row.bufLine
                }
                guard body(index, line, row) else { return }
            }
        }
    }

    /// The row shown at a presentation row, counted from the committed origin. It may lie outside the committed viewport.
    public func row(atPresentationRow presentationRow: Int) -> MingaWindowRow? {
        row(at: hiddenRows.storeIndex(ofVisibleRank: presentationRowOrigin + presentationRow))
    }

    // MARK: Source lines

    /// The group source line `line` resolves to in a resident store, or nil for a windowed store or a line the store does not hold.
    public func group(containingSourceLine line: Int) -> MingaLineGroup? {
        guard mode.isResident else { return nil }
        return snapshot.lineGroup(windowID: windowID, line: line)
    }

    /// The first store row of `bufferLine`, or `rowCount` when no row has it. A resident store answers the first row of the line's group, which a closed fold may hide.
    public func lowerBound(bufferLine: UInt32) -> Int {
        snapshot.firstRowOfLine(windowID: windowID, line: bufferLine)
    }

    /// The store row a resident anchor names: the first row of the line's group plus `offset`, while still on that line. Nil for a windowed store or an anchor the store cannot place.
    public func anchorRank(sourceLine line: Int, visualRowOffset offset: Int) -> Int? {
        guard mode.isResident, line >= 0, offset >= 0, let line = UInt32(exactly: line), let offset = UInt32(exactly: offset) else { return nil }
        return snapshot.resolveAnchor(windowID: windowID, line: line, offset: offset)
    }

    /// Store index of a source anchor in a resident store, or nil for a windowed store or an anchor the store cannot place. The row may be hidden. An empty store places only line 0 with no offset, at row 0.
    public func residentStoreIndex(anchorLine line: UInt32, visualRowOffset offset: Int) -> Int? {
        guard mode.isResident else { return nil }
        if rowCount == 0 { return line == 0 && offset == 0 ? 0 : nil }
        return anchorRank(sourceLine: Int(line), visualRowOffset: offset)
    }

    /// Visible rank of a source anchor in a resident store, or nil when the store cannot place it or a fold hides it.
    public func residentRank(anchorLine line: UInt32, visualRowOffset offset: Int) -> Int? {
        residentStoreIndex(anchorLine: line, visualRowOffset: offset).flatMap { hiddenRows.visibleRank(ofStoreIndex: $0) }
    }

    /// The count-bearing row that shows source line `line`: the line's own, or when a fold hides it, the count row of the row that shows just before the hidden range, normally the fold header. Nil for a line the store does not hold.
    public func shownCountRow(ofSourceLine line: Int) -> MingaWindowRow? {
        guard var group = group(containingSourceLine: line) else { return nil }
        if hiddenRows.isHidden(storeIndex: group.countRow) {
            let before = hiddenRows.lastVisibleStoreIndex(atOrBefore: group.countRow)
            guard let row = row(at: before), let shown = self.group(containingSourceLine: Int(row.bufLine)) else { return nil }
            group = shown
        }
        return row(at: group.countRow)
    }

    /// The source line whose drawn row shows `line`: the line itself, or the line of the fold header that hides it.
    public func shownSourceLine(_ line: UInt32) -> UInt32 {
        shownCountRow(ofSourceLine: Int(line))?.bufLine ?? line
    }

    /// Resolves `(line, offset)` to a visible rank in a resident store, clamping the line to the store and the offset to the line's group when narrower wrapping shrank it. Nil when a fold hides the line or the store is windowed or empty.
    public func residentClampedRank(anchorLine line: UInt32, visualRowOffset offset: Int) -> (rank: Int, clampedOffset: UInt16)? {
        guard mode.isResident else { return nil }
        let totalLines = sourceLineCount
        guard totalLines > 0 else { return nil }
        let clampedLine = min(Int(line), max(totalLines - 1, 0))
        guard let group = group(containingSourceLine: clampedLine) else { return nil }
        if hiddenRows.isHidden(storeIndex: group.countRow) { return nil }
        let clampedOffset: Int
        if mode == .residentWrapped || (clampedLine == 0 && group.firstRow < group.countRow) {
            clampedOffset = min(max(offset, 0), lastRowOfGroup(group) - group.firstRow)
        } else {
            clampedOffset = 0
        }
        let storeIndex = group.firstRow + clampedOffset
        guard let rank = hiddenRows.visibleRank(ofStoreIndex: storeIndex) else { return nil }
        return (rank, UInt16(clamping: clampedOffset))
    }

    /// The last store row of `group`: the row before the next counting row, or the store's last row.
    private func lastRowOfGroup(_ group: MingaLineGroup) -> Int {
        var probe = group.countRow + 1
        while probe < rowCount, let count = snapshot.withRow(windowID: windowID, index: probe, { view, _ in view.sourceLines }), count == 0 {
            probe += 1
        }
        return probe - 1
    }

    /// Converts a visible rank into a `(line, offset, rowID)` scroll target. A resident store clamps the rank to its rows; a windowed one answers nil outside them.
    public func scrollTarget(atVisibleRank rank: Int) -> (line: UInt32, offset: UInt16, rowID: UInt64)? {
        let count = presentationRowCount
        guard count > 0 else { return nil }
        if !mode.isResident && (rank < 0 || rank >= count) { return nil }
        let storeIndex = hiddenRows.storeIndex(ofVisibleRank: min(max(rank, 0), count - 1))
        guard let row = row(at: storeIndex) else { return nil }
        if mode.isResident {
            let group = group(containingSourceLine: Int(row.bufLine))
            let firstRank = group?.firstRow ?? storeIndex
            let offset: UInt16
            if mode == .residentWrapped || (row.bufLine == 0 && storeIndex < (group?.countRow ?? storeIndex)) {
                offset = UInt16(clamping: max(0, storeIndex - firstRank))
            } else {
                offset = 0
            }
            return (row.bufLine, offset, row.rowID)
        }
        if isWrapped {
            let firstIndex = lowerBound(bufferLine: row.bufLine)
            guard let firstRow = self.row(at: firstIndex), firstRow.bufLine == row.bufLine else { return nil }
            return (row.bufLine, UInt16(clamping: max(0, storeIndex - firstIndex)), row.rowID)
        }
        return (row.bufLine, 0, row.rowID)
    }

    /// Where a scroll to a source line lands for a visible top rank in an unwrapped resident store: the rank of the first shown row of the rank's group and that group's line. A row a fold hides the line of snaps to the line that shows the fold.
    public func residentLineScrollTarget(nearRank rank: Int) -> (rank: Int, line: UInt32)? {
        guard mode == .resident, let row = row(at: hiddenRows.storeIndex(ofVisibleRank: rank)),
              let shown = shownCountRow(ofSourceLine: Int(row.bufLine)) else { return nil }
        let groupStart = lowerBound(bufferLine: shown.bufLine)
        guard let groupRank = hiddenRows.visibleRank(ofStoreIndex: hiddenRows.firstVisibleStoreIndex(atOrAfter: groupStart)) else { return nil }
        return (groupRank, shown.bufLine)
    }

    // MARK: Gutter

    /// The gutter entry the renderer draws on store row `storeIndex`: a dense gutter's entry for that row, or for a resident gutter the entry of the line the row carries the count of (the core's exception for the line, else a plain line number). A resident row that stands for no line draws none.
    public func gutterEntry(atStoreIndex storeIndex: Int) -> MingaGutterEntry? {
        guard let gutter else { return nil }
        guard let resident = gutter.resident else {
            return snapshot.gutterDenseEntry(windowID: windowID, index: storeIndex)
        }
        guard let row = row(at: storeIndex), row.sourceLineCount > 0, row.bufLine < resident.lineCount else { return nil }
        return snapshot.gutterEntry(windowID: windowID, line: row.bufLine) ?? .residentDefault(line: row.bufLine)
    }

    // MARK: Resident semantics

    /// What the semantics hold for store rows `range`: the cursor when it is eligible and in range, the cursor line when it is in range, and the selection.
    public func semanticSlice(_ range: Range<Int>) -> MingaSemanticSlice? {
        guard let semantics else { return nil }
        let cursor = semantics.cursorEligible && range.contains(Int(semantics.cursorRow)) ? (semantics.cursorRow, semantics.cursorCol) : nil
        let cursorline = semantics.cursorline.flatMap { range.contains(Int($0.row)) ? $0 : nil }
        return MingaSemanticSlice(range: range, cursor: cursor, cursorline: cursorline, selection: semantics.selection)
    }

    /// The indent-guide level of store row `row`.
    public func semanticGuideLevel(row: Int) -> UInt16? { snapshot.semanticGuideLevel(windowID: windowID, row: row) }

    /// The resident diagnostics that cover store row `row`.
    public func semanticDiagnostics(row: Int) -> [MingaResidentDiagnostic] {
        guard row >= 0, let row = UInt32(exactly: row) else { return [] }
        return snapshot.semanticDiagnostics(windowID: windowID, row: row)
    }

    /// The resident annotations on store row `row`.
    public func semanticAnnotations(row: Int) -> [MingaWindowAnnotation] {
        guard row >= 0, let row = UInt32(exactly: row) else { return [] }
        return snapshot.semanticAnnotations(windowID: windowID, row: row)
    }

    // MARK: Per-frame facts

    private static func residentAnchor(of p: MingaWindowProjection) -> Int? {
        guard let presentation = p.scrollPresentation else { return nil }
        switch p.mode {
        case .windowed: return nil
        case .resident: guard !p.isWrapped else { return nil }
        case .residentWrapped: guard p.isWrapped else { return nil }
        }
        return p.residentStoreIndex(anchorLine: presentation.anchorTop, visualRowOffset: Int(presentation.anchorVisualRowOffset))
            .flatMap { p.hiddenRows.visibleRank(ofStoreIndex: $0) }
    }

    private static func origin(of p: MingaWindowProjection) -> Int {
        if p.mode == .residentWrapped { return p.wrappedResidentAnchor ?? 0 }
        guard let presentation = p.scrollPresentation else { return 0 }
        let count = p.rowCount
        let anchored = p.lowerBound(bufferLine: presentation.anchorTop) + Int(presentation.anchorVisualRowOffset)
        let origin = anchored < count ? anchored : p.lowerBound(bufferLine: presentation.visibleStartLine)
        // A committed anchor never hides; a fallback line may, and then the row that shows before the fold presents it.
        let shown = origin < count ? p.hiddenRows.lastVisibleStoreIndex(atOrBefore: origin) : origin
        return p.hiddenRows.visibleRank(ofStoreIndex: shown) ?? 0
    }

    private static func lastTextLineRank(of p: MingaWindowProjection) -> Int? {
        guard p.mode.isResident, p.sourceLineCount > 0,
              let shown = p.shownCountRow(ofSourceLine: Int(p.window.lastTextLine)) else { return nil }
        return p.hiddenRows.visibleRank(ofStoreIndex: shown.storeIndex)
    }

    /// Like Neovim, Zed and VS Code, a resident store scrolls past its end until the row of its last line of text is at the top; when the rows from there do not fill the pane, until the last row is on the bottom row. A committed anchor further down stays where the BEAM put it.
    private static func maxTop(of p: MingaWindowProjection) -> Int? {
        guard let geometry = p.geometry, p.mode.isResident else { return nil }
        let count = p.presentationRowCount
        let lastLine = p.lastTextLineRank ?? max(count - 1, 0)
        return max(lastLine, count - Int(geometry.viewportRows), p.residentAnchorRank ?? 0, 0)
    }

    /// The rule of `lastTextLineRank` applied to a windowed store's sent buffer lines: the line before an empty last line shows in the nearest row before it that stands for a line, its own row or a fold header that covers it.
    private static func windowedLastTextLineIndex(of p: MingaWindowProjection) -> Int? {
        guard p.mode == .windowed, let totalLines = p.geometry?.viewportTotalLines, totalLines > 0 else { return nil }
        let lastLine = totalLines - 1
        let lastIndex = p.lowerBound(bufferLine: lastLine)
        guard let last = p.row(at: lastIndex), last.bufLine == lastLine else { return nil }
        guard lastLine > 0, last.textByteCount == 0 else { return lastIndex }
        var index = lastIndex - 1
        while index >= 0, let row = p.row(at: index) {
            if row.sourceLineCount > 0 { return row.showsSource(line: lastLine - 1) ? index : lastIndex }
            index -= 1
        }
        return lastIndex
    }
}
