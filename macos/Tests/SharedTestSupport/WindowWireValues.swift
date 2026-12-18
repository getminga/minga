import Foundation
import MingaProtocol

// The values tests and previews author an editor window and its updates with: a whole window (`gui_window_content`), its overlay, viewport and rows deltas, its resident semantics and its gutter. `WindowWire` encodes each one as the BEAM does, and only the shared Rust core reads the bytes, so none of these is a decoded or committed value.

/// An absent section in a rows delta retains the previous file identity.
enum GUIFileIdentityUpdate: Sendable, Equatable {
    case set(GUIFileIdentity)
    case clear

    /// A replacement identity, or nil when the section explicitly clears it.
    var identity: GUIFileIdentity? {
        if case .set(let identity) = self { return identity }
        return nil
    }
}

/// An absent section in a rows delta retains the previous file icon.
enum GUIFileIconUpdate: Sendable, Equatable {
    case set(GUIFileIcon)
    case clear

    var fileIcon: GUIFileIcon? {
        if case .set(let icon) = self { return icon }
        return nil
    }
}

/// Omission retains the old value in a delta; an explicit clear removes it.
enum GUIReviewSourceUpdate: Sendable, Equatable {
    case set(GUIReviewSource)
    case clear

    var source: GUIReviewSource? {
        if case .set(let source) = self { return source }
        return nil
    }
}

/// Delta omission retains the cursor list; an explicit clear removes all cursors.
enum GUIMingaCursorUpdate: Sendable, Equatable {
    case set(GUIMingaCursor)
    case setMany([GUIMingaCursor])
    case clear

    /// A primary replacement cursor, or nil when the section explicitly clears it.
    var cursor: GUIMingaCursor? {
        switch self {
        case .set(let cursor): return cursor
        case .setMany(let cursors): return cursors.first
        case .clear: return nil
        }
    }

    /// Complete replacement cursor list, or empty when cleared.
    var cursors: [GUIMingaCursor] {
        switch self {
        case .set(let cursor): return [cursor]
        case .setMany(let cursors): return cursors
        case .clear: return []
        }
    }
}

struct GUIWindowOverlayDelta: Sendable, Equatable {
    let windowId: UInt16
    let contentEpoch: UInt32
    let cursorVisible: Bool
    let cursorRow: UInt16
    let cursorCol: UInt16
    let cursorShape: CursorShape
    let cursorline: GUICursorline?
    let accessibilityCursorUTF16: UInt32?
    let documentHighlights: [GUIDocumentHighlight]

    init(windowId: UInt16, contentEpoch: UInt32, cursorVisible: Bool, cursorRow: UInt16, cursorCol: UInt16, cursorShape: CursorShape, cursorline: GUICursorline?, accessibilityCursorUTF16: UInt32? = nil, documentHighlights: [GUIDocumentHighlight] = []) {
        self.windowId = windowId
        self.contentEpoch = contentEpoch
        self.cursorVisible = cursorVisible
        self.cursorRow = cursorRow
        self.cursorCol = cursorCol
        self.cursorShape = cursorShape
        self.cursorline = cursorline
        self.accessibilityCursorUTF16 = accessibilityCursorUTF16
        self.documentHighlights = documentHighlights
    }
}

/// A retained reference or complete row carried by an A1/A2 update.
enum GUIWindowRowDeltaEntry: Sendable, Equatable {
    /// Reuses an immutable-base row by durable identity and content hash.
    case reference(rowId: UInt64, contentHash: UInt32)
    /// Carries a complete semantic visual row.
    case full(GUIVisualRow)
}

/// One protocol-v11 A2 splice expressed in immutable-base coordinates.
struct GUIWindowRowSplice: Sendable, Equatable {
    /// Zero-based start coordinate in the immutable base.
    let startIndex: UInt32
    /// Number of immutable-base rows deleted.
    let deleteCount: UInt32
    /// Ref-or-full entries inserted at `startIndex`.
    let insertEntries: [GUIWindowRowDeltaEntry]

    /// Creates one A2 row splice.
    init(startIndex: UInt32, deleteCount: UInt32,
                insertEntries: [GUIWindowRowDeltaEntry]) {
        self.startIndex = startIndex
        self.deleteCount = deleteCount
        self.insertEntries = insertEntries
    }
}

