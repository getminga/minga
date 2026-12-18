import Foundation
import MingaProtocol
import MingaRustCore
import MingaUI
import Synchronization

/// One editor window as the shared Rust core committed it, read through `MingaWindowProjection`.
///
/// The core holds the window's rows, overlays and resident semantics and applies every delta to them; this value only reads them. Its overlays are converted once, when a frame that changed the window publishes it, and its rows are read in place from the core snapshot each time the renderer asks for them, so a row's bytes are decoded only when the texture cache does not already hold its rendering. A frame that leaves the window alone publishes the same value again, so `renderIdentity` names one committed state of the window.
package final class CommittedWindow: Sendable {
    /// Identity of this committed state, kept across frames that do not change the window and across frames that change only its resident semantics (its cursor, selection and fold marks), which are read in place each draw.
    package let renderIdentity: UUID
    /// Identity of the window's rows: kept by a later state that left the rows alone (an overlay, cursor or viewport change), so caches keyed on rank placement survive it.
    package let rowsIdentity: UUID
    package let projection: MingaWindowProjection
    package let windowId: UInt16
    /// Whether the frame that committed this state sent the whole window with `full_refresh` set, so its retained row textures are discarded once.
    package let fullRefresh: Bool
    package let contentEpoch: UInt32
    package let cursorVisible: Bool
    package let cursorRow: UInt16
    package let cursorCol: UInt16
    package let cursorShape: CursorShape
    /// Horizontal scroll offset in display columns.
    package let scrollLeft: UInt16
    package let rowStoreMode: ResidentRowStoreMode
    package let selection: GUISelectionOverlay?
    package let searchMatches: [GUISearchMatch]
    package let diagnosticUnderlines: [GUIDiagnosticUnderline]
    package let documentHighlights: [GUIDocumentHighlight]
    package let lineAnnotations: [GUILineAnnotation]
    package let paneGeometry: GUIPaneGeometry?
    package let cursorline: GUICursorline?
    package let scrollPresentation: GUIScrollPresentation?
    package let fileIdentity: GUIFileIdentity?
    package let fileIcon: GUIFileIcon?
    package let reviewSource: GUIReviewSource?
    package let mingaCursors: [GUIMingaCursor]
    package let accessibilityLabel: String
    package let accessibilityGeneration: UInt64
    package let accessibilityCursor: GUIAccessibilityCursor?
    package let accessibilitySelectionRanges: [GUIAccessibilityRange]
    /// Source-line shifts the last exact row splice made, matching `ShiftScrollLine` in `Scroll.tla`.
    package let sourceLineShifts: [GUISourceLineShift]
    /// The window's resident semantics, or nil when it has none.
    package let semantics: CommittedSemantics?
    /// The display width of the row the cursor is on, once a draw has measured it; `.some(nil)` when the store holds no such row.
    private let cursorRowWidth = Mutex<Int??>(nil)

    /// `rowsIdentity` is the prior state's, for a frame that changed the window but not its rows; `renderIdentity` is the prior state's, for a frame that changed only its resident semantics.
    nonisolated package init(projection: MingaWindowProjection, fullRefresh: Bool = false, rowsIdentity: UUID? = nil, renderIdentity: UUID? = nil) {
        self.renderIdentity = renderIdentity ?? UUID()
        self.rowsIdentity = rowsIdentity ?? UUID()
        self.projection = projection
        self.fullRefresh = fullRefresh
        windowId = projection.windowID
        contentEpoch = projection.contentEpoch
        cursorVisible = projection.cursorVisible
        cursorRow = projection.cursorRow
        cursorCol = projection.cursorCol
        cursorShape = CursorShape(rawValue: projection.cursorShape) ?? .block
        scrollLeft = projection.scrollLeft
        switch projection.mode {
        case .windowed: rowStoreMode = .windowed
        case .resident: rowStoreMode = .resident
        case .residentWrapped: rowStoreMode = .residentWrapped
        }
        selection = projection.selection.flatMap { selection in
            GUISelectionType(rawValue: selection.type).map {
                GUISelectionOverlay(type: $0, startRow: selection.startRow, startCol: selection.startCol, endRow: selection.endRow, endCol: selection.endCol)
            }
        }
        searchMatches = projection.searchMatches.map {
            GUISearchMatch(row: $0.startRow, startCol: $0.startCol, endCol: $0.endCol, isCurrent: $0.kind == 1)
        }
        diagnosticUnderlines = projection.diagnostics.compactMap { range in
            GUIDiagnosticSeverity(rawValue: range.kind).map {
                GUIDiagnosticUnderline(startRow: range.startRow, startCol: range.startCol, endRow: range.endRow, endCol: range.endCol, severity: $0)
            }
        }
        documentHighlights = projection.documentHighlights.compactMap { range in
            GUIDocumentHighlightKind(rawValue: range.kind).map {
                GUIDocumentHighlight(startRow: range.startRow, startCol: range.startCol, endRow: range.endRow, endCol: range.endCol, kind: $0)
            }
        }
        lineAnnotations = projection.annotations.compactMap { annotation in
            GUILineAnnotationKind(rawValue: annotation.kind).map {
                GUILineAnnotation(row: UInt16(clamping: annotation.row), kind: $0, fg: annotation.fg, bg: annotation.bg, text: annotation.text)
            }
        }
        paneGeometry = projection.geometry.map(Self.paneGeometry)
        cursorline = projection.cursorline.map { GUICursorline(row: $0.row, bg: $0.rgb) }
        scrollPresentation = projection.scrollPresentation.map(Self.scrollPresentation)
        let pane = projection.paneChrome
        fileIdentity = pane?.fileIdentity.map {
            GUIFileIdentity(basename: $0.basename, directory: $0.directory, qualifier: $0.qualifier,
                            isFocused: $0.flags & 0x01 != 0, isModified: $0.flags & 0x02 != 0, showsLabel: $0.flags & 0x04 != 0)
        }
        fileIcon = pane?.fileIcon.map { GUIFileIcon(icon: $0.icon, color: $0.rgb) }
        reviewSource = pane?.reviewSource.map {
            GUIReviewSource(ordinal: $0.ordinal, total: $0.total, path: String(decoding: $0.path, as: UTF8.self))
        }
        mingaCursors = (pane?.taskCursors ?? []).map {
            GUIMingaCursor(rowID: $0.rowID, column: $0.column, labelColumn: $0.labelColumn, label: $0.label,
                           title: $0.title, target: String(decoding: $0.target, as: UTF8.self))
        }
        accessibilityLabel = pane?.accessibility?.label ?? ""
        accessibilityGeneration = pane?.accessibilityGeneration ?? 0
        accessibilityCursor = pane?.accessibleCursor.map { GUIAccessibilityCursor(row: $0.row, utf16: $0.utf16) }
        accessibilitySelectionRanges = (pane?.accessibility?.ranges ?? []).map {
            GUIAccessibilityRange(row: $0.row, startUTF16: $0.startUTF16, endUTF16: $0.endUTF16)
        }
        sourceLineShifts = projection.sourceLineShifts.map {
            GUISourceLineShift(startLine: $0.startLine, deletedLines: Int($0.deletedLines), insertedLines: Int($0.insertedLines),
                               previousLastTextLine: $0.previousLastTextLine, newLastTextLine: $0.newLastTextLine)
        }
        semantics = projection.semantics.map { CommittedSemantics(projection: projection, semantics: $0) }
    }

    private init(presenting projection: MingaWindowProjection, from window: CommittedWindow) {
        renderIdentity = window.renderIdentity
        rowsIdentity = window.rowsIdentity
        self.projection = projection
        fullRefresh = window.fullRefresh
        windowId = window.windowId
        contentEpoch = window.contentEpoch
        cursorVisible = window.cursorVisible
        cursorRow = window.cursorRow
        cursorCol = window.cursorCol
        cursorShape = window.cursorShape
        scrollLeft = window.scrollLeft
        rowStoreMode = window.rowStoreMode
        selection = window.selection
        searchMatches = window.searchMatches
        diagnosticUnderlines = window.diagnosticUnderlines
        documentHighlights = window.documentHighlights
        lineAnnotations = window.lineAnnotations
        paneGeometry = window.paneGeometry
        cursorline = window.cursorline
        scrollPresentation = window.scrollPresentation
        fileIdentity = window.fileIdentity
        fileIcon = window.fileIcon
        reviewSource = window.reviewSource
        mingaCursors = window.mingaCursors
        accessibilityLabel = window.accessibilityLabel
        accessibilityGeneration = window.accessibilityGeneration
        accessibilityCursor = window.accessibilityCursor
        accessibilitySelectionRanges = window.accessibilitySelectionRanges
        sourceLineShifts = window.sourceLineShifts
        semantics = window.semantics.map { CommittedSemantics(projection: projection, semantics: $0.values) }
    }

    /// This window drawn with `presented` hiding rows instead of the committed ones, as a fold still opening or closing presents it for a moment. It keeps the committed window's identity, and nothing reads it as editor state.
    package func presenting(hiddenRows presented: MingaHiddenRows) -> CommittedWindow {
        CommittedWindow(presenting: projection.presenting(hiddenRows: presented), from: self)
    }

    private static func cellRect(_ rect: MingaCellRect) -> GUICellRect {
        GUICellRect(row: rect.row, col: rect.col, width: rect.width, height: rect.height)
    }

    private static func paneGeometry(_ geometry: MingaPaneGeometry) -> GUIPaneGeometry {
        GUIPaneGeometry(
            windowId: geometry.windowID,
            totalRect: cellRect(geometry.totalRect),
            contentRect: cellRect(geometry.contentRect),
            textRect: cellRect(geometry.textRect),
            gutterRect: cellRect(geometry.gutterRect),
            clipRect: cellRect(geometry.clipRect),
            viewport: GUIViewportSummary(
                top: geometry.viewportTop, left: geometry.viewportLeft, rows: geometry.viewportRows, cols: geometry.viewportCols,
                totalLines: geometry.viewportTotalLines, visualRowOffset: geometry.viewportVisualRowOffset,
                totalVisualRows: geometry.viewportTotalVisualRows
            ),
            gutterMetrics: GUIGutterMetrics(lineNumberWidth: geometry.lineNumberWidth, signColWidth: geometry.signColWidth),
            hitRegions: geometry.hitRegions.compactMap { region in
                GUIHitRegion.Kind(rawValue: region.kind).map { GUIHitRegion(kind: $0, rect: cellRect(region.rect), windowId: region.id) }
            }
        )
    }

    private static func scrollPresentation(_ presentation: MingaScrollPresentation) -> GUIScrollPresentation {
        GUIScrollPresentation(
            windowId: presentation.windowID, resetRequired: presentation.flags & 0x01 != 0,
            anchorTop: presentation.anchorTop, anchorLeft: presentation.anchorLeft,
            anchorVisualRowOffset: presentation.anchorVisualRowOffset,
            visibleStartLine: presentation.visibleStartLine, visibleEndLine: presentation.visibleEndLine,
            overscanStartLine: presentation.overscanStartLine, overscanEndLine: presentation.overscanEndLine,
            contentEpoch: presentation.contentEpoch, layoutGeneration: presentation.layoutGeneration,
            scrollSeq: presentation.scrollSeq, isWrapped: presentation.flags & 0x02 != 0,
            canPanHorizontally: presentation.flags & 0x04 != 0, horizontalPanAck: presentation.horizontalPanAck,
            horizontalPanLimit: presentation.horizontalPanLimit, scrollAck: presentation.scrollAck,
            authoritativeScrollSeq: presentation.authoritativeScrollSeq, foldGeneration: presentation.foldGeneration,
            bufferSequence: presentation.bufferSequence
        )
    }

    // MARK: Rows and scroll facts, read from the core

    /// Hidden store-row ranges of an unwrapped resident store; empty for every other store.
    package var hiddenRows: MingaHiddenRows { projection.hiddenRows }
    /// Rows the store holds.
    package var rowCount: Int { projection.rowCount }
    /// Source lines the store stands for.
    package var sourceLineCount: Int { projection.sourceLineCount }
    /// Whether `sourceLineShifts` is the exact record of the last frame's splice, as the core keeps it.
    package var sourceLineShiftsKnown: Bool { projection.sourceLineShiftsKnown }
    package var presentationRowCount: Int { projection.presentationRowCount }
    package var residentAnchorRank: Int? { projection.residentAnchorRank }
    package var wrappedResidentAnchor: Int? { projection.wrappedResidentAnchor }
    package var presentationRowOrigin: Int { projection.presentationRowOrigin }
    package var residentMaxTop: Int? { projection.residentMaxTop }
    package var lastTextLineRank: Int? { projection.lastTextLineRank }
    package var windowedLastTextLineIndex: Int? { projection.windowedLastTextLineIndex }
    package var lastTextSourceLine: UInt32 { projection.lastTextSourceLine }

    /// The display width of the row the cursor is on, measured with `measure` the first time a draw asks for it and kept with this committed state, or nil when the store holds no such row.
    package func cursorRowDisplayWidth(_ measure: (String) -> Int) -> Int? {
        if let held = cursorRowWidth.withLock({ $0 }) { return held }
        let width = row(atPresentationRow: Int(cursorRow)).map { measure($0.text) }
        cursorRowWidth.withLock { $0 = .some(width) }
        return width
    }

    /// The row at store index `storeIndex`, on its current source line.
    package func row(at storeIndex: Int) -> MingaWindowRow? { projection.row(at: storeIndex) }

    /// The rows a run of visible ranks shows, skipping rows closed folds hide.
    package func presentedRows(visibleRanks ranks: Range<Int>) -> MingaPresentedRows {
        projection.presentedRows(visibleRanks: ranks)
    }

    package func row(atPresentationRow presentationRow: Int) -> MingaWindowRow? { projection.row(atPresentationRow: presentationRow) }
    package func group(containingSourceLine line: Int) -> MingaLineGroup? { projection.group(containingSourceLine: line) }
    package func lowerBound(bufferLine: UInt32) -> Int { projection.lowerBound(bufferLine: bufferLine) }
    package func anchorRank(sourceLine line: Int, visualRowOffset offset: Int) -> Int? {
        projection.anchorRank(sourceLine: line, visualRowOffset: offset)
    }
    package func residentStoreIndex(anchorLine line: UInt32, visualRowOffset offset: Int) -> Int? {
        projection.residentStoreIndex(anchorLine: line, visualRowOffset: offset)
    }
    package func residentRank(anchorLine line: UInt32, visualRowOffset offset: Int) -> Int? {
        projection.residentRank(anchorLine: line, visualRowOffset: offset)
    }
    package func residentClampedRank(anchorLine line: UInt32, visualRowOffset offset: Int) -> (rank: Int, clampedOffset: UInt16)? {
        projection.residentClampedRank(anchorLine: line, visualRowOffset: offset)
    }
    package func scrollTarget(atVisibleRank rank: Int) -> (line: UInt32, offset: UInt16, rowID: UInt64)? {
        projection.scrollTarget(atVisibleRank: rank)
    }
    package func residentLineScrollTarget(nearRank rank: Int) -> (rank: Int, line: UInt32)? {
        projection.residentLineScrollTarget(nearRank: rank)
    }
    package func shownSourceLine(_ line: UInt32) -> UInt32 { projection.shownSourceLine(line) }
    package func shownCountRow(ofSourceLine line: Int) -> MingaWindowRow? { projection.shownCountRow(ofSourceLine: line) }
}

