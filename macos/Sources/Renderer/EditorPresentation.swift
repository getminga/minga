import AppKit
import CoreText
import Foundation
import MingaProtocol
import MingaRustCore
import MingaUI

/// Frontend-local transform captured with the Metal draw that produced a visible editor frame.
package struct EditorLocalPresentationTransform: Sendable, Equatable {
    package let windowId: UInt16
    package let offset: CGPoint

    package init(windowId: UInt16, offset: CGPoint) {
        self.windowId = windowId
        self.offset = offset
    }
}

// MARK: - Fold motion

/// One frame of a fold opening or closing, as the renderer places one window's rows.
///
/// The renderer draws `content`: the committed content with the moving fold's first `bodyRows` rows shown. Rows above the fold and its header stay put. The fold's rows sit under the header at their open places and show only inside the gap, the open part of the fold. The rows after them follow the gap's bottom edge.
package struct FoldMotionFrame: Sendable {
    let windowId: UInt16
    /// The rows to draw: the committed content with the moving fold's first `bodyRows` rows shown.
    package let content: CommittedWindow
    /// Presentation row of the fold header in `content`.
    package let headerRow: Int
    /// Fold rows `content` shows below the header: the fold's rows, at most the rows below the header in the viewport.
    package let bodyRows: Int
    /// Fold rows the committed content shows below the header: all of them when the fold opened, none when it closed.
    package let committedBodyRows: Int
    /// Height of the gap in rows, from 0 (closed) to `bodyRows` (open).
    package let gapRows: Float
    /// The closed fold's header row, whose capsule and closing word fade.
    package let closedHeader: RenderRow
    /// Opacity of the capsule, its ellipsis, the closer and the count: 1 closed, 0 open.
    package let capsuleOpacity: Float
    /// Size of the capsule and its ellipsis against their full size: 1 closed, 0.6 open.
    package let capsuleScale: Float
    /// Share of its cells the capsule and the unpainted cell on each side of it still take: 1 closed, 0 open.
    /// The closer and the count follow the capsule's right edge, so the tail closes up toward the line's text.
    package let capsuleWidth: Float
    /// How far the gutter mark has turned from ▸ (0) to ▾ (1).
    package let markTurn: Float

    /// The gutter mark's turn in radians, clockwise from ▸: 0 closed, a quarter turn open.
    package var markAngle: Float { Self.markAngle(turn: markTurn) }

    /// The mark's angle in radians for `turn`, its share of the quarter turn from ▸ (0) to ▾ (1). The resting marks use it
    /// too, so a mark at rest and a mark at either end of a motion draw the same angle.
    package static func markAngle(turn: Float) -> Float { turn * .pi / 2 }

    /// Whether `row` is one of the fold's rows, which show only inside the gap.
    func isBodyRow(_ row: Int) -> Bool {
        row > headerRow && row <= headerRow + bodyRows
    }

    /// Rows that `row` moves from its place in `content`: the rows after the fold's rows follow the gap's bottom edge.
    package func shiftRows(row: Int) -> Float {
        row > headerRow + bodyRows ? gapRows - Float(bodyRows) : 0
    }

    /// Pixels that `row` moves from its place in `content`.
    func shiftPx(row: Int, pitchPx: Float) -> Float {
        shiftRows(row: row) * pitchPx
    }

    /// The lowest y a part of `row` may reach: the gap's bottom for a fold row, otherwise `paneBottom`.
    package func clipBottomPx(row: Int, originPx: Float, pitchPx: Float, paneBottom: Float) -> Float {
        guard isBodyRow(row) else { return paneBottom }
        return min(paneBottom, originPx + (Float(headerRow + 1) + gapRows) * pitchPx)
    }

    /// Pixels from the top of `row` to the gap's bottom edge, or nil when `row` is not one of the fold's rows. Anything drawn on a fold row stops there.
    package func gapBottomBelowRowTopPx(row: Int, pitchPx: Float) -> Float? {
        guard isBodyRow(row) else { return nil }
        return (Float(headerRow + 1) + gapRows - Float(row)) * pitchPx
    }

    /// The row of the committed content that `row` of `content` is, or nil for a fold row the committed content hides.
    package func committedRow(_ row: Int) -> Int? {
        if row <= headerRow { return row }
        if isBodyRow(row) { return committedBodyRows > 0 ? row : nil }
        return row - bodyRows + committedBodyRows
    }

    /// Pixels from where `row` draws now to where the committed layout places it, or nil for a fold row the committed layout hides.
    package func committedShiftPx(row: Int, pitchPx: Float) -> Float? {
        committedRow(row).map { Float($0 - row) * pitchPx - shiftPx(row: row, pitchPx: pitchPx) }
    }
}

/// A cubic Bézier timing curve from (0, 0) to (1, 1), as CSS `cubic-bezier(x1, y1, x2, y2)` defines it.
package struct CubicBezierEasing: Sendable, Equatable {
    let x1: Double, y1: Double, x2: Double, y2: Double

    package init(x1: Double, y1: Double, x2: Double, y2: Double) {
        self.x1 = x1
        self.y1 = y1
        self.x2 = x2
        self.y2 = y2
    }

    /// CSS `ease-out`: `cubic-bezier(0, 0, 0.58, 1)`.
    package static let cssEaseOut = CubicBezierEasing(x1: 0, y1: 0, x2: 0.58, y2: 1)

    /// The curve's height where its x is `t`, for `t` from 0 to 1; values outside clamp to the ends.
    ///
    /// The curve is a function of its parameter, not of x, so this first finds the parameter whose x is `t`. Both control x values lie in [0, 1], so x rises with the parameter and bisection always converges. Newton's method would not: `cssEaseOut`'s slope in x is 0 at the start.
    package func value(at t: Double) -> Double {
        if t <= 0 { return 0 }
        if t >= 1 { return 1 }
        var low = 0.0, high = 1.0
        // 40 halvings place the parameter within 1e-12, far below one frame's step.
        for _ in 0..<40 {
            let mid = (low + high) / 2
            if Self.coordinate(mid, x1, x2) < t { low = mid } else { high = mid }
        }
        return Self.coordinate((low + high) / 2, y1, y2)
    }

    /// One coordinate of the curve at parameter `s`, from its two control values; the end points are 0 and 1.
    private static func coordinate(_ s: Double, _ c1: Double, _ c2: Double) -> Double {
        let r = 1 - s
        return 3 * r * r * s * c1 + 3 * r * s * s * c2 + s * s * s
    }
}