/// An A1 complete snapshot, legacy-v10 A2 snapshot, or v11 A2 splice plan.
struct GUIWindowRowsDelta: Sendable, Equatable {
    let windowId: UInt16
    let contentEpoch: UInt32
    let cursorVisible: Bool
    let cursorRow: UInt16
    let cursorCol: UInt16
    let cursorShape: CursorShape
    let scrollLeft: UInt16
    /// Complete entries for A1 or legacy-v10 A2; empty for v11 A2.
    let rows: [GUIWindowRowDeltaEntry]
    /// Immutable base row count for v11 A2.
    let baseRowCount: UInt32?
    /// Exact result row count for v11 A2.
    let resultRowCount: UInt32?
    /// V11 A2 row splices; nil for complete snapshots.
    let rowSplices: [GUIWindowRowSplice]?
    let selection: GUISelectionOverlay?
    let searchMatches: [GUISearchMatch]
    let diagnosticUnderlines: [GUIDiagnosticUnderline]
    let documentHighlights: [GUIDocumentHighlight]
    let lineAnnotations: [GUILineAnnotation]
    let paneGeometry: GUIPaneGeometry?
    let cursorline: GUICursorline?
    let scrollPresentation: GUIScrollPresentation?
    let accessibilityLabel: String
    let accessibilityGeneration: UInt64
    let accessibilityCursor: GUIAccessibilityCursor?
    let accessibilitySelectionRanges: [GUIAccessibilityRange]
    /// Section `0x0D`: the hidden store-row ranges of the resulting unwrapped resident store, or nil when the frame omits the section, which means no hidden rows.
    let hiddenRows: HiddenRowRanges?
    let fileIdentityUpdate: GUIFileIdentityUpdate?
    let fileIconUpdate: GUIFileIconUpdate?
    let reviewSourceUpdate: GUIReviewSourceUpdate?
    let mingaCursorUpdate: GUIMingaCursorUpdate?

    init(windowId: UInt16, contentEpoch: UInt32, cursorVisible: Bool, cursorRow: UInt16,
         cursorCol: UInt16, cursorShape: CursorShape, scrollLeft: UInt16,
         rows: [GUIWindowRowDeltaEntry], selection: GUISelectionOverlay?,
         searchMatches: [GUISearchMatch], diagnosticUnderlines: [GUIDiagnosticUnderline],
         documentHighlights: [GUIDocumentHighlight], lineAnnotations: [GUILineAnnotation],
         paneGeometry: GUIPaneGeometry?, cursorline: GUICursorline?,
         scrollPresentation: GUIScrollPresentation? = nil,
         accessibilityLabel: String = "",
         accessibilityGeneration: UInt64 = 0,
         accessibilityCursor: GUIAccessibilityCursor? = nil,
         accessibilitySelectionRanges: [GUIAccessibilityRange] = [],
         hiddenRows: HiddenRowRanges? = nil,
         fileIdentityUpdate: GUIFileIdentityUpdate? = nil,
         fileIconUpdate: GUIFileIconUpdate? = nil,
         reviewSourceUpdate: GUIReviewSourceUpdate? = nil,
         mingaCursorUpdate: GUIMingaCursorUpdate? = nil) {
        self.hiddenRows = hiddenRows
        self.fileIdentityUpdate = fileIdentityUpdate
        self.fileIconUpdate = fileIconUpdate
        self.reviewSourceUpdate = reviewSourceUpdate
        self.mingaCursorUpdate = mingaCursorUpdate
        self.windowId = windowId
        self.contentEpoch = contentEpoch
        self.cursorVisible = cursorVisible
        self.cursorRow = cursorRow
        self.cursorCol = cursorCol
        self.cursorShape = cursorShape
        self.scrollLeft = scrollLeft
        self.rows = rows
        self.baseRowCount = nil
        self.resultRowCount = nil
        self.rowSplices = nil
        self.selection = selection
        self.searchMatches = searchMatches
        self.diagnosticUnderlines = diagnosticUnderlines
        self.documentHighlights = documentHighlights
        self.lineAnnotations = lineAnnotations
        self.paneGeometry = paneGeometry
        self.cursorline = cursorline
        self.scrollPresentation = scrollPresentation
        self.accessibilityLabel = accessibilityLabel
        self.accessibilityGeneration = accessibilityGeneration
        self.accessibilityCursor = accessibilityCursor
        self.accessibilitySelectionRanges = accessibilitySelectionRanges
    }

