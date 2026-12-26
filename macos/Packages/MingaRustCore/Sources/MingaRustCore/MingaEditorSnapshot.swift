import CMingaMacosCore
import Foundation

/// The committed editor panes of one published frame, as the shared Rust core holds them: every window's rows, cursor, overlays, geometry, scroll presentation and resident semantics, what the chrome keeps beside each window (its gutter with its marks, indent guides, text presentation identity, pane labels, accessibility and task cursors), and the editor-wide facts (cursor shape, gutter separator, split separators, the frame's presentation target).
///
/// A snapshot never changes: later frames replace the session's model, not this one. It shares the core's committed windows rather than copying them and frees them on `deinit`, so it is cheap to take once per published frame and safe to read on any thread. Row text is read in place through `withRow`; every other accessor copies its values out. Display text that is not UTF-8 reads with U+FFFD; bytes the shell might send back (a review source path, a task cursor target) are kept as `Data`.
public final class MingaEditorSnapshot: @unchecked Sendable {
    // The Rust value behind `handle` is immutable and `Sync`; nothing writes through it.
    let handle: OpaquePointer

    init?(_ handle: OpaquePointer?) {
        guard let handle else { return nil }
        self.handle = handle
    }

    deinit {
        minga_editor_snapshot_free(handle)
    }

    private func read<Raw>(_ raw: Raw, _ body: (inout Raw) -> Bool) -> Raw? {
        var value = raw
        return body(&value) ? value : nil
    }

    private func list<Raw, Value>(_ count: Int, _ raw: Raw, _ read: (Int, inout Raw) -> Bool, _ map: (Raw) -> Value) -> [Value] {
        guard count > 0 else { return [] }
        var values: [Value] = []
        values.reserveCapacity(count)
        for index in 0..<count {
            var value = raw
            if read(index, &value) { values.append(map(value)) }
        }
        return values
    }

    // MARK: Windows

    /// The committed window ids, ascending.
    public var windowIDs: [UInt16] {
        list(Int(minga_editor_snapshot_window_count(handle)), UInt16(0), { minga_editor_snapshot_window_id(handle, $0, &$1) }, { $0 })
    }

    /// The active editor window: the focus owner's window when the snapshot holds it, else the window whose gutter is active.
    public var activeWindowID: UInt16? {
        read(UInt16(0)) { minga_editor_snapshot_active_window_id(handle, &$0) }
    }

    /// `windowID`'s scalars and list counts, or `nil` when the snapshot holds no such window.
    public func window(id windowID: UInt16) -> MingaEditorWindow? {
        read(CMingaMacosCore.MingaEditorWindow()) { minga_editor_snapshot_window(handle, windowID, &$0) }.map(MingaEditorWindow.init)
    }

    /// `windowID`'s pane geometry with its hit regions, or `nil` when the window holds none.
    public func geometry(windowID: UInt16) -> MingaPaneGeometry? {
        guard let raw = read(CMingaMacosCore.MingaPaneGeometry(), { minga_editor_snapshot_geometry(handle, windowID, &$0) }) else { return nil }
        let regions = list(raw.hit_region_count, CMingaMacosCore.MingaHitRegion(), { minga_editor_snapshot_hit_region(handle, windowID, $0, &$1) }) {
            MingaHitRegion(kind: $0.kind, rect: MingaCellRect($0.rect), id: $0.id)
        }
        return MingaPaneGeometry(raw, hitRegions: regions)
    }

    /// `windowID`'s scroll presentation as sent, or `nil` when the window holds none.
    public func scrollPresentation(windowID: UInt16) -> MingaScrollPresentation? {
        read(CMingaMacosCore.MingaScrollPresentation()) { minga_editor_snapshot_scroll_presentation(handle, windowID, &$0) }.map(MingaScrollPresentation.init)
    }

    /// The store rows closed folds hide in `windowID`, ascending.
    public func hiddenRanges(windowID: UInt16) -> [MingaHiddenRange] {
        let count = window(id: windowID)?.hiddenRangeCount ?? 0
        return list(count, CMingaMacosCore.MingaHiddenRange(), { minga_editor_snapshot_hidden_range(handle, windowID, $0, &$1) }) {
            MingaHiddenRange(startRow: $0.start_row, rowCount: $0.row_count)
        }
    }

    /// `windowID`'s search matches; `kind` is 1 for the current match.
    public func searchMatches(windowID: UInt16) -> [MingaOverlayRange] {
        overlays(windowID, \.searchMatchCount, minga_editor_snapshot_search_match)
    }

    /// `windowID`'s diagnostic ranges; `kind` is the severity byte.
    public func diagnostics(windowID: UInt16) -> [MingaOverlayRange] {
        overlays(windowID, \.diagnosticCount, minga_editor_snapshot_diagnostic)
    }

    /// `windowID`'s document highlights; `kind` is the highlight kind byte.
    public func documentHighlights(windowID: UInt16) -> [MingaOverlayRange] {
        overlays(windowID, \.documentHighlightCount, minga_editor_snapshot_document_highlight)
    }

    private func overlays(
        _ windowID: UInt16, _ count: KeyPath<MingaEditorWindow, Int>,
        _ read: (OpaquePointer?, UInt16, Int, UnsafeMutablePointer<CMingaMacosCore.MingaOverlayRange>?) -> Bool
    ) -> [MingaOverlayRange] {
        let count = window(id: windowID)?[keyPath: count] ?? 0
        return list(count, CMingaMacosCore.MingaOverlayRange(), { read(handle, windowID, $0, &$1) }, MingaOverlayRange.init)
    }

    /// `windowID`'s line annotations (section 0x07).
    public func annotations(windowID: UInt16) -> [MingaWindowAnnotation] {
        let count = window(id: windowID)?.annotationCount ?? 0
        return list(count, CMingaMacosCore.MingaWindowAnnotation(), { minga_editor_snapshot_annotation(handle, windowID, $0, &$1) }, MingaWindowAnnotation.init)
    }