/// A resident window's semantics as the core holds them, in store rows.
package struct CommittedSemantics: Sendable {
    fileprivate let projection: MingaWindowProjection
    fileprivate let values: MingaResidentSemantics
    private let rows = RowMemo<SemanticRow>()

    package init(projection: MingaWindowProjection, semantics: MingaResidentSemantics) {
        self.projection = projection
        values = semantics
    }

    package var contentEpoch: UInt32 { values.contentEpoch }
    package var revision: UInt32 { values.revision }
    package var rowRevision: UInt32 { values.rowRevision }
    package var rowCount: UInt32 { values.rowCount }
    package var firstRowId: UInt64 { values.firstRowID }
    package var lastRowId: UInt64 { values.lastRowID }
    package var cursor: GUIResidentCursor {
        GUIResidentCursor(eligible: values.cursorEligible, row: values.cursorRow, col: values.cursorCol)
    }
    package var cursorline: GUIResidentCursorline? { values.cursorline.map { GUIResidentCursorline(row: $0.row, bg: $0.rgb) } }
    package var selection: GUIResidentSelection? {
        values.selection.flatMap { selection in
            GUISelectionType(rawValue: selection.type).map {
                GUIResidentSelection(type: $0, startRow: selection.startRow, startCol: selection.startCol, endRow: selection.endRow, endCol: selection.endCol)
            }
        }
    }
    package var tabWidth: UInt8 { values.tabWidth }
    package var activeGuideCol: UInt16 { values.activeGuideCol }
    package var guideCols: [UInt16] { values.guideCols }

    /// The cursor and cursorline when they fall in `range`, and the selection.
    package func slice(_ range: Range<Int>) -> ResidentSemanticSlice {
        let cursor = cursor
        return ResidentSemanticSlice(
            absoluteRange: range,
            cursor: cursor.eligible && range.contains(Int(cursor.row)) ? cursor : nil,
            cursorline: cursorline.flatMap { range.contains(Int($0.row)) ? $0 : nil },
            selection: selection
        )
    }

    package func guideLevel(at row: Int) -> UInt16? { semanticRow(at: row).guideLevel }

    package func diagnostics(at row: Int) -> [GUIResidentDiagnostic] { semanticRow(at: row).diagnostics }

    package func annotations(at row: Int) -> [GUIResidentAnnotation] { semanticRow(at: row).annotations }

    /// What store row `row` draws with, read from the core the first time a draw asks for it.
    private func semanticRow(at row: Int) -> SemanticRow {
        rows.value(at: row) {
            SemanticRow(
                guideLevel: projection.semanticGuideLevel(row: row),
                diagnostics: projection.semanticDiagnostics(row: row).compactMap { diagnostic in
                    GUIDiagnosticSeverity(rawValue: diagnostic.severity).map {
                        GUIResidentDiagnostic(startRow: diagnostic.startRow, startCol: diagnostic.startCol, endRow: diagnostic.endRow, endCol: diagnostic.endCol, severity: $0)
                    }
                },
                annotations: projection.semanticAnnotations(row: row).compactMap { annotation in
                    GUILineAnnotationKind(rawValue: annotation.kind).map {
                        GUIResidentAnnotation(row: annotation.row, kind: $0, fg: annotation.fg, bg: annotation.bg, text: annotation.text)
                    }
                }
            )
        }
    }

    private struct SemanticRow: Sendable {
        let guideLevel: UInt16?
        let diagnostics: [GUIResidentDiagnostic]
        let annotations: [GUIResidentAnnotation]
    }
}