/// A fold opening or closing in one window: 160 ms on CSS `ease-out`, the curve of the approved mock-up.
///
/// A frontend-local presentation: the committed content is already final, this only decides where its rows draw for a moment. Any newer content for the window, scroll or resize ends it at its final state; a pointer press ends it after acting on the row the frame on screen drew under it. `frame(at:)` is a pure function of time.
package struct FoldTransition: Sendable {
    /// How long a fold takes to open or close.
    package static let duration: CFTimeInterval = 0.160
    /// Capsule size when the fold is open, against its closed size.
    static let openCapsuleScale: Float = 0.6

    let windowId: UInt16
    let startTime: CFTimeInterval
    /// Whether the fold opens; false when it closes.
    package let opens: Bool
    /// Identity of the committed content the transition ends on.
    let targetIdentity: UUID
    /// The committed content with the moving fold's first `bodyRows` rows shown.
    package let content: CommittedWindow
    package let headerRow: Int
    package let bodyRows: Int
    package let committedBodyRows: Int
    package let closedHeader: RenderRow

    /// Elapsed share of the duration at `now`, from 0 to 1.
    func progress(at now: CFTimeInterval) -> Double {
        min(max((now - startTime) / Self.duration, 0), 1)
    }

    /// Whether the transition has reached its final state at `now`.
    package func isFinished(at now: CFTimeInterval) -> Bool {
        progress(at: now) >= 1
    }

    /// Whether `content` is still the content the transition ends on.
    package func continues(with content: CommittedWindow?) -> Bool {
        content?.renderIdentity == targetIdentity
    }

    /// The one curve the slide, the fades, the capsule's shrink and the mark's turn share.
    package static let easing = CubicBezierEasing.cssEaseOut

    /// The frame to draw at `now`.
    package func frame(at now: CFTimeInterval) -> FoldMotionFrame {
        let eased = Self.easing.value(at: progress(at: now))
        let openness = Float(opens ? eased : 1 - eased)
        return FoldMotionFrame(
            windowId: windowId, content: content, headerRow: headerRow, bodyRows: bodyRows,
            committedBodyRows: committedBodyRows, gapRows: Float(bodyRows) * openness, closedHeader: closedHeader,
            capsuleOpacity: 1 - openness,
            capsuleScale: Self.openCapsuleScale + (1 - Self.openCapsuleScale) * (1 - openness),
            capsuleWidth: 1 - openness,
            markTurn: openness
        )
    }

    /// The transition from `previous` to `next`, or nil when the change must show at once.
    ///
    /// It animates only when exactly one fold opened or closed in an A2 row splice that kept the epoch, the layout and the scroll position, with the fold's header in the viewport, no local scroll in the window, and Reduce Motion off.
    package static func begin(
        from previous: CommittedWindow, to next: CommittedWindow, at now: CFTimeInterval,
        localMotion: Bool, reduceMotion: Bool
    ) -> FoldTransition? {
        guard !reduceMotion, !localMotion, sameScrollPosition(previous, next),
              let change = changedFold(from: previous, to: next) else { return nil }
        let header = change.range.lowerBound - 1
        guard sameAnchorRow(previous, next, header: header),
              let viewportRows = next.paneGeometry.map({ Int($0.textRect.height) }),
              let headerRank = next.hiddenRows.visibleRank(ofStoreIndex: header) else { return nil }
        let headerRow = headerRank - next.presentationRowOrigin
        guard (0..<viewportRows).contains(headerRow),
              let closedRow = (change.opens ? previous : next).row(at: header),
              closedRow.rowType == GUIVisualRowType.foldStart.rawValue else { return nil }
        let closedHeader = RenderRow(closedRow)
        let bodyRows = min(change.range.count, viewportRows - headerRow - 1)
        // Only the fold's first rows can show; the rest stay hidden, so a long fold costs what a short one does.
        let presented = next.hiddenRows.replacing(
            change.range, with: (change.range.lowerBound + bodyRows)..<change.range.upperBound
        )
        return FoldTransition(
            windowId: next.windowId, startTime: now, opens: change.opens, targetIdentity: next.renderIdentity,
            content: next.presenting(hiddenRows: presented), headerRow: headerRow, bodyRows: bodyRows,
            committedBodyRows: change.opens ? change.range.count : 0, closedHeader: closedHeader
        )
    }

    /// Whether `next` is an A2 row splice of `previous` that kept the epoch, the layout, the horizontal scroll and the scroll sequence.
    private static func sameScrollPosition(_ previous: CommittedWindow, _ next: CommittedWindow) -> Bool {
        guard next.windowId == previous.windowId, next.sourceLineShiftsKnown,
              previous.rowStoreMode == .resident, next.rowStoreMode == .resident,
              next.contentEpoch == previous.contentEpoch, next.scrollLeft == 0, previous.scrollLeft == 0,
              let before = previous.scrollPresentation, let after = next.scrollPresentation else { return false }
        return before.layoutGeneration == after.layoutGeneration && before.scrollSeq == after.scrollSeq
    }

    /// The one fold that opened or closed between the two contents, with its store rows, or nil when none or several did.
    ///
    /// A fold is known by its first hidden row's identity and its size, so an edit above a fold, which only moves its store indices, changes nothing. The fold's rows must sit at the same store indices in both stores.
    package static func changedFold(from previous: CommittedWindow, to next: CommittedWindow) -> (range: Range<Int>, opens: Bool)? {
        let before = previous.hiddenRows.storeRanges, after = next.hiddenRows.storeRanges
        guard abs(before.count - after.count) == 1 else { return nil }
        let beforeFolds = foldKeys(before, in: previous), afterFolds = foldKeys(after, in: next)
        let opened = beforeFolds.filter { afterFolds[$0.key] == nil }
        let closed = afterFolds.filter { beforeFolds[$0.key] == nil }
        let change: (range: Range<Int>, opens: Bool)
        if opened.count == 1, closed.isEmpty, let fold = opened.first {
            change = (fold.value, true)
        } else if closed.count == 1, opened.isEmpty, let fold = closed.first {
            change = (fold.value, false)
        } else {
            return nil
        }
        let firstRow = change.range.lowerBound
        guard let beforeRow = previous.row(at: firstRow), let afterRow = next.row(at: firstRow),
              beforeRow.rowID == afterRow.rowID else { return nil }
        return change
    }

    /// A fold's identity: its first hidden row and how many rows it hides.
    private struct FoldKey: Hashable {
        let firstRowId: UInt64
        let rowCount: Int
    }

    /// Each hidden range of `content` by its fold identity.
    private static func foldKeys(_ ranges: [Range<Int>], in content: CommittedWindow) -> [FoldKey: Range<Int>] {
        var keys: [FoldKey: Range<Int>] = [:]
        for range in ranges {
            guard let row = content.row(at: range.lowerBound) else { continue }
            keys[FoldKey(firstRowId: row.rowID, rowCount: range.count)] = range
        }
        return keys
    }

    /// Whether both contents anchor their top on the same row. The fold header's row is replaced when a fold opens or closes, so an anchor on the header counts as the same row.
    private static func sameAnchorRow(_ previous: CommittedWindow, _ next: CommittedWindow, header: Int) -> Bool {
        guard let before = previous.scrollPresentation, let after = next.scrollPresentation,
              let beforeIndex = previous.residentStoreIndex(anchorLine: before.anchorTop, visualRowOffset: Int(before.anchorVisualRowOffset)),
              let afterIndex = next.residentStoreIndex(anchorLine: after.anchorTop, visualRowOffset: Int(after.anchorVisualRowOffset)) else {
            return false
        }
        if beforeIndex == header && afterIndex == header { return true }
        guard let beforeRow = previous.row(at: beforeIndex), let afterRow = next.row(at: afterIndex) else { return false }
        return beforeRow.rowID == afterRow.rowID
    }
}