    /// The source-line shifts `windowID`'s last row splice made, for rebasing a pending scroll line.
    public func sourceLineShifts(windowID: UInt16) -> [MingaSourceLineShift] {
        let count = window(id: windowID)?.sourceLineShiftCount ?? 0
        return list(count, CMingaMacosCore.MingaSourceLineShift(), { minga_editor_snapshot_source_line_shift(handle, windowID, $0, &$1) }) {
            MingaSourceLineShift(
                startLine: $0.start_line, deletedLines: $0.deleted_lines, insertedLines: $0.inserted_lines,
                previousLastTextLine: $0.previous_last_text_line, newLastTextLine: $0.new_last_text_line
            )
        }
    }

    // MARK: Rows

    /// Reads store row `index` of `windowID` (hidden rows included) in place. The buffer points into the snapshot's own row text and must not escape `body`.
    public func withRow<Result>(windowID: UInt16, index: Int, _ body: (WindowRowView, UnsafeBufferPointer<UInt8>) throws -> Result) rethrows -> Result? {
        guard index >= 0 else { return nil }
        var raw = CMingaMacosCore.MingaWindowRowView()
        guard minga_editor_snapshot_row(handle, windowID, index, &raw) else { return nil }
        return try body(WindowRowView(raw), UnsafeBufferPointer(start: raw.text_ptr, count: Int(raw.text_len)))
    }

    /// The row of `windowID` whose id is `rowID`, without its text.
    public func row(windowID: UInt16, rowID: UInt64) -> WindowRowView? {
        read(CMingaMacosCore.MingaWindowRowView()) { minga_editor_snapshot_row_by_id(handle, windowID, rowID, &$0) }.map(WindowRowView.init)
    }

    /// The highlight spans of store row `index` of `windowID`.
    public func rowSpans(windowID: UInt16, index: Int) -> [RowSpan] {
        guard let count = withRow(windowID: windowID, index: index, { view, _ in view.spanCount }) else { return [] }
        return rowSpans(windowID: windowID, index: index, count: count)
    }

    /// Appends the headers of store rows `rows` of `windowID` to `headers`, read in one call; a row past the store's end has none.
    func appendRowHeaders(windowID: UInt16, rows: Range<Int>, to headers: inout [MingaPresentedRowHeader]) {
        guard rows.lowerBound >= 0, !rows.isEmpty else { return }
        let count = rows.count
        var raw = [CMingaMacosCore.MingaRowHeader](repeating: .init(), count: count)
        let written = raw.withUnsafeMutableBufferPointer { minga_editor_snapshot_row_headers(handle, windowID, rows.lowerBound, $0.baseAddress, count) }
        for (offset, header) in raw.prefix(written).enumerated() {
            headers.append(MingaPresentedRowHeader(
                storeIndex: rows.lowerBound + offset, line: UInt32(clamping: header.line), rowID: header.row_id,
                contentHash: header.content_hash, rowType: header.row_type, sourceLines: header.source_lines
            ))
        }
    }

    /// The `count` highlight spans of store row `index` of `windowID`, read in one call; `count` is the row's `spanCount`.
    func rowSpans(windowID: UInt16, index: Int, count: Int) -> [RowSpan] {
        guard count > 0, index >= 0 else { return [] }
        var raw = [CMingaMacosCore.MingaRowSpan](repeating: .init(), count: count)
        let written = raw.withUnsafeMutableBufferPointer { minga_editor_snapshot_row_spans(handle, windowID, index, $0.baseAddress, count) }
        return raw.prefix(written).map(RowSpan.init)
    }

    /// The inline objects of store row `index` of `windowID`.
    public func inlineObjects(windowID: UInt16, index: Int) -> [MingaInlineObject] {
        guard let row = withRow(windowID: windowID, index: index, { view, _ in view }) else { return [] }
        return list(row.inlineObjectCount, CMingaMacosCore.MingaInlineObject(), { minga_editor_snapshot_row_inline_object(handle, windowID, index, $0, &$1) }) {
            MingaInlineObject(
                startCol: $0.start_col, endCol: $0.end_col, kind: $0.kind, objectID: $0.object_id,
                label: MingaText.display($0.label), accessibilityLabel: MingaText.display($0.accessibility_label)
            )
        }
    }

    // MARK: Line index

    /// The number of source lines in `windowID`'s store rows before row `index`, or the line total for an index at or past the end. Logarithmic in the row count.
    public func linesBefore(windowID: UInt16, index: Int) -> Int {
        Int(clamping: minga_editor_snapshot_lines_before(handle, windowID, UInt64(max(index, 0))))
    }

    /// The group that holds source line `line` of `windowID`, or nil when its store holds no more than `line` lines. Logarithmic in the row count.
    public func lineGroup(windowID: UInt16, line: Int) -> MingaLineGroup? {
        guard line >= 0 else { return nil }
        return read(CMingaMacosCore.MingaLineGroup()) { minga_editor_snapshot_line_group(handle, windowID, UInt64(line), &$0) }.map {
            MingaLineGroup(firstRow: Int($0.first_row), countRow: Int($0.count_row), firstLine: Int($0.first_line), lineCount: Int($0.line_count))
        }
    }

    /// The store row the resident anchor (`line`, `offset`) names in `windowID`: the first row of the line's group plus `offset` rows, while still on the group's first line. Nil when the store has no such line or the offset leaves it.
    public func resolveAnchor(windowID: UInt16, line: UInt32, offset: UInt32) -> Int? {
        read(UInt64(0)) { minga_editor_snapshot_resolve_anchor(handle, windowID, line, offset, &$0) }.map { Int($0) }
    }

    /// The clamped visible rank in this snapshot, or nil if the resident window or displayable target is absent.
    func residentClampedRank(windowID: UInt16, line: UInt32, offset: UInt16) -> Int? {
        read(UInt64(0)) { minga_editor_snapshot_resident_clamped_rank(handle, windowID, line, offset, &$0) }.map { Int($0) }
    }

    /// The source line store row `index` of `windowID` is on now: the line it was sent with in a windowed store, the first line of its group in a resident one. Logarithmic in the row count.
    public func rowLine(windowID: UInt16, index: Int) -> UInt32? {
        guard index >= 0 else { return nil }
        return read(UInt64(0)) { minga_editor_snapshot_row_line(handle, windowID, UInt64(index), &$0) }.map { UInt32(clamping: $0) }
    }