/// Values of one immutable committed state, keyed by store row and computed the first time a draw asks for them, so a later draw of the same state reads nothing from the core. Any thread may read it.
final class RowMemo<Value: Sendable>: Sendable {
    private let values = Mutex<[Int: Value]>([:])

    func value(at row: Int, _ make: () -> Value) -> Value {
        if let held = values.withLock({ $0[row] }) { return held }
        let made = make()
        values.withLock { $0[row] = made }
        return made
    }
}

/// The resident semantics a run of store rows draws with.
package struct ResidentSemanticSlice: Sendable {
    package let absoluteRange: Range<Int>
    package let cursor: GUIResidentCursor?
    package let cursorline: GUIResidentCursorline?
    package let selection: GUIResidentSelection?
}

/// A window's committed gutter, as the core holds it. Entries are read by store row from the core.
package struct CommittedGutter: Sendable {
    package let windowId: UInt16
    package let contentRow: UInt16
    package let contentCol: UInt16
    package let contentHeight: UInt16
    package let isActive: Bool
    package let contentWidth: UInt16
    package let cursorLine: UInt32
    package let cursorDiagnostic: String?
    package let lineNumberStyle: Wire.LineNumberStyle
    package let lineNumberWidth: UInt8
    package let signColWidth: UInt8
    /// The document's diagnostics for the scrollbar overview, or nil when it has none.
    package let diagnosticOverview: Wire.DiagnosticOverview?
    package let reviewMarks: [UInt64: Wire.GutterReviewMark]
    /// The core's identities of the marks `diagnosticOverview` and `reviewMarks` hold, so the next commit reads only marks it does not already have.
    private let overviewMarksID: UInt
    private let reviewMarksID: UInt
    /// A resident gutter's epoch and line count; nil for a dense gutter.
    package let residentIdentity: Wire.ResidentGutterIdentity?
    /// Whether the gutter holds any entry: a dense gutter's rows, or a resident gutter's lines.
    package let hasEntries: Bool
    private let projection: MingaWindowProjection?
    private let entries = RowMemo<Wire.GutterEntry?>()

    /// The gutter the core committed for `projection`'s window. The marks are read from the core only when they are not the ones `previous` holds: a frame that sends no gutter, or retains the overview, keeps them, so a keystroke reads none however many diagnostics the document has.
    ///
    /// `previous` must still hold its projection, which keeps its snapshot, and with it the identities of its marks, alive.
    nonisolated package init?(projection: MingaWindowProjection, previous: CommittedGutter?) {
        guard let gutter = projection.gutter else { return nil }
        self.projection = projection
        windowId = projection.windowID
        contentRow = gutter.contentRow
        contentCol = gutter.contentCol
        contentHeight = gutter.contentHeight
        isActive = gutter.isActive
        contentWidth = gutter.contentWidth
        cursorLine = gutter.cursorLine ?? 0
        cursorDiagnostic = gutter.cursorDiagnostic
        lineNumberStyle = Wire.LineNumberStyle(rawValue: gutter.lineNumberStyle) ?? .hybrid
        lineNumberWidth = UInt8(clamping: gutter.lineNumberWidth)
        signColWidth = UInt8(clamping: gutter.signColWidth)
        overviewMarksID = gutter.overviewMarksID
        reviewMarksID = gutter.reviewMarksID
        let keeps = previous.map { $0.projection != nil } == true
        if let revision = gutter.overviewRevision {
            if keeps, let previous, let reused = previous.diagnosticOverview, reused.revision == revision, previous.overviewMarksID == gutter.overviewMarksID {
                diagnosticOverview = reused
            } else {
                diagnosticOverview = Wire.DiagnosticOverview(revision: revision, marks: projection.snapshot.overviewMarks(windowID: projection.windowID).compactMap { mark in
                    GUIDiagnosticSeverity(rawValue: mark.severity).map { Wire.DiagnosticOverviewMark(line: mark.line, severity: $0) }
                })
            }
        } else {
            diagnosticOverview = nil
        }
        if gutter.reviewMarkCount == 0 {
            reviewMarks = [:]
        } else if keeps, let previous, previous.reviewMarksID == gutter.reviewMarksID {
            reviewMarks = previous.reviewMarks
        } else {
            var marks: [UInt64: Wire.GutterReviewMark] = [:]
            let read = projection.snapshot.reviewMarks(windowID: projection.windowID)
            marks.reserveCapacity(read.count)
            for mark in read {
                if let kind = Wire.GutterReviewMark(rawValue: mark.kind) { marks[mark.rowID] = kind }
            }
            reviewMarks = marks
        }
        residentIdentity = gutter.resident.map { Wire.ResidentGutterIdentity(contentEpoch: $0.contentEpoch, lineCount: $0.lineCount) }
        hasEntries = gutter.resident.map { $0.lineCount > 0 } ?? (gutter.denseEntryCount > 0)
    }

    /// The zero-width gutter of a pane the core holds no gutter for.
    package init(placeholderFor window: CommittedWindow, geometry: GUIPaneGeometry) {
        projection = nil
        windowId = window.windowId
        contentRow = geometry.contentRect.row
        contentCol = geometry.contentRect.col
        contentHeight = geometry.contentRect.height
        isActive = false
        contentWidth = geometry.contentRect.width
        cursorLine = UInt32(window.cursorRow)
        cursorDiagnostic = nil
        lineNumberStyle = .absolute
        lineNumberWidth = 0
        signColWidth = 0
        diagnosticOverview = nil
        reviewMarks = [:]
        overviewMarksID = 0
        reviewMarksID = 0
        residentIdentity = nil
        hasEntries = false
    }

    /// The entry the gutter draws on store row `storeIndex`: a dense gutter's entry for that row, or for a resident gutter the entry of the source line the row carries the count of. Continuations, virtual rows and block rows have none.
    package func entry(atStoreIndex storeIndex: Int) -> Wire.GutterEntry? {
        guard let projection else { return nil }
        return entries.value(at: storeIndex) { projection.gutterEntry(atStoreIndex: storeIndex).map(Self.entry) }
    }

    private static func entry(_ entry: MingaGutterEntry) -> Wire.GutterEntry {
        Wire.GutterEntry(
            bufLine: entry.bufLine,
            displayType: Wire.GutterDisplayType(rawValue: entry.displayType) ?? .normal,
            signType: Wire.GutterSignType(rawValue: entry.signType) ?? .none,
            foldEndLine: entry.foldEnd,
            signFg: entry.signRGB,
            signText: entry.signText
        )
    }
}