/// One editor presentation known to have reached the display surface.
package struct VisibleEditorPresentation: Sendable {
    package let snapshot: CommittedEditorSnapshot
    package let localTransform: EditorLocalPresentationTransform?
    package var textLayout: PresentedTextLayout? = nil
    package var geometry: PresentedEditorGeometry? = nil
}

/// Pointer geometry captured from the same draw as the visible text layout.
package struct PresentedEditorGeometry: Sendable {
    package struct ReviewHead: Sendable {
        let windowID: UInt16
        let gutterRevision: UInt64
        let kind: ReviewRibbonKind
        let unit: UInt64
        let sourceLine: UInt32
        let byteColumn: UInt32
        let ownerLabel: String?
    }

    package struct RibbonMark: Sendable {
        package let rect: CGRect
        package let head: ReviewHead?
    }

    package struct MingaCursor: Sendable {
        let windowID: UInt16
        let label: CGRect
        let cursor: GUIMingaCursor
    }

    package enum RibbonHit: Equatable {
        case mark
        case head(OutboundAction)
    }

    /// A closed fold's capsule, closing word and hidden-line count as the committed frame draws them, in view points, even while a fold is
    /// in motion. A header keeps its fold's closing word when the fold has one, and only a decoration fold, whose row has no line text, has a count.
    /// No click hit-tests them (the BEAM decides a capsule click from the row it sent); the storyboard's layout audit measures them
    /// (docs/design/anatomy.md, Folds).
    package struct FoldSummary: Sendable, Equatable {
        /// The capsule's pill, clipped to the pane.
        package let capsule: CGRect
        /// Whether this is a decoration fold's row, which starts with its capsule and is the only fold with a count.
        package let decoration: Bool
        /// The closing word's cells over the full row height, clipped to the pane, or nil when the header has none.
        package let closer: CGRect?
        /// The count's cells over the full row height, clipped to the pane, or nil when the header has none: only a
        /// decoration fold has a count.
        package let count: CGRect?
        /// The header row's text and the display columns of its tail's parts, read only when a text is asked for.
        package let rowText: String
        package let capsuleColumns: Range<Int>
        package let closerColumns: Range<Int>?
        package let countColumns: Range<Int>?

        package var capsuleText: String { CoreTextMetalRenderer.columnText(rowText, capsuleColumns) }
        package var closerText: String? { closerColumns.map { CoreTextMetalRenderer.columnText(rowText, $0) } }
        package var countText: String? { countColumns.map { CoreTextMetalRenderer.columnText(rowText, $0) } }
    }

    /// An inline object's capsule as this frame drew it, in view points (#5297, #5301). Clicks, hover, drags and accessibility read it.
    package struct InlineObject: Sendable, Equatable {
        package enum Part: Equatable, Sendable {
            /// The 2-cell icon slot on an image capsule, which shows × while the pointer is on the capsule.
            case remove
            case body
        }

        package let windowID: UInt16
        package let objectID: UInt32
        package let kind: GUIInlineObject.Kind
        /// The capsule's pill, clipped to the pane.
        package let rect: CGRect
        /// The icon slot, the remove button's target for image markers.
        package let iconRect: CGRect
        /// The text positions at the capsule's two edges, where a drop or a moved object lands.
        package let start: EditorTextTarget
        package let end: EditorTextTarget
        package let label: String
        package let accessibilityLabel: String

        package init(
            windowID: UInt16, objectID: UInt32, kind: GUIInlineObject.Kind, rect: CGRect,
            iconRect: CGRect, start: EditorTextTarget, end: EditorTextTarget,
            label: String, accessibilityLabel: String
        ) {
            self.windowID = windowID
            self.objectID = objectID
            self.kind = kind
            self.rect = rect
            self.iconRect = iconRect
            self.start = start
            self.end = end
            self.label = label
            self.accessibilityLabel = accessibilityLabel
        }

        package func part(at point: CGPoint) -> Part? {
            guard rect.contains(point) else { return nil }
            return (kind == .image || kind == .file) && iconRect.contains(point) ? .remove : .body
        }

        /// The capsule edge nearer `x`.
        func nearerEdge(to x: CGFloat) -> EditorTextTarget {
            x < rect.midX ? start : end
        }
    }

    let cellSize: CGSize
    let caret: CGRect?
    let ribbonMarks: [RibbonMark]
    package var foldSummaries: [FoldSummary] = []
    /// Every inline object capsule this frame drew, in view points, after the composer's placement.
    var inlineObjects: [InlineObject] = []

    /// The inline object capsule under `point`, or nil.
    func inlineObjectHit(at point: CGPoint) -> InlineObject? {
        inlineObjects.last { $0.rect.contains(point) }
    }
    /// Every closed fold capsule this frame drew at rest, in view points. A capsule in motion is left out, because hover ends with the slide.
    package var foldCapsules: [CGRect] = []
    package var mingaCursors: [MingaCursor] = []

    package init(
        cellSize: CGSize,
        caret: CGRect?,
        ribbonMarks: [RibbonMark],
        foldSummaries: [FoldSummary] = [],
        inlineObjects: [InlineObject] = [],
        foldCapsules: [CGRect] = [],
        mingaCursors: [MingaCursor] = []
    ) {
        self.cellSize = cellSize
        self.caret = caret
        self.ribbonMarks = ribbonMarks
        self.foldSummaries = foldSummaries
        self.inlineObjects = inlineObjects
        self.foldCapsules = foldCapsules
        self.mingaCursors = mingaCursors
    }

    /// The capsule under `point`, which takes the hover tint and the pointing hand, or nil.
    package func foldCapsuleHit(at point: CGPoint) -> CGRect? {
        foldCapsules.last { $0.contains(point) }
    }

    package func ribbonHit(at point: CGPoint) -> RibbonHit? {
        guard let mark = ribbonMarks.last(where: { $0.rect.contains(point) }) else { return nil }
        guard let head = mark.head else { return .mark }
        return .head(.reviewRibbonAct(
            windowID: head.windowID, gutterRevision: head.gutterRevision, kind: head.kind,
            unit: head.unit, sourceLine: head.sourceLine, byteColumn: head.byteColumn,
            screenRow: UInt16(clamping: Int(point.y / cellSize.height)),
            screenColumn: UInt16(clamping: Int(point.x / cellSize.width))
        ))
    }

    func ribbonHeadLabel(at point: CGPoint) -> String? {
        guard let mark = ribbonMarks.last(where: { $0.rect.contains(point) }),
              let head = mark.head,
              let ownerLabel = head.ownerLabel, !ownerLabel.isEmpty else {
            return nil
        }
        return "\(ownerLabel) · Keep, Reject, Show Diff, Open"
    }
}