    /// The first store row of source line `line` in `windowID`, or the row count when no row has it. A resident store answers the first row of the line's group, which a closed fold may hide.
    public func firstRowOfLine(windowID: UInt16, line: UInt32) -> Int {
        Int(clamping: minga_editor_snapshot_first_row_of_line(handle, windowID, line))
    }

    // MARK: Resident semantics

    /// What the last `gui_resident_semantics` left for `windowID`, or `nil` when it holds none.
    public func semantics(windowID: UInt16) -> MingaResidentSemantics? {
        guard let raw = read(CMingaMacosCore.MingaResidentSemantics(), { minga_editor_snapshot_semantics(handle, windowID, &$0) }) else { return nil }
        let cols = list(raw.guide_col_count, UInt16(0), { minga_editor_snapshot_semantics_guide_col(handle, windowID, $0, &$1) }, { $0 })
        return MingaResidentSemantics(raw, guideCols: cols)
    }

    /// The indent-guide level of store row `row` of `windowID`'s semantics.
    public func semanticGuideLevel(windowID: UInt16, row: Int) -> UInt16? {
        guard row >= 0 else { return nil }
        return read(UInt16(0)) { minga_editor_snapshot_semantics_guide_level(handle, windowID, row, &$0) }
    }

    /// The resident diagnostics that cover store row `row` of `windowID`, by first row and then in the order sent.
    public func semanticDiagnostics(windowID: UInt16, row: UInt32) -> [MingaResidentDiagnostic] {
        let count = minga_editor_snapshot_semantics_diagnostic_count(handle, windowID, row)
        guard count > 0 else { return [] }
        var raw = [CMingaMacosCore.MingaResidentDiagnostic](repeating: .init(), count: count)
        let written = raw.withUnsafeMutableBufferPointer {
            minga_editor_snapshot_semantics_diagnostics(handle, windowID, row, $0.baseAddress, count)
        }
        return raw.prefix(written).map {
            MingaResidentDiagnostic(startRow: $0.start_row, startCol: $0.start_col, endRow: $0.end_row, endCol: $0.end_col, severity: $0.severity)
        }
    }

    /// The resident annotations on store row `row` of `windowID`, in the order sent.
    public func semanticAnnotations(windowID: UInt16, row: UInt32) -> [MingaWindowAnnotation] {
        let count = minga_editor_snapshot_semantics_annotation_count(handle, windowID, row)
        return list(count, CMingaMacosCore.MingaWindowAnnotation(), { minga_editor_snapshot_semantics_annotation(handle, windowID, row, $0, &$1) }, MingaWindowAnnotation.init)
    }

    // MARK: Beside each window

    /// What the chrome keeps beside `windowID` apart from its gutter and guides, or `nil` when it holds nothing for it.
    public func paneChrome(windowID: UInt16) -> MingaPaneChrome? {
        guard let raw = read(CMingaMacosCore.MingaPaneChrome(), { minga_editor_snapshot_pane_chrome(handle, windowID, &$0) }) else { return nil }
        let ranges = list(raw.accessibility_range_count, CMingaMacosCore.MingaAccessibilityRange(), { minga_editor_snapshot_accessibility_range(handle, windowID, $0, &$1) }) {
            MingaAccessibilityRange(row: $0.row, startUTF16: $0.start_utf16, endUTF16: $0.end_utf16)
        }
        let cursors = list(raw.minga_cursor_count, CMingaMacosCore.MingaTaskCursor(), { minga_editor_snapshot_task_cursor(handle, windowID, $0, &$1) }) {
            MingaTaskCursor(
                rowID: $0.row_id, column: $0.column, labelColumn: $0.label_column,
                title: MingaText.display($0.title), target: MingaText.data($0.target), label: MingaText.display($0.label)
            )
        }
        return MingaPaneChrome(raw, accessibilityRanges: ranges, taskCursors: cursors)
    }

    /// `windowID`'s committed gutter, or `nil` when the window has none. Its marks are read apart, with `overviewMarks(windowID:)` and `reviewMarks(windowID:)`, so a reader that kept them by id reads nothing more.
    public func gutter(windowID: UInt16) -> MingaEditorGutter? {
        read(CMingaMacosCore.MingaEditorGutter(), { minga_editor_snapshot_gutter(handle, windowID, &$0) }).map(MingaEditorGutter.init)
    }

    /// `windowID`'s diagnostic overview marks, ascending by line, read in one call.
    public func overviewMarks(windowID: UInt16) -> [MingaOverviewMark] {
        guard let count = gutter(windowID: windowID)?.overviewMarkCount, count > 0 else { return [] }
        // A document's thousands of diagnostics are copied once, from the core's buffer into the marks.
        return withUnsafeTemporaryAllocation(of: CMingaMacosCore.MingaOverviewMark.self, capacity: count) { raw in
            let written = minga_editor_snapshot_overview_marks(handle, windowID, raw.baseAddress, count)
            return Array(unsafeUninitializedCapacity: written) { marks, made in
                for index in 0..<written {
                    (marks.baseAddress! + index).initialize(to: MingaOverviewMark(line: raw[index].line, severity: raw[index].severity))
                }
                made = written
            }
        }
    }

    /// `windowID`'s review marks, in the order sent, read in one call.
    public func reviewMarks(windowID: UInt16) -> [MingaReviewMark] {
        guard let count = gutter(windowID: windowID)?.reviewMarkCount, count > 0 else { return [] }
        var raw = [CMingaMacosCore.MingaReviewMark](repeating: .init(), count: count)
        let written = raw.withUnsafeMutableBufferPointer { minga_editor_snapshot_review_marks(handle, windowID, $0.baseAddress, count) }
        return raw.prefix(written).map { MingaReviewMark(rowID: $0.row_id, kind: $0.kind) }
    }