    /// Creates a protocol-v11 A2 delta containing immutable-base row splices.
    init(windowId: UInt16, contentEpoch: UInt32, cursorVisible: Bool, cursorRow: UInt16,
         cursorCol: UInt16, cursorShape: CursorShape, scrollLeft: UInt16,
         baseRowCount: UInt32, resultRowCount: UInt32, rowSplices: [GUIWindowRowSplice],
         selection: GUISelectionOverlay?, searchMatches: [GUISearchMatch],
         diagnosticUnderlines: [GUIDiagnosticUnderline],
         documentHighlights: [GUIDocumentHighlight], lineAnnotations: [GUILineAnnotation],
         paneGeometry: GUIPaneGeometry?, cursorline: GUICursorline?,
         scrollPresentation: GUIScrollPresentation? = nil,
         accessibilityLabel: String = "",
         accessibilityGeneration: UInt64 = 0,
         accessibilityCursor: GUIAccessibilityCursor? = nil,
         accessibilitySelectionRanges: [GUIAccessibilityRange] = [],
         hiddenRows: HiddenRowRanges? = nil,
         fileIdentityUpdate: GUIFileIdentityUpdate? = nil,
         fileIconUpdate: GUIFileIconUpdate? = nil,
         reviewSourceUpdate: GUIReviewSourceUpdate? = nil,
         mingaCursorUpdate: GUIMingaCursorUpdate? = nil) {
        self.hiddenRows = hiddenRows
        self.fileIdentityUpdate = fileIdentityUpdate
        self.fileIconUpdate = fileIconUpdate
        self.reviewSourceUpdate = reviewSourceUpdate
        self.mingaCursorUpdate = mingaCursorUpdate
        self.windowId = windowId
        self.contentEpoch = contentEpoch
        self.cursorVisible = cursorVisible
        self.cursorRow = cursorRow
        self.cursorCol = cursorCol
        self.cursorShape = cursorShape
        self.scrollLeft = scrollLeft
        self.rows = []
        self.baseRowCount = baseRowCount
        self.resultRowCount = resultRowCount
        self.rowSplices = rowSplices
        self.selection = selection
        self.searchMatches = searchMatches
        self.diagnosticUnderlines = diagnosticUnderlines
        self.documentHighlights = documentHighlights
        self.lineAnnotations = lineAnnotations
        self.paneGeometry = paneGeometry
        self.cursorline = cursorline
        self.scrollPresentation = scrollPresentation
        self.accessibilityLabel = accessibilityLabel
        self.accessibilityGeneration = accessibilityGeneration
        self.accessibilityCursor = accessibilityCursor
        self.accessibilitySelectionRanges = accessibilitySelectionRanges
    }
}

/// The rows of an unwrapped resident store that closed folds hide, and the projection between the store's two coordinate spaces.
///
/// An unwrapped resident store holds a row for every source line, including the lines a closed fold hides. The BEAM sends the hidden store-row ranges with each frame (section `0x0D`); the frontend never decides what a fold hides, it applies this list.
///
/// A *store index* is a row's position in the retained store. Wire row references (A2 splices, A9 semantics) use it, and so do row lookups. A *visible rank* is `store index - hidden rows before it`, defined only for a row that is not hidden. Every presentation quantity counts visible ranks: the committed anchor's position, a local scroll offset, scroll bounds, the scrollbar, the rows drawn for a viewport, a row's y position and the row a pointer hits.
///
/// Every query is a binary search over the ranges, so a change to the list costs nothing per row, whatever the size of the fold.
struct HiddenRowRanges: Sendable, Equatable {
    /// First hidden store index of each range, ascending.
    private let starts: [Int]
    /// One past the last hidden store index of each range.
    private let ends: [Int]
    /// `hiddenBefore[i]` is the number of hidden rows in the ranges before range `i`; the last entry is the total.
    private let hiddenBefore: [Int]
    /// `visibleStarts[i]` is the visible rank of the first visible row after range `i`, equal to the number of visible rows before it.
    private let visibleStarts: [Int]