package extension PromptProportionalMetrics {
    private struct CacheKey: Hashable {
        let fontName: String
        let fontSize: Int
    }

    private struct CachedTable {
        let fallbackNarrowDpt: UInt16
        let fallbackWideDpt: UInt16
        let asciiAdvances: [UInt16]
    }

    @MainActor private static var tableCache: [CacheKey: CachedTable] = [:]
    @MainActor private static let defaultFont: CTFont = NSFont.systemFont(ofSize: ConversationMetrics.proseFontSize, weight: .regular) as CTFont
    @MainActor private static var lastDefaultMetrics: PromptProportionalMetrics?

    /// Measures exact decipoint advances for printable ASCII plus narrow/wide fallbacks using the composer font.
    @MainActor static func measure(rectWidth: CGFloat, font: CTFont? = nil) -> PromptProportionalMetrics? {
        guard rectWidth.isFinite, rectWidth >= 2 else { return nil }
        // Leave a 2 pt safety margin so subpixel rounding never clips the last glyph or caret.
        let widthDpt = UInt16(clamping: max(1, Int(floor(max(rectWidth - 2.0, 1.0) * 10.0))))
        if font == nil, let cached = lastDefaultMetrics, cached.widthDpt == widthDpt {
            return cached
        }
        let resolvedFont = font ?? defaultFont
        let key = CacheKey(
            fontName: CTFontCopyPostScriptName(resolvedFont) as String,
            fontSize: Int((CTFontGetSize(resolvedFont) * 100.0).rounded())
        )
        let table: CachedTable
        if let cached = tableCache[key] {
            table = cached
        } else {
            func measureDpt(_ text: String) -> UInt16 {
                let attributed = NSAttributedString(string: text, attributes: [
                    .font: resolvedFont,
                    .ligature: 0
                ])
                let line = CTLineCreateWithAttributedString(attributed)
                let advance = CTLineGetTypographicBounds(line, nil, nil, nil)
                return UInt16(clamping: max(1, Int(ceil(max(advance, 0) * 10.0))))
            }
            var asciiAdvances: [UInt16] = []
            asciiAdvances.reserveCapacity(Self.asciiCount)
            var fallbackNarrow: UInt16 = 1
            for code in Self.asciiStart..<(Self.asciiStart + UInt8(Self.asciiCount)) {
                let width = measureDpt(String(UnicodeScalar(code)))
                asciiAdvances.append(width)
                fallbackNarrow = max(fallbackNarrow, width)
            }
            let fallbackWide = max(fallbackNarrow, max(measureDpt("漢"), measureDpt("😀")))
            let built = CachedTable(
                fallbackNarrowDpt: fallbackNarrow,
                fallbackWideDpt: fallbackWide,
                asciiAdvances: asciiAdvances
            )
            tableCache[key] = built
            table = built
        }
        let metrics = PromptProportionalMetrics(
            widthDpt: widthDpt,
            fallbackNarrowDpt: table.fallbackNarrowDpt,
            fallbackWideDpt: table.fallbackWideDpt,
            asciiAdvances: table.asciiAdvances
        )
        guard metrics.isValid else { return nil }
        if font == nil {
            lastDefaultMetrics = metrics
        }
        return metrics
    }
}