    /// The gutter entry `windowID`'s gutter holds for source line `line`: a resident gutter's exception to its defaults, or a dense gutter's first entry for the line.
    public func gutterEntry(windowID: UInt16, line: UInt32) -> MingaGutterEntry? {
        read(CMingaMacosCore.MingaGutterEntry()) { minga_editor_snapshot_gutter_entry(handle, windowID, line, &$0) }.map(MingaGutterEntry.init)
    }

    /// Entry `index` of `windowID`'s dense gutter, in the order sent: the entry for store row `index` of its windowed rows. Nil for a resident gutter.
    public func gutterDenseEntry(windowID: UInt16, index: Int) -> MingaGutterEntry? {
        guard index >= 0 else { return nil }
        return read(CMingaMacosCore.MingaGutterEntry()) { minga_editor_snapshot_gutter_dense_entry(handle, windowID, index, &$0) }.map(MingaGutterEntry.init)
    }

    /// `windowID`'s committed authorship, or `nil` when its gutter carries none.
    public func authorship(windowID: UInt16) -> MingaAuthorship? {
        guard let pointer = minga_editor_snapshot_authorship(handle, windowID) else { return nil }
        return MingaAuthorship(owner: self, pointer: pointer)
    }

    /// `windowID`'s last `gui_indent_guides`, or `nil` when it has none.
    public func indentGuides(windowID: UInt16) -> MingaIndentGuides? {
        guard let raw = read(CMingaMacosCore.MingaIndentGuides(), { minga_editor_snapshot_indent_guides(handle, windowID, &$0) }) else { return nil }
        let cols = list(raw.guide_col_count, UInt16(0), { minga_editor_snapshot_indent_guide_col(handle, windowID, $0, &$1) }, { $0 })
        let levels: [UInt8]? = raw.has_levels
            ? list(raw.level_count, UInt8(0), { minga_editor_snapshot_indent_level(handle, windowID, $0, &$1) }, { $0 })
            : nil
        return MingaIndentGuides(tabWidth: raw.tab_width, activeGuideCol: raw.active_guide_col, guideCols: cols, indentLevels: levels)
    }

    // MARK: Editor-wide

    /// What no single window owns: the cursor shape, gutter separator, split separators, the frame's presentation target, line spacing and cursor animation.
    public var editorChrome: MingaEditorChrome {
        let raw = read(CMingaMacosCore.MingaEditorChrome()) { minga_editor_snapshot_chrome(handle, &$0) } ?? CMingaMacosCore.MingaEditorChrome()
        let verticals = list(raw.vertical_separator_count, CMingaMacosCore.MingaVerticalSeparator(), { minga_editor_snapshot_vertical_separator(handle, $0, &$1) }) {
            MingaVerticalSeparator(col: $0.col, startRow: $0.start_row, endRow: $0.end_row)
        }
        let horizontals = list(raw.horizontal_separator_count, CMingaMacosCore.MingaHorizontalSeparator(), { minga_editor_snapshot_horizontal_separator(handle, $0, &$1) }) {
            MingaHorizontalSeparator(row: $0.row, col: $0.col, width: $0.width)
        }
        return MingaEditorChrome(raw, verticals: verticals, horizontals: horizontals)
    }

    /// What the frame this snapshot publishes changed: the windows whose content, chrome, rows or render state it changed, and the editor-wide commands it sent.
    public var frameFacts: MingaFrameFacts {
        let raw = read(CMingaMacosCore.MingaFrameFacts()) { minga_editor_snapshot_frame_facts(handle, &$0) } ?? CMingaMacosCore.MingaFrameFacts()
        return MingaFrameFacts(raw)
    }
}

extension MingaText {
    /// The bytes as sent, copied.
    static func data(_ bytes: CMingaMacosCore.MingaBytes) -> Data {
        guard bytes.len > 0, let pointer = bytes.ptr else { return Data() }
        return Data(bytes: pointer, count: bytes.len)
    }
}

// MARK: - Values

/// A committed window's scalars and the counts of its lists. `storeMode` is 0 windowed, 1 resident, 2 wrapped resident; `cursorShape` the wire byte. `anchor` is where a resident window's committed top resolved, and `lastTextLine` the document's last line of text, which a scroll may bring to the top: in a resident store its last source line, or the line before it when the last line's row is empty; in a windowed store the viewport's last line.
public struct MingaEditorWindow: Sendable, Equatable {
    public struct Selection: Sendable, Equatable {
        public let type: UInt8
        public let startRow: UInt16
        public let startCol: UInt16
        public let endRow: UInt16
        public let endCol: UInt16
    }

    public struct Cursorline: Sendable, Equatable {
        public let row: UInt16
        public let rgb: UInt32
    }

    public struct Anchor: Sendable, Equatable {
        public let row: UInt64
        public let line: UInt64
    }

    public let windowID: UInt16
    public let contentEpoch: UInt32
    public let storeMode: UInt8
    public let cursorVisible: Bool
    public let cursorRow: UInt16
    public let cursorCol: UInt16
    public let cursorShape: UInt8
    public let scrollLeft: UInt16
    public let rowCount: Int
    public let lineTotal: UInt64
    public let selection: Selection?
    public let cursorline: Cursorline?
    public let anchor: Anchor?
    public let lastTextLine: UInt32
    public let sourceLineShiftsKnown: Bool
    public let hasSemantics: Bool
    public let hiddenRangeCount: Int
    public let searchMatchCount: Int
    public let diagnosticCount: Int
    public let documentHighlightCount: Int
    public let annotationCount: Int
    public let sourceLineShiftCount: Int