    /// A store with no hidden rows, where store index and visible rank are the same number.
    static let empty = HiddenRowRanges(starts: [], ends: [])

    private init(starts: [Int], ends: [Int]) {
        var hiddenBefore = [0]
        hiddenBefore.reserveCapacity(starts.count + 1)
        var visibleStarts: [Int] = []
        visibleStarts.reserveCapacity(starts.count)
        for (start, end) in zip(starts, ends) {
            let hidden = hiddenBefore[hiddenBefore.count - 1]
            visibleStarts.append(start - hidden)
            hiddenBefore.append(hidden + end - start)
        }
        self.starts = starts
        self.ends = ends
        self.hiddenBefore = hiddenBefore
        self.visibleStarts = visibleStarts
    }

    /// The list a frame carries, or nil when the list alone breaks the wire rules: ranges must be strictly ascending with at least one visible row between two ranges, each range must hold a row, and the first row of the store is never hidden.
    ///
    /// The store-size bound and the anchor check need the final store, so the frame transaction checks them (`fits(storeRowCount:)`).
    init?(ranges: [(startRow: UInt32, rowCount: UInt32)]) {
        var starts: [Int] = []
        var ends: [Int] = []
        starts.reserveCapacity(ranges.count)
        ends.reserveCapacity(ranges.count)
        var previousEnd = 0
        for range in ranges {
            let start = Int(range.startRow)
            let end = start + Int(range.rowCount)
            guard range.rowCount >= 1, start >= 1, start > previousEnd else { return nil }
            starts.append(start)
            ends.append(end)
            previousEnd = end
        }
        self.init(starts: starts, ends: ends)
    }

    /// Whether no row is hidden.
    var isEmpty: Bool { starts.isEmpty }

    /// Total number of hidden rows.
    var hiddenRowCount: Int { hiddenBefore[hiddenBefore.count - 1] }

    /// The hidden ranges as half-open store-index ranges, ascending.
    var storeRanges: [Range<Int>] { zip(starts, ends).map { $0..<$1 } }

    /// Whether every range lies inside a store of `storeRowCount` rows.
    func fits(storeRowCount: Int) -> Bool {
        (ends.last ?? 0) <= storeRowCount
    }

    /// Rows a store of `storeRowCount` rows shows: the store size less the hidden rows.
    func visibleRowCount(storeRowCount: Int) -> Int {
        max(storeRowCount - hiddenRowCount, 0)
    }

    /// This list without the range `removed`, if it holds it, and with `added` hidden as well, if it is not empty. Both must keep the list's spacing: `added` may not touch another range or the store's first row.
    func replacing(_ removed: Range<Int>, with added: Range<Int>) -> HiddenRowRanges {
        var ranges = storeRanges.filter { $0 != removed }
        if !added.isEmpty {
            ranges.append(added)
            ranges.sort { $0.lowerBound < $1.lowerBound }
        }
        return HiddenRowRanges(starts: ranges.map(\.lowerBound), ends: ranges.map(\.upperBound))
    }

    /// Whether the row at `storeIndex` is hidden.
    func isHidden(storeIndex: Int) -> Bool {
        let range = rangesStarting(atOrBefore: storeIndex)
        return range > 0 && storeIndex < ends[range - 1]
    }

    /// The visible rank of the row at `storeIndex`, or nil when a fold hides it.
    func visibleRank(ofStoreIndex storeIndex: Int) -> Int? {
        let range = rangesStarting(atOrBefore: storeIndex)
        if range > 0 && storeIndex < ends[range - 1] { return nil }
        return storeIndex - hiddenBefore[range]
    }

    /// The store index of the row shown at visible rank `rank`. A rank past the last visible row maps past the store's end by the same distance.
    func storeIndex(ofVisibleRank rank: Int) -> Int {
        rank + hiddenBefore[rangesShowing(beforeOrAt: rank)]
    }