/// Discardable app-layer allocation in the continuously mounted editor's coordinates.
package struct AgentPromptPlacement: Equatable, Sendable {
    package let rect: CGRect
    package let maximumHeight: CGFloat

    package init(rect: CGRect, maximumHeight: CGFloat) {
        self.rect = rect
        self.maximumHeight = maximumHeight
    }

    package func fit(cellWidth: CGFloat, rowPitch: CGFloat, generation: UInt64, proportional: PromptProportionalMetrics? = nil) -> OutboundAction? {
        guard cellWidth > 0, rowPitch > 0, rect.width.isFinite, maximumHeight.isFinite,
              rect.width >= cellWidth, maximumHeight >= rowPitch else { return nil }
        return .agentPromptFit(
            windowID: 65534, generation: generation,
            columns: UInt16(clamping: Int(floor(rect.width / cellWidth))),
            maxRows: UInt16(clamping: Int(floor(maximumHeight / rowPitch))),
            proportional: proportional
        )
    }
}

/// One translation and clip captured for every draw pass and every geometry consumer.
package struct AgentPromptPresentationTransform: Equatable, Sendable {
    package let offset: CGPoint
    package let clip: CGRect

    package init(placement: AgentPromptPlacement, surface: PresentedWindowSurface, cellWidth: CGFloat, rowPitch: CGFloat) {
        offset = CGPoint(
            x: placement.rect.minX - CGFloat(surface.paneGeometry.textRect.col) * cellWidth,
            y: placement.rect.minY - CGFloat(surface.paneGeometry.textRect.row) * rowPitch
        )
        clip = placement.rect
    }
    /// The aperture expressed in committed source coordinates, before the GPU translation.
    /// A committed source origin can lie beyond a resized drawable while its
    /// frame is retained. Clip in source space before translating into the slot.
    var sourceClip: CGRect {
        clip.offsetBy(dx: -offset.x, dy: -offset.y)
    }

    func rect(_ source: CGRect) -> CGRect {
        source.offsetBy(dx: offset.x, dy: offset.y).intersection(clip)
    }
}

/// Immutable gutter state owned by one committed editor surface.
package enum GutterPresentation: Sendable {
    case none
    case present(CommittedGutter)

    package var gutter: CommittedGutter? {
        switch self {
        case .none: nil
        case .present(let gutter): gutter
        }
    }

    package var isActive: Bool {
        switch self {
        case .none: false
        case .present(let gutter): gutter.isActive
        }
    }
}

/// Focused editor render metadata that no single window surface owns, read from the core's editor chrome when a frame publishes.
package struct EditorSnapshotMetadata: Sendable {
    /// Editor-global cursor shape from `set_cursor_shape` (0x05).
    package var cursorShape: CursorShape = .block
    /// Active window gutter column count (line-number + sign columns) used for
    /// gutter chrome padding and viewport-width derivation.
    package var gutterCol: UInt16 = 0
    /// Split separator geometry from `gui_split_separators` (0x84).
    package var splitBorderColor: UInt32 = 0
    package var verticalSeparators: [Wire.VerticalSeparator] = []
    package var horizontalSeparators: [Wire.HorizontalSeparator] = []
    /// Core-scoped identity and semantic revision for the exact active editor target in this frame.
    package var presentationTarget: PresentationTarget?
    /// Each window's text presentation id, kept by the core until the window's next one.
    package var textPresentations: [UInt16: UInt64] = [:]

    package init() {}

    package static let empty = EditorSnapshotMetadata()
}