    init(_ raw: CMingaMacosCore.MingaEditorWindow) {
        windowID = raw.window_id
        contentEpoch = raw.content_epoch
        storeMode = raw.store_mode
        cursorVisible = raw.cursor_visible
        cursorRow = raw.cursor_row
        cursorCol = raw.cursor_col
        cursorShape = raw.cursor_shape
        scrollLeft = raw.scroll_left
        rowCount = raw.row_count
        lineTotal = raw.line_total
        selection = raw.has_selection
            ? Selection(type: raw.selection_type, startRow: raw.selection_start_row, startCol: raw.selection_start_col, endRow: raw.selection_end_row, endCol: raw.selection_end_col)
            : nil
        cursorline = raw.has_cursorline ? Cursorline(row: raw.cursorline_row, rgb: raw.cursorline_rgb) : nil
        anchor = raw.has_anchor ? Anchor(row: raw.anchor_row, line: raw.anchor_line) : nil
        lastTextLine = raw.last_text_line
        sourceLineShiftsKnown = raw.source_line_shifts_known
        hasSemantics = raw.has_semantics
        hiddenRangeCount = raw.hidden_range_count
        searchMatchCount = raw.search_match_count
        diagnosticCount = raw.diagnostic_count
        documentHighlightCount = raw.document_highlight_count
        annotationCount = raw.annotation_count
        sourceLineShiftCount = raw.source_line_shift_count
    }
}

/// One pointer hit region of a pane: `kind` is the wire byte, `id` the window it belongs to.
public struct MingaHitRegion: Sendable, Equatable {
    public let kind: UInt8
    public let rect: MingaCellRect
    public let id: UInt16
}

/// A window's pane geometry (section 0x08).
public struct MingaPaneGeometry: Sendable, Equatable {
    public let windowID: UInt16
    public let totalRect: MingaCellRect
    public let contentRect: MingaCellRect
    public let textRect: MingaCellRect
    public let gutterRect: MingaCellRect
    public let clipRect: MingaCellRect
    public let viewportTop: UInt32
    public let viewportLeft: UInt16
    public let viewportRows: UInt16
    public let viewportCols: UInt16
    public let viewportTotalLines: UInt32
    public let viewportVisualRowOffset: UInt32
    public let viewportTotalVisualRows: UInt32
    public let lineNumberWidth: UInt16
    public let signColWidth: UInt16
    public let hitRegions: [MingaHitRegion]

    init(_ raw: CMingaMacosCore.MingaPaneGeometry, hitRegions: [MingaHitRegion]) {
        windowID = raw.window_id
        totalRect = MingaCellRect(raw.total_rect)
        contentRect = MingaCellRect(raw.content_rect)
        textRect = MingaCellRect(raw.text_rect)
        gutterRect = MingaCellRect(raw.gutter_rect)
        clipRect = MingaCellRect(raw.clip_rect)
        viewportTop = raw.viewport_top
        viewportLeft = raw.viewport_left
        viewportRows = raw.viewport_rows
        viewportCols = raw.viewport_cols
        viewportTotalLines = raw.viewport_total_lines
        viewportVisualRowOffset = raw.viewport_visual_row_offset
        viewportTotalVisualRows = raw.viewport_total_visual_rows
        lineNumberWidth = raw.line_number_width
        signColWidth = raw.sign_col_width
        self.hitRegions = hitRegions
    }
}

/// A window's scroll presentation (section 0x0A), as sent. `flags` bit 0 asks for a reset, bit 1 marks a wrapped window and bit 2 a window that can pan horizontally.
public struct MingaScrollPresentation: Sendable, Equatable {
    public let windowID: UInt16
    public let flags: UInt8
    public let anchorTop: UInt32
    public let anchorLeft: UInt16
    public let anchorVisualRowOffset: UInt16
    public let visibleStartLine: UInt32
    public let visibleEndLine: UInt32
    public let overscanStartLine: UInt32
    public let overscanEndLine: UInt32
    public let contentEpoch: UInt32
    public let layoutGeneration: UInt32
    public let scrollSeq: UInt32
    public let horizontalPanAck: UInt32
    public let horizontalPanLimit: UInt16
    public let scrollAck: UInt32
    public let authoritativeScrollSeq: UInt64
    public let foldGeneration: UInt32
    public let bufferSequence: UInt64

    init(_ raw: CMingaMacosCore.MingaScrollPresentation) {
        windowID = raw.window_id
        flags = raw.flags
        anchorTop = raw.anchor_top
        anchorLeft = raw.anchor_left
        anchorVisualRowOffset = raw.anchor_visual_row_offset
        visibleStartLine = raw.visible_start_line
        visibleEndLine = raw.visible_end_line
        overscanStartLine = raw.overscan_start_line
        overscanEndLine = raw.overscan_end_line
        contentEpoch = raw.content_epoch
        layoutGeneration = raw.layout_generation
        scrollSeq = raw.scroll_seq
        horizontalPanAck = raw.horizontal_pan_ack
        horizontalPanLimit = raw.horizontal_pan_limit
        scrollAck = raw.scroll_ack
        authoritativeScrollSeq = raw.authoritative_scroll_seq
        foldGeneration = raw.fold_generation
        bufferSequence = raw.buffer_sequence
    }
}

/// The rows one source line resolves to in a window's row store: the row that carries the group's count (`countRow`, standing for `lineCount` lines from `firstLine`) and the rows after it that stand for none. `firstRow` is the counting row, or row 0 for the group of line 0, which also holds the rows before its counting row. A line inside a closed fold resolves to the fold's group.
public struct MingaLineGroup: Sendable, Equatable {
    public let firstRow: Int
    public let countRow: Int
    public let firstLine: Int
    public let lineCount: Int
}

/// One range of store rows a closed fold hides.
public struct MingaHiddenRange: Sendable, Equatable {
    public let startRow: UInt64
    public let rowCount: UInt64
}

/// A viewport-relative overlay range: a search match (`kind` 1 for the current one), a diagnostic (`kind` the severity) or a document highlight (`kind` the highlight kind). A search match is one row.
public struct MingaOverlayRange: Sendable, Equatable {
    public let startRow: UInt16
    public let startCol: UInt16
    public let endRow: UInt16
    public let endCol: UInt16
    public let kind: UInt8

    init(_ raw: CMingaMacosCore.MingaOverlayRange) {
        startRow = raw.start_row
        startCol = raw.start_col
        endRow = raw.end_row
        endCol = raw.end_col
        kind = raw.kind
    }
}

/// One line annotation; `kind` is the wire byte.
public struct MingaWindowAnnotation: Sendable, Equatable {
    public let row: UInt32
    public let kind: UInt8
    public let fg: UInt32
    public let bg: UInt32
    public let text: String