/// One editor row as the renderer draws it: a core row read in place, or a slice of one clipped to the viewport.
///
/// A core row keeps its bytes in the core snapshot; `text` decodes them only when read, which the renderer does only after the texture cache missed by row identity and content hash. A slice owns its decoded text.
///
/// It is an immutable reference, so the prepared rows a draw keeps and hands to every pass are shared rather than copied field by field.
package final class RenderRow: Sendable {
    package let rowId: UInt64
    package let bufLine: UInt32
    package let kind: GUIVisualRow.Kind
    package let contentHash: UInt32
    package let spans: [GUIHighlightSpan]
    package let inlineObjects: [GUIInlineObject]
    private let storage: Storage

    private enum Storage: Sendable {
        case core(MingaWindowRow, DecodedText)
        case text(String)
    }

    /// A core row's text, decoded the first time it is read and kept with the row.
    private final class DecodedText: Sendable {
        let value = Mutex<String?>(nil)
    }

    /// A core row whole, with its spans and inline objects read once.
    package init(_ row: MingaWindowRow) {
        rowId = row.rowID
        bufLine = row.bufLine
        kind = Self.kind(rowType: row.rowType, sourceLines: UInt32(clamping: row.sourceLineCount))
        contentHash = row.contentHash
        spans = row.spanCount == 0 ? [] : row.spans.map {
            GUIHighlightSpan(startCol: $0.startCol, endCol: $0.endCol, fg: $0.fg, bg: $0.bg, attrs: $0.attrs, fontWeight: $0.fontWeight, fontId: $0.fontID)
        }
        inlineObjects = row.inlineObjectCount == 0 ? [] : row.inlineObjects.compactMap { object in
            GUIInlineObject.Kind(rawValue: object.kind).map {
                GUIInlineObject(startCol: object.startCol, endCol: object.endCol, kind: $0, objectId: object.objectID,
                                label: object.label, accessibilityLabel: object.accessibilityLabel)
            }
        }
        storage = .core(row, DecodedText())
    }

    private init(_ row: RenderRow, bufLine: UInt32) {
        rowId = row.rowId
        self.bufLine = bufLine
        kind = row.kind
        contentHash = row.contentHash
        spans = row.spans
        inlineObjects = row.inlineObjects
        storage = row.storage
    }

    private static func kind(rowType: UInt8, sourceLines: UInt32) -> GUIVisualRow.Kind {
        GUIVisualRow.Kind(rowType: GUIVisualRowType(rawValue: rowType) ?? .normal, sourceLines: sourceLines) ?? .normal
    }

    /// This row on source line `line`: the same rendering, which a splice above it moved.
    package func placed(onLine line: UInt32) -> RenderRow { RenderRow(self, bufLine: line) }

    /// Whether this row draws as a core row of wire type `rowType` standing for `sourceLines` source lines does, so a row with the same id and content hash can stand in for it.
    package func draws(rowType: UInt8, sourceLines: UInt32) -> Bool {
        switch (kind, Self.kind(rowType: rowType, sourceLines: sourceLines)) {
        case (.normal, .normal), (.virtualLine, .virtualLine), (.block, .block), (.wrapContinuation, .wrapContinuation): true
        case (.foldStart(let held), .foldStart(let read)): held == read
        default: false
        }
    }

    /// A row the renderer holds as decoded text: a fixture, a preview or a clipped slice.
    package convenience init(_ row: GUIVisualRow) {
        self.init(rowId: row.rowId, bufLine: row.bufLine, kind: row.kind, contentHash: row.contentHash, text: row.text,
                  spans: row.spans, inlineObjects: row.inlineObjects)
    }

    package init(rowId: UInt64, bufLine: UInt32, kind: GUIVisualRow.Kind, contentHash: UInt32, text: String,
                 spans: [GUIHighlightSpan], inlineObjects: [GUIInlineObject] = []) {
        self.rowId = rowId
        self.bufLine = bufLine
        self.kind = kind
        self.contentHash = contentHash
        self.spans = spans
        self.inlineObjects = inlineObjects
        storage = .text(text)
    }

    /// The row's text. A core row decodes its bytes the first time, and every later read, by this draw or a later one that holds the same prepared row, reads the decoded text.
    package var text: String {
        switch storage {
        case .core(let row, let decoded):
            if let text = decoded.value.withLock({ $0 }) { return text }
            let text = row.text
            decoded.value.withLock { $0 = text }
            return text
        case .text(let text):
            return text
        }
    }

    /// UTF-8 bytes of the row's text, without decoding it.
    package var textByteCount: Int {
        switch storage {
        case .core(let row, _): row.textByteCount
        case .text(let text): text.utf8.count
        }
    }

    package var isTextEmpty: Bool { textByteCount == 0 }

    /// Whether every byte of the text is printable ASCII, so each byte is one display column. Reads a core row's bytes in place.
    package var isPrintableASCII: Bool {
        switch storage {
        case .core(let row, _): row.withText { bytes in bytes.allSatisfy { $0 >= 0x20 && $0 < 0x7F } }
        case .text(let text): text.utf8.allSatisfy { $0 >= 0x20 && $0 < 0x7F }
        }
    }

    package var rowType: GUIVisualRowType {
        switch kind {
        case .normal: .normal
        case .foldStart: .foldStart
        case .virtualLine: .virtualLine
        case .block: .block
        case .wrapContinuation: .wrapContinuation
        }
    }

    package var sourceLineCount: Int {
        switch kind {
        case .normal: 1
        case .foldStart(let sourceLines): Int(sourceLines)
        case .virtualLine, .block, .wrapContinuation: 0
        }
    }

    package var showsSourceText: Bool {
        switch kind {
        case .normal, .foldStart, .wrapContinuation: true
        case .virtualLine, .block: false
        }
    }

    /// Whether the row shows source line `line`. A fold header shows every line it stands for.
    package func showsSource(line: UInt32) -> Bool {
        switch kind {
        case .normal, .wrapContinuation: line == bufLine
        case .foldStart(let sourceLines): line >= bufLine && line - bufLine < sourceLines
        case .virtualLine, .block: false
        }
    }
}

extension CommittedWindow: PaneWindowContent {
    package func visibleRank(ofStoreIndex storeIndex: Int) -> Int? { hiddenRows.visibleRank(ofStoreIndex: storeIndex) }

    package func bufferLine(atPresentationRow presentationRow: Int) -> UInt32? {
        row(atPresentationRow: presentationRow)?.bufLine
    }

    package func paneRows(visibleRanks ranks: Range<Int>) -> [PaneRow] {
        presentedRows(visibleRanks: ranks).rows.map { PaneRow(bufLine: $0.bufLine, sourceLineCount: $0.sourceLineCount, text: $0.text) }
    }
}