/// One complete editor pane surface captured at transaction publication.
package struct PresentedWindowSurface: Sendable {
    package let review: Wire.TaskReviewDocument?
    package let content: CommittedWindow
    package let gutter: GutterPresentation
    package let paneGeometry: GUIPaneGeometry
    package let indentGuides: IndentGuideData?
    /// The authorship strands the shared Rust core committed for this pane, borrowed from the chrome snapshot of the frame that published it. Swift no longer decodes them.
    package let authorship: MingaAuthorship?

    /// The window's resident semantics, as the core holds them.
    package var residentSemantics: CommittedSemantics? { content.semantics }

    /// Whether this pane draws gutter chrome (line numbers, signs or entries); when any pane does, the renderer pads every pane's text by the gutter margins.
    package var hasGutterChrome: Bool {
        let gutter = renderGutter
        return gutter.lineNumberWidth > 0 || gutter.signColWidth > 0 || gutter.hasEntries
    }

    package init(content: CommittedWindow, review: Wire.TaskReviewDocument? = nil, gutter: GutterPresentation, paneGeometry: GUIPaneGeometry, indentGuides: IndentGuideData?, authorship: MingaAuthorship? = nil) {
        self.content = content; self.review = review; self.gutter = gutter; self.paneGeometry = paneGeometry; self.indentGuides = indentGuides; self.authorship = authorship
    }

    /// The surface of `window` with the gutter and indent guides `chrome` (the window in the frame's core snapshot) holds, or nil when the core holds no pane geometry for the window, so it has no place to draw. A window with no gutter draws as no gutter.
    nonisolated package init?(window: CommittedWindow, chrome projection: MingaWindowProjection, previous: PresentedWindowSurface?) {
        guard let paneGeometry = window.paneGeometry else { return nil }
        let gutter = CommittedGutter(projection: projection, previous: previous?.gutter.gutter)
        self.init(
            content: window,
            gutter: gutter.map { .present($0) } ?? .none,
            paneGeometry: paneGeometry,
            indentGuides: projection.indentGuides.map {
                IndentGuideData(windowId: window.windowId, tabWidth: $0.tabWidth, activeGuideCol: $0.activeGuideCol,
                                guideCols: $0.guideCols, lineIndentLevels: $0.indentLevels ?? [])
            }
        )
    }

    /// This surface with what `chrome` holds for its window: the authorship strands, and `review` when the core's open task review is for this window. A pane with no gutter draws no strands.
    package func withChrome(_ chrome: MingaChromeSnapshot?, review: Wire.TaskReviewDocument?) -> PresentedWindowSurface {
        let authorship = gutter.gutter == nil ? nil : chrome?.authorship(windowID: windowId)
        return PresentedWindowSurface(
            content: content, review: review?.windowID == windowId ? review : nil, gutter: gutter,
            paneGeometry: paneGeometry, indentGuides: indentGuides, authorship: authorship
        )
    }

    package var windowId: UInt16 { content.windowId }

    /// The gutter the renderer draws: the committed one, or a zero-width gutter over the pane's content area.
    package var renderGutter: CommittedGutter {
        switch gutter {
        case .present(let gutter): gutter
        case .none: CommittedGutter(placeholderFor: content, geometry: paneGeometry)
        }
    }

    /// Visible ranks of the committed viewport's rows. Read them with `content.presentedRows(visibleRanks:)`, which skips the rows closed folds hide.
    package var visibleRanks: Range<Int> {
        let start = content.presentationRowOrigin
        let end = start + Int(paneGeometry.viewport.rows)
        return start..<max(min(end, content.presentationRowCount), start)
    }

    /// Resolves a gutter entry at a row-store index, including rows outside the committed viewport.
    package func gutterEntry(atRowIndex rowIndex: Int) -> Wire.GutterEntry? {
        gutter.gutter?.entry(atStoreIndex: rowIndex)
    }

    var cursorLineOffset: Int {
        Int(content.cursorRow) * Int(paneGeometry.viewport.cols) + Int(content.cursorCol)
    }
}