    init(_ raw: CMingaMacosCore.MingaWindowAnnotation) {
        row = raw.row
        kind = raw.kind
        fg = raw.fg
        bg = raw.bg
        text = MingaText.display(raw.text)
    }
}

/// One inline object of a row; `kind` is the wire byte.
public struct MingaInlineObject: Sendable, Equatable {
    public let startCol: UInt16
    public let endCol: UInt16
    public let kind: UInt8
    public let objectID: UInt32
    public let label: String
    public let accessibilityLabel: String
}

/// One source-line shift a row splice made.
public struct MingaSourceLineShift: Sendable, Equatable {
    public let startLine: UInt32
    public let deletedLines: UInt32
    public let insertedLines: UInt32
    public let previousLastTextLine: UInt32
    public let newLastTextLine: UInt32
}

/// What the last `gui_resident_semantics` left for a resident window. Rows are store indices.
public struct MingaResidentSemantics: Sendable, Equatable {
    public struct Selection: Sendable, Equatable {
        public let type: UInt8
        public let startRow: UInt32
        public let startCol: UInt16
        public let endRow: UInt32
        public let endCol: UInt16
    }

    public struct Cursorline: Sendable, Equatable {
        public let row: UInt32
        public let rgb: UInt32
    }

    public let contentEpoch: UInt32
    public let revision: UInt32
    public let rowRevision: UInt32
    public let rowCount: UInt32
    public let firstRowID: UInt64
    public let lastRowID: UInt64
    public let cursorEligible: Bool
    public let cursorRow: UInt32
    public let cursorCol: UInt16
    public let cursorline: Cursorline?
    public let selection: Selection?
    public let tabWidth: UInt8
    public let activeGuideCol: UInt16
    public let guideCols: [UInt16]

    init(_ raw: CMingaMacosCore.MingaResidentSemantics, guideCols: [UInt16]) {
        contentEpoch = raw.content_epoch
        revision = raw.revision
        rowRevision = raw.row_revision
        rowCount = raw.row_count
        firstRowID = raw.first_row_id
        lastRowID = raw.last_row_id
        cursorEligible = raw.cursor_eligible
        cursorRow = raw.cursor_row
        cursorCol = raw.cursor_col
        cursorline = raw.has_cursorline ? Cursorline(row: raw.cursorline_row, rgb: raw.cursorline_rgb) : nil
        selection = raw.has_selection
            ? Selection(type: raw.selection_type, startRow: raw.selection_start_row, startCol: raw.selection_start_col, endRow: raw.selection_end_row, endCol: raw.selection_end_col)
            : nil
        tabWidth = raw.tab_width
        activeGuideCol = raw.active_guide_col
        self.guideCols = guideCols
    }
}

/// A resident diagnostic in store rows; `severity` is the wire byte.
public struct MingaResidentDiagnostic: Sendable, Equatable {
    public let startRow: UInt32
    public let startCol: UInt16
    public let endRow: UInt32
    public let endCol: UInt16
    public let severity: UInt8
}

/// One accessibility selection range, row-local UTF-16.
public struct MingaAccessibilityRange: Sendable, Equatable {
    public let row: UInt16
    public let startUTF16: UInt32
    public let endUTF16: UInt32
}

/// One task cursor, in the row with id `rowID`.
public struct MingaTaskCursor: Sendable, Equatable {
    public let rowID: UInt64
    public let column: UInt32
    public let labelColumn: UInt32
    public let title: String
    public let target: Data
    public let label: String
}

/// What the chrome keeps beside a window apart from its gutter and guides. The accessibility label and ranges are the last whole window command's section, and the accessible cursor the last one an accessibility section or an overlay delta named.
public struct MingaPaneChrome: Sendable, Equatable {
    public struct FileIdentity: Sendable, Equatable {
        public let flags: UInt8
        public let basename: String
        public let directory: String
        public let qualifier: String
    }

    public struct FileIcon: Sendable, Equatable {
        public let icon: String
        public let rgb: UInt32
    }

    public struct ReviewSource: Sendable, Equatable {
        public let ordinal: UInt32
        public let total: UInt32
        public let path: Data
    }

    public struct Accessibility: Sendable, Equatable {
        public let label: String
        public let ranges: [MingaAccessibilityRange]
    }

    public struct AccessibleCursor: Sendable, Equatable {
        public let row: UInt16
        public let utf16: UInt32
    }

    public let presentationID: UInt64?
    public let fileIdentity: FileIdentity?
    public let fileIcon: FileIcon?
    public let reviewSource: ReviewSource?
    public let accessibilityGeneration: UInt64
    public let accessibility: Accessibility?
    public let accessibleCursor: AccessibleCursor?
    public let taskCursors: [MingaTaskCursor]

    init(_ raw: CMingaMacosCore.MingaPaneChrome, accessibilityRanges: [MingaAccessibilityRange], taskCursors: [MingaTaskCursor]) {
        presentationID = raw.has_presentation_id ? raw.presentation_id : nil
        fileIdentity = raw.has_file_identity
            ? FileIdentity(flags: raw.file_identity_flags, basename: MingaText.display(raw.file_basename), directory: MingaText.display(raw.file_directory), qualifier: MingaText.display(raw.file_qualifier))
            : nil
        fileIcon = raw.has_file_icon ? FileIcon(icon: MingaText.display(raw.file_icon), rgb: raw.file_icon_rgb) : nil
        reviewSource = raw.has_review_source
            ? ReviewSource(ordinal: raw.review_source_ordinal, total: raw.review_source_total, path: MingaText.data(raw.review_source_path))
            : nil
        accessibilityGeneration = raw.accessibility_generation
        accessibility = raw.has_accessibility ? Accessibility(label: MingaText.display(raw.accessibility_label), ranges: accessibilityRanges) : nil
        accessibleCursor = raw.has_accessibility_cursor ? AccessibleCursor(row: raw.accessibility_cursor_row, utf16: raw.accessibility_cursor_utf16) : nil
        self.taskCursors = taskCursors
    }
}