    /// The first row at or after `storeIndex` that is not hidden.
    func firstVisibleStoreIndex(atOrAfter storeIndex: Int) -> Int {
        let range = rangesStarting(atOrBefore: storeIndex)
        return range > 0 && storeIndex < ends[range - 1] ? ends[range - 1] : storeIndex
    }

    /// The last row at or before `storeIndex` that is not hidden. The first row is never hidden, so this is total for a non-negative index.
    func lastVisibleStoreIndex(atOrBefore storeIndex: Int) -> Int {
        let range = rangesStarting(atOrBefore: storeIndex)
        return range > 0 && storeIndex < ends[range - 1] ? starts[range - 1] - 1 : storeIndex
    }

    /// The runs of store indices that show the visible ranks `ranks`, in order. Hidden rows between the runs are skipped without being visited.
    func storeRuns(showingVisibleRanks ranks: Range<Int>) -> [Range<Int>] {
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

    /// Number of ranges that start at or before `storeIndex`.
    private func rangesStarting(atOrBefore storeIndex: Int) -> Int {
        Self.count(in: starts, atOrBelow: storeIndex)
    }

    /// Number of ranges whose following visible row has a rank at or before `rank`, which is the number of ranges a row at `rank` follows.
    private func rangesShowing(beforeOrAt rank: Int) -> Int {
        Self.count(in: visibleStarts, atOrBelow: rank)
    }

    /// Number of entries in ascending `values` that are at or below `value`.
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

/// One `gui_window_content` (0x80) as Swift's decoder reads it, and the value tests and previews author a window with before `WindowWire` sends it to the shared Rust core as bytes.
///
/// Nothing draws from this value. The core holds every committed window, applies each delta to it and keeps its resident semantics; the renderer reads them through `MingaWindowProjection`. Slice 3D of #5800 deletes this decoder.
final class GUIWindowContent: Sendable {
    let windowId: UInt16
    let fullRefresh: Bool
    let contentEpoch: UInt32
    /// Whether the BEAM wants the cursor visible in this window.
    /// False when the minibuffer or other overlay has focus.
    let cursorVisible: Bool
    let cursorRow: UInt16
    let cursorCol: UInt16
    let cursorShape: CursorShape
    /// Horizontal scroll offset in display columns.
    let scrollLeft: UInt16
    /// How the rows address the document: explicit buffer lines (`windowed`) or the whole document (`resident`, `residentWrapped`).
    let rowStoreMode: ResidentRowStoreMode
    /// The rows as sent, in store order.
    let rows: [GUIVisualRow]
    let selection: GUISelectionOverlay?
    let searchMatches: [GUISearchMatch]
    let diagnosticUnderlines: [GUIDiagnosticUnderline]
    let documentHighlights: [GUIDocumentHighlight]
    let lineAnnotations: [GUILineAnnotation]
    let paneGeometry: GUIPaneGeometry?
    let cursorline: GUICursorline?
    let scrollPresentation: GUIScrollPresentation?
    /// Hidden store-row ranges of an unwrapped resident store. `.empty` for every other store.
    let hiddenRows: HiddenRowRanges

    /// Pane-local identity captured with the window's rows and geometry.
    let fileIdentity: GUIFileIdentity?
    let fileIcon: GUIFileIcon?
    let reviewSource: GUIReviewSource?
    let mingaCursor: GUIMingaCursor?
    let mingaCursors: [GUIMingaCursor]

    /// User-facing buffer identity for the pane's accessibility text area.
    let accessibilityLabel: String
    /// BEAM-owned identity for the lifetime of the content presented by this pane ID.
    let accessibilityGeneration: UInt64
    /// BEAM-resolved cursor position as visual row and row-local UTF-16 offset.
    let accessibilityCursor: GUIAccessibilityCursor?
    /// BEAM-resolved row-local UTF-16 ranges for the visible selection.
    let accessibilitySelectionRanges: [GUIAccessibilityRange]

    init(windowId: UInt16, fullRefresh: Bool, contentEpoch: UInt32 = 0, cursorVisible: Bool = true,
         cursorRow: UInt16, cursorCol: UInt16, cursorShape: CursorShape,
         scrollLeft: UInt16 = 0,
         rowStoreMode: ResidentRowStoreMode = .windowed,
         rows: [GUIVisualRow], selection: GUISelectionOverlay?,
         searchMatches: [GUISearchMatch],
         diagnosticUnderlines: [GUIDiagnosticUnderline],
         documentHighlights: [GUIDocumentHighlight],
         lineAnnotations: [GUILineAnnotation] = [],
         paneGeometry: GUIPaneGeometry? = nil,
         cursorline: GUICursorline? = nil,
         scrollPresentation: GUIScrollPresentation? = nil,
         accessibilityLabel: String = "",
         accessibilityGeneration: UInt64 = 0,
         accessibilityCursor: GUIAccessibilityCursor? = nil,
         accessibilitySelectionRanges: [GUIAccessibilityRange] = [],
         hiddenRows: HiddenRowRanges = .empty,
         fileIdentity: GUIFileIdentity? = nil,
         fileIcon: GUIFileIcon? = nil,
         reviewSource: GUIReviewSource? = nil,
         mingaCursor: GUIMingaCursor? = nil,
         mingaCursors: [GUIMingaCursor]? = nil) {
        let resolvedCursors = mingaCursors ?? mingaCursor.map { [$0] } ?? []
        self.windowId = windowId
        self.fullRefresh = fullRefresh
        self.contentEpoch = contentEpoch
        self.cursorVisible = cursorVisible
        self.cursorRow = cursorRow
        self.cursorCol = cursorCol
        self.cursorShape = cursorShape
        self.scrollLeft = scrollLeft
        self.rowStoreMode = rowStoreMode
        self.rows = rows
        self.selection = selection
        self.searchMatches = searchMatches
        self.diagnosticUnderlines = diagnosticUnderlines
        self.documentHighlights = documentHighlights
        self.lineAnnotations = lineAnnotations
        self.paneGeometry = paneGeometry
        self.cursorline = cursorline
        self.scrollPresentation = scrollPresentation
        self.hiddenRows = hiddenRows
        self.fileIdentity = fileIdentity
        self.fileIcon = fileIcon
        self.reviewSource = reviewSource
        self.mingaCursor = resolvedCursors.first
        self.mingaCursors = resolvedCursors
        self.accessibilityLabel = accessibilityLabel
        self.accessibilityGeneration = accessibilityGeneration
        self.accessibilityCursor = accessibilityCursor
        self.accessibilitySelectionRanges = accessibilitySelectionRanges
    }
}

struct GUIResidentRowSplice: Sendable, Equatable {
    let start: UInt32
    let deleteCount: UInt32
    let insertCount: UInt32

    init(start: UInt32, deleteCount: UInt32, insertCount: UInt32) {
        self.start = start
        self.deleteCount = deleteCount
        self.insertCount = insertCount
    }
}

struct GUIResidentGuideRun: Sendable, Equatable {
    let start: UInt32
    let end: UInt32
    let level: UInt16

    init(start: UInt32, end: UInt32, level: UInt16) {
        self.start = start
        self.end = end
        self.level = level
    }
}

struct GUIResidentGuideReplacement: Sendable, Equatable {
    let start: UInt32
    let end: UInt32
    let runs: [GUIResidentGuideRun]

    init(start: UInt32, end: UInt32, runs: [GUIResidentGuideRun]) {
        self.start = start
        self.end = end
        self.runs = runs
    }
}

struct GUIResidentDiagnosticReplacement: Sendable, Equatable {
    let start: UInt32
    let end: UInt32
    let diagnostics: [GUIResidentDiagnostic]

    init(start: UInt32, end: UInt32, diagnostics: [GUIResidentDiagnostic]) {
        self.start = start
        self.end = end
        self.diagnostics = diagnostics
    }
}

struct GUIResidentAnnotationReplacement: Sendable, Equatable {
    let start: UInt32
    let end: UInt32
    let annotations: [GUIResidentAnnotation]

    init(start: UInt32, end: UInt32, annotations: [GUIResidentAnnotation]) {
        self.start = start
        self.end = end
        self.annotations = annotations
    }
}

enum GUIResidentAnnotationUpdate: Sendable, Equatable {
    case retain
    case replace([GUIResidentAnnotation])
    case replaceRanges([GUIResidentAnnotationReplacement])
}

enum GUIResidentDiagnosticUpdate: Sendable, Equatable {
    case retain
    case replace([GUIResidentDiagnostic])
    case replaceRanges([GUIResidentDiagnosticReplacement])
}

struct GUIResidentSemanticsHeader: Sendable, Equatable {
    let version: UInt8
    let mode: UInt8
    let windowId: UInt16
    let contentEpoch: UInt32
    let baseRevision: UInt32
    let revision: UInt32
    let targetRowRevision: UInt32
    let rowCount: UInt32
    let firstRowId: UInt64
    let lastRowId: UInt64

    init(
        version: UInt8, mode: UInt8, windowId: UInt16, contentEpoch: UInt32, baseRevision: UInt32, revision: UInt32,
        targetRowRevision: UInt32, rowCount: UInt32, firstRowId: UInt64, lastRowId: UInt64
    ) {
        self.version = version
        self.mode = mode
        self.windowId = windowId
        self.contentEpoch = contentEpoch
        self.baseRevision = baseRevision
        self.revision = revision
        self.targetRowRevision = targetRowRevision
        self.rowCount = rowCount
        self.firstRowId = firstRowId
        self.lastRowId = lastRowId
    }
}

struct GUIResidentGuideUpdate: Sendable, Equatable {
    let tabWidth: UInt8
    let activeGuideCol: UInt16
    let guideCols: [UInt16]
    let rowSplices: [GUIResidentRowSplice]
    let replacements: [GUIResidentGuideReplacement]

    init(
        tabWidth: UInt8, activeGuideCol: UInt16, guideCols: [UInt16], rowSplices: [GUIResidentRowSplice],
        replacements: [GUIResidentGuideReplacement]
    ) {
        self.tabWidth = tabWidth
        self.activeGuideCol = activeGuideCol
        self.guideCols = guideCols
        self.rowSplices = rowSplices
        self.replacements = replacements
    }
}

struct GUIResidentSemanticsUpdate: Sendable, Equatable {
    let header: GUIResidentSemanticsHeader
    let cursor: GUIResidentCursor
    let cursorline: GUIResidentCursorline?
    let selection: GUIResidentSelection?
    let guides: GUIResidentGuideUpdate
    let diagnostics: GUIResidentDiagnosticUpdate
    let annotations: GUIResidentAnnotationUpdate

    var version: UInt8 { header.version }
    var mode: UInt8 { header.mode }
    var windowId: UInt16 { header.windowId }
    var contentEpoch: UInt32 { header.contentEpoch }
    var baseRevision: UInt32 { header.baseRevision }
    var revision: UInt32 { header.revision }
    var targetRowRevision: UInt32 { header.targetRowRevision }
    var rowCount: UInt32 { header.rowCount }
    var firstRowId: UInt64 { header.firstRowId }
    var lastRowId: UInt64 { header.lastRowId }
    var tabWidth: UInt8 { guides.tabWidth }
    var activeGuideCol: UInt16 { guides.activeGuideCol }
    var guideCols: [UInt16] { guides.guideCols }
    var rowSplices: [GUIResidentRowSplice] { guides.rowSplices }
    var guideReplacements: [GUIResidentGuideReplacement] { guides.replacements }

    init(
        header: GUIResidentSemanticsHeader, cursor: GUIResidentCursor, cursorline: GUIResidentCursorline?,
        selection: GUIResidentSelection?, guides: GUIResidentGuideUpdate, diagnostics: GUIResidentDiagnosticUpdate,
        annotations: GUIResidentAnnotationUpdate
    ) {
        self.header = header
        self.cursor = cursor
        self.cursorline = cursorline
        self.selection = selection
        self.guides = guides
        self.diagnostics = diagnostics
        self.annotations = annotations
    }

    init(
        version: UInt8, mode: UInt8, windowId: UInt16, contentEpoch: UInt32, baseRevision: UInt32, revision: UInt32,
        targetRowRevision: UInt32, rowCount: UInt32, firstRowId: UInt64, lastRowId: UInt64, cursor: GUIResidentCursor,
        cursorline: GUIResidentCursorline?, selection: GUIResidentSelection?, tabWidth: UInt8, activeGuideCol: UInt16,
        guideCols: [UInt16], rowSplices: [GUIResidentRowSplice], guideReplacements: [GUIResidentGuideReplacement],
        diagnostics: GUIResidentDiagnosticUpdate, annotations: GUIResidentAnnotationUpdate
    ) {
        self.init(
            header: GUIResidentSemanticsHeader(
                version: version, mode: mode, windowId: windowId, contentEpoch: contentEpoch,
                baseRevision: baseRevision, revision: revision, targetRowRevision: targetRowRevision,
                rowCount: rowCount, firstRowId: firstRowId, lastRowId: lastRowId),
            cursor: cursor,
            cursorline: cursorline,
            selection: selection,
            guides: GUIResidentGuideUpdate(
                tabWidth: tabWidth, activeGuideCol: activeGuideCol, guideCols: guideCols, rowSplices: rowSplices,
                replacements: guideReplacements),
            diagnostics: diagnostics,
            annotations: annotations
        )
    }
}

extension Wire {
    /// How one gutter command carries the overview: the whole overview, or the committed one of the same revision.
    enum DiagnosticOverviewUpdate: Sendable, Equatable {
        case replace(DiagnosticOverview)
        case retain(revision: UInt64)
    }

    /// Entry-state transition carried by one gutter command.
    enum GutterEntryUpdate: Sendable {
        case replace(GutterEntries)
        case retainResident(ResidentGutterIdentity)
    }

    /// One `gui_gutter` as a test authors it: the gutter's metadata plus a replacement or a retain of the resident entries the core holds.
    struct WindowGutterUpdate: Sendable {
        let windowId: UInt16
        let contentRow: UInt16
        let contentCol: UInt16
        let contentHeight: UInt16
        let isActive: Bool
        let contentWidth: UInt16
        let cursorLine: UInt32
        let cursorDiagnostic: String?
        let lineNumberStyle: LineNumberStyle
        let lineNumberWidth: UInt8
        let signColWidth: UInt8
        let entryUpdate: GutterEntryUpdate
        let diagnosticOverviewUpdate: DiagnosticOverviewUpdate?
        /// Complete visual-mark replacement, independent of resident entry retention.
        let reviewMarks: [UInt64: GutterReviewMark]

        /// Creates one gutter command from its fields.
        init(windowId: UInt16, contentRow: UInt16, contentCol: UInt16, contentHeight: UInt16, isActive: Bool, contentWidth: UInt16, cursorLine: UInt32, lineNumberStyle: LineNumberStyle, lineNumberWidth: UInt8, signColWidth: UInt8, entryUpdate: GutterEntryUpdate, cursorDiagnostic: String? = nil, diagnosticOverviewUpdate: DiagnosticOverviewUpdate? = nil, reviewMarks: [UInt64: GutterReviewMark] = [:]) {
            self.windowId = windowId
            self.contentRow = contentRow
            self.contentCol = contentCol
            self.contentHeight = contentHeight
            self.isActive = isActive
            self.contentWidth = contentWidth
            self.cursorLine = cursorLine
            self.cursorDiagnostic = cursorDiagnostic
            self.lineNumberStyle = lineNumberStyle
            self.lineNumberWidth = lineNumberWidth
            self.signColWidth = signColWidth
            self.entryUpdate = entryUpdate
            self.diagnosticOverviewUpdate = diagnosticOverviewUpdate
            self.reviewMarks = reviewMarks
        }

        /// Creates a replacement transition from resolved gutter state.
        init(replacing gutter: WindowGutter) {
            self.init(
                windowId: gutter.windowId, contentRow: gutter.contentRow,
                contentCol: gutter.contentCol, contentHeight: gutter.contentHeight,
                isActive: gutter.isActive, contentWidth: gutter.contentWidth,
                cursorLine: gutter.cursorLine, lineNumberStyle: gutter.lineNumberStyle,
                lineNumberWidth: gutter.lineNumberWidth, signColWidth: gutter.signColWidth,
                entryUpdate: .replace(gutter.entries),
                cursorDiagnostic: gutter.cursorDiagnostic,
                diagnosticOverviewUpdate: gutter.diagnosticOverview.map { .replace($0) },
                reviewMarks: gutter.reviewMarks
            )
        }
    }
}