/// The editor panes one committed frame draws: every window surface with its gutter, guides and authorship, the active window and the editor metadata no window owns. They are read from the core's editor snapshot by nonisolated code, so the reader thread prepares them (#5804) and the main thread joins them to its frame state and theme (`CommittedEditorSnapshot.init(panes:frameState:themeColors:)`).
package struct CommittedEditorPanes: Sendable {
    package let generation: UInt32
    package let frameSeq: UInt32
    package let surfaces: [PresentedWindowSurface]
    package let activeWindowId: UInt16?
    /// Editor render metadata that no single window surface owns.
    package let metadata: EditorSnapshotMetadata
    /// The frame state colours the core's editor chrome committed with these panes; nil for panes a later frame republished, which keep the frame state's.
    package let chromeColors: ChromeColors?

    /// The gutter separator colour the frame committed (0 draws none), and the scroll indicator colour when it sent one.
    package struct ChromeColors: Sendable, Equatable {
        package let gutterSeparator: UInt32
        package let scrollIndicator: UInt32?
    }

    package init(
        generation: UInt32, frameSeq: UInt32, surfaces: [PresentedWindowSurface], activeWindowId: UInt16?,
        metadata: EditorSnapshotMetadata, chromeColors: ChromeColors?
    ) {
        self.generation = generation
        self.frameSeq = frameSeq
        self.surfaces = surfaces
        self.activeWindowId = activeWindowId
        self.metadata = metadata
        self.chromeColors = chromeColors
    }

    /// These panes with what the core chrome their frame committed holds for them: the gutter authorship, and the open task review (`review`, built from that chrome) on the pane of its window. A review whose window these panes do not hold matches no pane.
    package func withChrome(_ chrome: MingaChromeSnapshot?, review: Wire.TaskReviewDocument?) -> CommittedEditorPanes {
        CommittedEditorPanes(
            generation: generation, frameSeq: frameSeq, surfaces: surfaces.map { $0.withChrome(chrome, review: review) },
            activeWindowId: activeWindowId, metadata: metadata, chromeColors: chromeColors
        )
    }

    /// These panes published again by a later frame that changed none of them (only the core chrome they join, such as the task review), with that frame's identity. They keep no presentation target, which belongs to the frame that sent it, and no chrome colours, so the frame state keeps its own.
    package func republished(generation: UInt32, frameSeq: UInt32) -> CommittedEditorPanes {
        var metadata = metadata
        metadata.presentationTarget = nil
        return CommittedEditorPanes(
            generation: generation, frameSeq: frameSeq, surfaces: surfaces, activeWindowId: activeWindowId,
            metadata: metadata, chromeColors: nil
        )
    }

    /// The editor the core committed in `editor`, read through `MingaWindowProjection`.
    ///
    /// A window whose content the frame did not change (`contentChangedWindowIds`, nil for every window) keeps its committed surface from `prior`, so its identity, and the overlays already converted for it, carry over; when only its gutter, indent guides or text presentation changed (`chromeChangedWindowIds`), those are read again from `editor`. Every other window is read from `editor`. A window the core holds no pane geometry for has no place to draw and is left out. The active window is the one whose gutter is active; the gutter column is that gutter's width, or else the gutter separator's column.
    nonisolated package static func make(
        generation: UInt32,
        frameSeq: UInt32,
        editor: MingaEditorSnapshot,
        reusing prior: [PresentedWindowSurface]? = nil,
        contentChangedWindowIds: Set<UInt16>? = nil,
        chromeChangedWindowIds: Set<UInt16> = [],
        fullRefreshWindowIds: Set<UInt16> = [],
        rowsChangedWindowIds: Set<UInt16>? = nil,
        stateChangedWindowIds: Set<UInt16>? = nil
    ) -> CommittedEditorPanes {
        let chrome = editor.editorChrome
        var surfaces: [PresentedWindowSurface] = []
        let windowIDs = editor.windowIDs.sorted()
        surfaces.reserveCapacity(windowIDs.count)
        for windowID in windowIDs {
            let previous = prior?.first { $0.windowId == windowID }
            if let previous, let contentChangedWindowIds, !contentChangedWindowIds.contains(windowID) {
                if chromeChangedWindowIds.contains(windowID), let projection = MingaWindowProjection(snapshot: editor, windowID: windowID),
                   let surface = PresentedWindowSurface(window: previous.content, chrome: projection, previous: previous) {
                    surfaces.append(surface)
                } else {
                    surfaces.append(previous)
                }
                continue
            }
            guard let projection = MingaWindowProjection(snapshot: editor, windowID: windowID) else { continue }
            // Rows keep their identity only when the frame is known to have left them, in the same content epoch.
            let keptRows = rowsChangedWindowIds.map { !$0.contains(windowID) } == true && contentChangedWindowIds != nil
                && previous?.content.contentEpoch == projection.contentEpoch
            // A frame that changed only the window's resident semantics leaves its rows, overlays and viewport, so it keeps the render identity too.
            let keptState = keptRows && stateChangedWindowIds.map { !$0.contains(windowID) } == true
            let window = CommittedWindow(
                projection: projection, fullRefresh: fullRefreshWindowIds.contains(windowID),
                rowsIdentity: keptRows ? previous?.content.rowsIdentity : nil,
                renderIdentity: keptState ? previous?.content.renderIdentity : nil
            )
            guard let surface = PresentedWindowSurface(window: window, chrome: projection, previous: previous) else { continue }
            surfaces.append(surface)
        }

        let active = surfaces.first { $0.gutter.isActive }
        var metadata = EditorSnapshotMetadata()
        metadata.cursorShape = chrome.cursorShape.flatMap(CursorShape.init(rawValue:)) ?? .block
        if let gutter = active?.gutter.gutter {
            metadata.gutterCol = UInt16(gutter.lineNumberWidth) + UInt16(gutter.signColWidth)
        } else {
            metadata.gutterCol = chrome.gutterSeparator?.col ?? 0
        }
        if let separators = chrome.splitSeparators {
            metadata.splitBorderColor = separators.rgb
            metadata.verticalSeparators = separators.verticals.map { Wire.VerticalSeparator(col: $0.col, startRow: $0.startRow, endRow: $0.endRow) }
            metadata.horizontalSeparators = separators.horizontals.map { Wire.HorizontalSeparator(row: $0.row, col: $0.col, width: $0.width) }
        }
        metadata.presentationTarget = chrome.presentationTarget.map {
            PresentationTarget(token: $0.token, windowID: $0.windowID, applicationRevision: $0.revision, focusRequired: $0.focusRequired)
        }
        for surface in surfaces {
            if let id = editor.paneChrome(windowID: surface.windowId)?.presentationID { metadata.textPresentations[surface.windowId] = id }
        }

        return CommittedEditorPanes(
            generation: generation, frameSeq: frameSeq, surfaces: surfaces, activeWindowId: active?.windowId,
            metadata: metadata,
            chromeColors: ChromeColors(gutterSeparator: chrome.gutterSeparator?.rgb ?? 0, scrollIndicator: chrome.gutterSeparator?.rgb)
        )
    }
}