/// One diagnostic overview mark: a source line and the wire severity byte.
public struct MingaOverviewMark: Sendable, Equatable {
    public let line: UInt32
    public let severity: UInt8
}

/// One review row mark: the exact row id and the wire kind byte (1 removed, 2 added).
public struct MingaReviewMark: Sendable, Equatable {
    public let rowID: UInt64
    public let kind: UInt8
}

/// One gutter entry. `displayType` and `signType` are the wire bytes; `foldEndLine` is `UInt32.max` when the line starts no fold.
public struct MingaGutterEntry: Sendable, Equatable {
    public let bufLine: UInt32
    public let displayType: UInt8
    public let signType: UInt8
    public let foldEndLine: UInt32
    public let signRGB: UInt32
    public let signText: String

    /// The inclusive last line of the fold this line starts, or nil.
    public var foldEnd: UInt32? { foldEndLine == .max ? nil : foldEndLine }

    /// What a resident gutter draws for a line it holds no exception for: a normal line number with no sign and no fold.
    static func residentDefault(line: UInt32) -> MingaGutterEntry {
        MingaGutterEntry(bufLine: line, displayType: 0, signType: 0, foldEndLine: .max, signRGB: 0, signText: "")
    }

    init(bufLine: UInt32, displayType: UInt8, signType: UInt8, foldEndLine: UInt32, signRGB: UInt32, signText: String) {
        self.bufLine = bufLine
        self.displayType = displayType
        self.signType = signType
        self.foldEndLine = foldEndLine
        self.signRGB = signRGB
        self.signText = signText
    }

    init(_ raw: CMingaMacosCore.MingaGutterEntry) {
        self.init(
            bufLine: raw.buf_line, displayType: raw.display_type, signType: raw.sign_type,
            foldEndLine: raw.fold_end_line, signRGB: raw.sign_rgb, signText: MingaText.display(raw.sign_text)
        )
    }
}

/// A window's committed gutter. `lineNumberStyle` is the wire byte. Read entries by source line with `gutterEntry(windowID:line:)`.
public struct MingaEditorGutter: Sendable, Equatable {
    public let contentRow: UInt16
    public let contentCol: UInt16
    public let contentHeight: UInt16
    public let contentWidth: UInt16
    public let isActive: Bool
    public let cursorLine: UInt32?
    public let lineNumberStyle: UInt8
    public let lineNumberWidth: UInt16
    public let signColWidth: UInt16
    public let entryCount: Int
    /// A dense gutter's entries in the order sent, one for each windowed row; 0 for a resident gutter. Read them with `gutterDenseEntry(windowID:index:)`.
    public let denseEntryCount: Int
    /// A resident gutter's content epoch and line count; `nil` for a dense gutter.
    public let resident: (contentEpoch: UInt32, lineCount: UInt32)?
    public let cursorDiagnostic: String?
    public let overviewRevision: UInt64?
    public let overviewMarkCount: Int
    /// The identity of the committed overview marks: two gutters read from snapshots alive at the same time have the same id exactly when they share the marks, as a retain or a frame that sent no gutter keeps them. Compare it only against a gutter whose snapshot is still alive.
    public let overviewMarksID: UInt
    public let reviewMarkCount: Int
    /// The identity of the committed review marks, compared as `overviewMarksID` is.
    public let reviewMarksID: UInt
    public let hasAuthorship: Bool

    init(_ raw: CMingaMacosCore.MingaEditorGutter) {
        contentRow = raw.content_row
        contentCol = raw.content_col
        contentHeight = raw.content_height
        contentWidth = raw.content_width
        isActive = raw.is_active
        cursorLine = raw.has_config ? raw.cursor_line : nil
        lineNumberStyle = raw.line_number_style
        lineNumberWidth = raw.line_number_width
        signColWidth = raw.sign_col_width
        entryCount = raw.entry_count
        denseEntryCount = raw.dense_entry_count
        resident = raw.is_resident ? (raw.resident_content_epoch, raw.resident_line_count) : nil
        cursorDiagnostic = raw.has_cursor_diagnostic ? MingaText.display(raw.cursor_diagnostic) : nil
        overviewRevision = raw.has_overview ? raw.overview_revision : nil
        overviewMarkCount = raw.overview_mark_count
        overviewMarksID = UInt(raw.overview_marks_id)
        reviewMarkCount = raw.review_mark_count
        reviewMarksID = UInt(raw.review_marks_id)
        hasAuthorship = raw.has_authorship
    }

    public static func == (lhs: MingaEditorGutter, rhs: MingaEditorGutter) -> Bool {
        lhs.contentRow == rhs.contentRow && lhs.contentCol == rhs.contentCol
            && lhs.contentHeight == rhs.contentHeight && lhs.contentWidth == rhs.contentWidth
            && lhs.isActive == rhs.isActive && lhs.cursorLine == rhs.cursorLine
            && lhs.lineNumberStyle == rhs.lineNumberStyle && lhs.lineNumberWidth == rhs.lineNumberWidth
            && lhs.signColWidth == rhs.signColWidth && lhs.entryCount == rhs.entryCount && lhs.denseEntryCount == rhs.denseEntryCount
            && lhs.resident?.contentEpoch == rhs.resident?.contentEpoch && lhs.resident?.lineCount == rhs.resident?.lineCount
            && lhs.cursorDiagnostic == rhs.cursorDiagnostic && lhs.overviewRevision == rhs.overviewRevision
            && lhs.overviewMarkCount == rhs.overviewMarkCount && lhs.overviewMarksID == rhs.overviewMarksID
            && lhs.reviewMarkCount == rhs.reviewMarkCount && lhs.reviewMarksID == rhs.reviewMarksID
            && lhs.hasAuthorship == rhs.hasAuthorship
    }
}

/// A window's last `gui_indent_guides`. `activeGuideCol` is 0xFFFF for none; `indentLevels` is `nil` when the payload ended after the guide columns.
public struct MingaIndentGuides: Sendable, Equatable {
    public let tabWidth: UInt8
    public let activeGuideCol: UInt16
    public let guideCols: [UInt16]
    public let indentLevels: [UInt8]?
}