/// Complete semantic editor presentation captured once by Metal and input geometry consumers.
package struct CommittedEditorSnapshot {
    package let generation: UInt32
    package let frameSeq: UInt32
    package let frameState: FrameState
    package let themeColors: ThemeColors?
    package let surfaces: [PresentedWindowSurface]
    package let activeWindowId: UInt16?
    /// Editor render metadata that no single window surface owns.
    package let metadata: EditorSnapshotMetadata

    package init(
        generation: UInt32,
        frameSeq: UInt32,
        frameState: FrameState,
        themeColors: ThemeColors?,
        surfaces: [PresentedWindowSurface],
        activeWindowId: UInt16?,
        metadata: EditorSnapshotMetadata
    ) {
        self.generation = generation
        self.frameSeq = frameSeq
        self.frameState = frameState
        self.themeColors = themeColors
        self.surfaces = surfaces
        self.activeWindowId = activeWindowId
        self.metadata = metadata
    }

    /// `panes` drawn with `frameState`, and the colours the panes' frame committed, and `themeColors`. This only assigns, so the main thread joins panes the reader thread prepared.
    package init(panes: CommittedEditorPanes, frameState: FrameState, themeColors: ThemeColors?) {
        var state = frameState
        // A keyframe clears the gutter separator in the core, so it draws none, and the scroll indicator takes its default colour, until a frame sends one.
        if let colors = panes.chromeColors {
            state.gutterSeparatorColor = colors.gutterSeparator
            if let rgb = colors.scrollIndicator { state.scrollIndicatorColor = rgb }
        }
        self.init(
            generation: panes.generation, frameSeq: panes.frameSeq, frameState: state, themeColors: themeColors,
            surfaces: panes.surfaces, activeWindowId: panes.activeWindowId, metadata: panes.metadata
        )
    }

    /// The panes this snapshot draws, without its frame state and theme.
    package var panes: CommittedEditorPanes {
        CommittedEditorPanes(
            generation: generation, frameSeq: frameSeq, surfaces: surfaces, activeWindowId: activeWindowId,
            metadata: metadata, chromeColors: nil
        )
    }

    /// This snapshot with the window background the core committed alongside it.
    func withDefaultBackground(_ rgb: UInt32) -> CommittedEditorSnapshot {
        var state = frameState
        state.defaultBg = rgb
        return CommittedEditorSnapshot(
            generation: generation, frameSeq: frameSeq, frameState: state, themeColors: themeColors,
            surfaces: surfaces, activeWindowId: activeWindowId, metadata: metadata
        )
    }

    /// This snapshot with what the core chrome its frame committed holds for its panes: the gutter authorship, and the open task review (`review`, built from that chrome) on the pane of its window. A review whose window this snapshot does not hold matches no pane.
    package func withChrome(_ chrome: MingaChromeSnapshot?, review: Wire.TaskReviewDocument?) -> CommittedEditorSnapshot {
        CommittedEditorSnapshot(
            generation: generation, frameSeq: frameSeq, frameState: frameState, themeColors: themeColors,
            surfaces: surfaces.map { $0.withChrome(chrome, review: review) }, activeWindowId: activeWindowId, metadata: metadata
        )
    }

    /// Active gutter column count. Derived from the active window's committed
    /// gutter, matching the value AC6 removed from mutable `FrameState`.
    package var gutterCol: UInt16 { metadata.gutterCol }

    /// Whether the renderer draws the gutter margins (`CoreTextMetalRenderer.gutterPixelPaddingPt`) beside every pane's text in this frame.
    /// Review panes measure their own fit and are left out, as the renderer leaves them out. The frontend reports a text inset only while this holds (#5436).
    package var drawsGutterMargins: Bool {
        gutterCol > 0 || surfaces.contains { $0.review == nil && $0.hasGutterChrome }
    }

    package var activeSurface: PresentedWindowSurface? {
        if let activeWindowId, let surface = surface(for: activeWindowId) { return surface }
        if let active = surfaces.first(where: { $0.gutter.isActive }) { return active }
        if let focusedFileSurface { return focusedFileSurface }
        let cursorVisibleSurfaces = surfaces.filter(\.content.cursorVisible)
        if cursorVisibleSurfaces.count == 1 { return cursorVisibleSurfaces[0] }
        return surfaces.first
    }

    private var focusedFileSurface: PresentedWindowSurface? {
        surfaces.first { $0.content.fileIdentity?.isFocused == true }
    }

    var focusedFileIdentity: GUIFileIdentity? { focusedFileSurface?.content.fileIdentity }

    package var windowContents: [UInt16: CommittedWindow] {
        Dictionary(uniqueKeysWithValues: surfaces.map { ($0.windowId, $0.content) })
    }

    package var windowGutters: [UInt16: CommittedGutter] {
        Dictionary(uniqueKeysWithValues: surfaces.compactMap { surface in
            surface.gutter.gutter.map { (surface.windowId, $0) }
        })
    }

    package var windowIndentGuides: [UInt16: IndentGuideData] {
        Dictionary(uniqueKeysWithValues: surfaces.compactMap { surface in
            surface.indentGuides.map { (surface.windowId, $0) }
        })
    }

    package var windowIds: Set<UInt16> { Set(surfaces.map(\.windowId)) }

    package func content(for windowId: UInt16) -> CommittedWindow? {
        surfaces.first { $0.windowId == windowId }?.content
    }

    package func surface(for windowId: UInt16) -> PresentedWindowSurface? {
        surfaces.first { $0.windowId == windowId }
    }

    /// The editor the core committed in `editor`, drawn with `frameState` and `themeColors` (`CommittedEditorPanes.make`).
    nonisolated package static func make(
        generation: UInt32,
        frameSeq: UInt32,
        frameState: FrameState,
        themeColors: ThemeColors?,
        editor: MingaEditorSnapshot,
        reusing prior: CommittedEditorSnapshot? = nil,
        contentChangedWindowIds: Set<UInt16>? = nil,
        chromeChangedWindowIds: Set<UInt16> = [],
        fullRefreshWindowIds: Set<UInt16> = [],
        rowsChangedWindowIds: Set<UInt16>? = nil,
        stateChangedWindowIds: Set<UInt16>? = nil
    ) -> CommittedEditorSnapshot {
        CommittedEditorSnapshot(
            panes: CommittedEditorPanes.make(
                generation: generation, frameSeq: frameSeq, editor: editor, reusing: prior?.surfaces,
                contentChangedWindowIds: contentChangedWindowIds, chromeChangedWindowIds: chromeChangedWindowIds,
                fullRefreshWindowIds: fullRefreshWindowIds, rowsChangedWindowIds: rowsChangedWindowIds,
                stateChangedWindowIds: stateChangedWindowIds
            ),
            frameState: frameState, themeColors: themeColors
        )
    }
}