/// What one published frame changed, read from its commands by the core. On a keyframe every window counts as changed whatever the sets hold.
public struct MingaFrameFacts: Sendable, Equatable {
    /// The frame replaced every window (`base_frame_seq` 0).
    public let keyframe: Bool
    /// Windows whose content (rows, overlays, viewport or resident semantics) the frame changed.
    public let contentChanged: Set<UInt16>
    /// Windows whose gutter, indent guides or text presentation the frame sent.
    public let chromeChanged: Set<UInt16>
    /// Windows the frame last sent whole with `full_refresh` set and no later delta changed.
    public let fullRefresh: Set<UInt16>
    /// Windows whose rows the frame replaced, spliced or changed; any other window keeps its rows' identity.
    public let rowsChanged: Set<UInt16>
    /// Windows whose rows, overlays or viewport the frame changed; a window whose resident semantics alone changed keeps its render identity.
    public let stateChanged: Set<UInt16>
    /// The frame sent an editor-wide command: cursor shape, link cursor, presentation target, gutter separator, cursorline, split separators, cursor animation, line spacing or a registered font.
    public let editorChanged: Bool
    /// The frame sent line spacing or a registered font, which change how the editor's text lays out.
    public let textMetricsChanged: Bool
    /// The last `gui_line_spacing` the frame sent, in hundredths.
    public let lineSpacingX100: UInt16?
    /// The last `gui_cursor_animation` the frame sent.
    public let cursorAnimationEnabled: Bool?

    public init(
        keyframe: Bool = false, contentChanged: Set<UInt16> = [], chromeChanged: Set<UInt16> = [], fullRefresh: Set<UInt16> = [],
        rowsChanged: Set<UInt16> = [], stateChanged: Set<UInt16> = [], editorChanged: Bool = false, textMetricsChanged: Bool = false,
        lineSpacingX100: UInt16? = nil, cursorAnimationEnabled: Bool? = nil
    ) {
        self.keyframe = keyframe
        self.contentChanged = contentChanged
        self.chromeChanged = chromeChanged
        self.fullRefresh = fullRefresh
        self.rowsChanged = rowsChanged
        self.stateChanged = stateChanged
        self.editorChanged = editorChanged
        self.textMetricsChanged = textMetricsChanged
        self.lineSpacingX100 = lineSpacingX100
        self.cursorAnimationEnabled = cursorAnimationEnabled
    }

    init(_ raw: CMingaMacosCore.MingaFrameFacts) {
        func ids(_ list: CMingaMacosCore.MingaWindowIds) -> Set<UInt16> {
            guard list.len > 0, let pointer = list.ptr else { return [] }
            return Set(UnsafeBufferPointer(start: pointer, count: list.len))
        }
        self.init(
            keyframe: raw.keyframe, contentChanged: ids(raw.content_changed), chromeChanged: ids(raw.chrome_changed),
            fullRefresh: ids(raw.full_refresh), rowsChanged: ids(raw.rows_changed), stateChanged: ids(raw.state_changed),
            editorChanged: raw.editor_changed, textMetricsChanged: raw.text_metrics_changed,
            lineSpacingX100: raw.has_line_spacing ? raw.line_spacing_x100 : nil,
            cursorAnimationEnabled: raw.has_cursor_animation ? raw.cursor_animation_enabled : nil
        )
    }

    /// Whether the frame changed any window, or replaced them all.
    public var windowsChanged: Bool { keyframe || !contentChanged.isEmpty || !chromeChanged.isEmpty }
}

/// One vertical split line at `col`, from `startRow` to `endRow`.
public struct MingaVerticalSeparator: Sendable, Equatable {
    public let col: UInt16
    public let startRow: UInt16
    public let endRow: UInt16
}

/// One horizontal split line on `row`, from `col`, `width` cells long.
public struct MingaHorizontalSeparator: Sendable, Equatable {
    public let row: UInt16
    public let col: UInt16
    public let width: UInt16
}

/// What no single window owns. `cursorShape` is the wire byte (0 block, 1 beam, 2 underline), `nil` until a frame sends one; the gutter separator and split separators go with a keyframe; the presentation target is the published frame's own.
public struct MingaEditorChrome: Sendable, Equatable {
    public struct GutterSeparator: Sendable, Equatable {
        public let col: UInt16
        public let rgb: UInt32
    }

    public struct SplitSeparators: Sendable, Equatable {
        public let rgb: UInt32
        public let verticals: [MingaVerticalSeparator]
        public let horizontals: [MingaHorizontalSeparator]
    }

    public struct PresentationTarget: Sendable, Equatable {
        public let token: UInt64
        public let windowID: UInt16
        public let revision: UInt32
        public let focusRequired: Bool
    }

    public let cursorShape: UInt8?
    public let gutterSeparator: GutterSeparator?
    public let splitSeparators: SplitSeparators?
    public let presentationTarget: PresentationTarget?
    public let lineSpacingX100: UInt16
    public let cursorAnimationEnabled: Bool?

    init(_ raw: CMingaMacosCore.MingaEditorChrome, verticals: [MingaVerticalSeparator], horizontals: [MingaHorizontalSeparator]) {
        cursorShape = raw.has_cursor_shape ? raw.cursor_shape : nil
        gutterSeparator = raw.has_gutter_separator ? GutterSeparator(col: raw.gutter_separator_col, rgb: raw.gutter_separator_rgb) : nil
        splitSeparators = raw.has_split_separators ? SplitSeparators(rgb: raw.split_separator_rgb, verticals: verticals, horizontals: horizontals) : nil
        presentationTarget = raw.has_presentation_target
            ? PresentationTarget(token: raw.presentation_target_token, windowID: raw.presentation_target_window_id, revision: raw.presentation_target_revision, focusRequired: raw.presentation_target_focus_required)
            : nil
        lineSpacingX100 = raw.line_spacing_x100
        cursorAnimationEnabled = raw.has_cursor_animation ? raw.cursor_animation_enabled : nil
    }
}
