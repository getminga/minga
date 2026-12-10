import Foundation
import MingaProtocol
import MingaUI
import CoreText

/// Immutable native geometry captured by a successful Metal presentation.
/// Coordinates are view points after the captured local scroll transform.
@MainActor
package final class PresentedTextLayout {
    package struct Row {
        package let rowIndex: UInt32
        package let rowID: UInt64
        /// The row's place in the committed viewport, or nil for a row of a closing fold, which the committed layout hides.
        package let presentationRow: Int?
        package let composedUTF16Start: Int
        let composedUTF16End: Int
        package let line: CTLine
        package let origin: CGPoint
        package let rect: CGRect

        package init(
            rowIndex: UInt32,
            rowID: UInt64,
            presentationRow: Int?,
            composedUTF16Start: Int,
            composedUTF16End: Int,
            line: CTLine,
            origin: CGPoint,
            rect: CGRect
        ) {
            self.rowIndex = rowIndex
            self.rowID = rowID
            self.presentationRow = presentationRow
            self.composedUTF16Start = composedUTF16Start
            self.composedUTF16End = composedUTF16End
            self.line = line
            self.origin = origin
            self.rect = rect
        }

        package func x(at utf16: UInt32) -> CGFloat {
            let offset = min(max(Int(utf16) - composedUTF16Start, 0), CTLineGetStringRange(line).length)
            return origin.x + CTLineGetOffsetForStringIndex(line, offset, nil)
        }

        /// Resolves full-row display columns against the shaped, horizontally clipped row.
        package func xRange(columns: Range<Int>, columnMap: GUIDisplayColumnMap, startColumn: Int) -> ClosedRange<CGFloat>? {
            let first = columnMap.utf16Offset(at: columns.lowerBound - startColumn)
            let last = columnMap.utf16Offset(at: columns.upperBound - startColumn)
            guard last > first else { return nil }
            let left = x(at: UInt32(composedUTF16Start + first))
            let right = x(at: UInt32(composedUTF16Start + last))
            guard left != right else { return nil }
            return min(left, right)...max(left, right)
        }

        package func utf16(at x: CGFloat) -> UInt32 {
            let width = CTLineGetTypographicBounds(line, nil, nil, nil)
            let localX = x - origin.x
            let index: Int
            if localX <= 0 {
                index = 0
            } else if localX >= width {
                index = CTLineGetStringRange(line).length
            } else {
                let hit = CTLineGetStringIndexForPosition(line, CGPoint(x: localX, y: 0))
                index = hit == kCFNotFound ? CTLineGetStringRange(line).length : hit
            }
            return UInt32(clamping: min(composedUTF16Start + index, composedUTF16End))
        }
    }

    package struct Pane {
        package let windowID: UInt16
        package let presentationID: UInt64
        package let rect: CGRect
        package let scrollOffset: CGPoint
        package let rows: [Row]
        /// Whether a fold in motion placed these rows, so a row's rect is where this frame drew it rather than its committed place.
        var foldInMotion = false

        package init(
            windowID: UInt16,
            presentationID: UInt64,
            rect: CGRect,
            scrollOffset: CGPoint,
            rows: [Row],
            foldInMotion: Bool = false
        ) {
            self.windowID = windowID
            self.presentationID = presentationID
            self.rect = rect
            self.scrollOffset = scrollOffset
            self.rows = rows
            self.foldInMotion = foldInMotion
        }

        /// The row whose rect holds `y`, or nil where no row was drawn.
        func row(atY y: CGFloat) -> Row? {
            rows.first { y >= $0.rect.minY && y < $0.rect.maxY }
        }
    }

    package struct Hit {
        package let target: EditorTextTarget
        package let scrollX: Int8
        package let scrollY: Int8
    }

    package let panes: [Pane]
    package let promptTransform: AgentPromptPresentationTransform?
    let renderedWindowIDs: Set<UInt16>

    package init(panes: [Pane], promptTransform: AgentPromptPresentationTransform? = nil, renderedWindowIDs: Set<UInt16>? = nil) {
        self.promptTransform = promptTransform
        self.renderedWindowIDs = renderedWindowIDs ?? Set(panes.map(\.windowID))
        guard let transform = promptTransform else {
            self.panes = panes
            return
        }
        self.panes = panes.compactMap { pane in
            guard pane.windowID == 65534 else { return pane }
            let rect = transform.rect(pane.rect)
            guard !rect.isNull, !rect.isEmpty else { return nil }
            return Pane(
                windowID: pane.windowID, presentationID: pane.presentationID,
                rect: rect, scrollOffset: pane.scrollOffset,
                rows: pane.rows.compactMap { row in
                    let rect = transform.rect(row.rect)
                    guard !rect.isNull, !rect.isEmpty else { return nil }
                    return Row(
                        rowIndex: row.rowIndex, rowID: row.rowID,
                        presentationRow: row.presentationRow,
                        composedUTF16Start: row.composedUTF16Start, composedUTF16End: row.composedUTF16End,
                        line: row.line,
                        origin: CGPoint(x: row.origin.x + transform.offset.x, y: row.origin.y + transform.offset.y),
                        rect: rect
                    )
                },
                foldInMotion: pane.foldInMotion
            )
        }
    }

    package func hit(at point: CGPoint, capturedWindowID: UInt16? = nil, snapToRow: Bool = true) -> Hit? {
        let pane: Pane?
        if let capturedWindowID {
            pane = panes.first { $0.windowID == capturedWindowID }
        } else {
            pane = panes.first { $0.rect.contains(point) }
        }
        guard let pane, !pane.rows.isEmpty else { return nil }
        let x = min(max(point.x, pane.rect.minX), pane.rect.maxX.nextDown)
        let y = min(max(point.y, pane.rect.minY), pane.rect.maxY.nextDown)
        guard let row = pane.row(atY: y) ?? (snapToRow ? (y < pane.rows[0].rect.minY ? pane.rows[0] : pane.rows[pane.rows.count - 1]) : nil) else {
            return nil
        }
        return Hit(
            target: EditorTextTarget(windowID: pane.windowID, presentationID: pane.presentationID, rowIndex: row.rowIndex, rowID: row.rowID, utf16Offset: row.utf16(at: x)),
            scrollX: point.x < pane.rect.minX ? -1 : (point.x >= pane.rect.maxX ? 1 : 0),
            scrollY: point.y < pane.rect.minY ? -1 : (point.y >= pane.rect.maxY ? 1 : 0)
        )
    }

    /// The target at the start of the row this frame drew at `y` in window `windowID`, or nil where it drew no row there.
    func rowStartTarget(windowID: UInt16, atY y: CGFloat) -> EditorTextTarget? {
        guard let pane = panes.first(where: { $0.windowID == windowID }), let row = pane.row(atY: y) else { return nil }
        return EditorTextTarget(
            windowID: pane.windowID, presentationID: pane.presentationID, rowIndex: row.rowIndex, rowID: row.rowID,
            utf16Offset: UInt32(clamping: row.composedUTF16Start)
        )
    }

    /// A 2 pt caret, a row tall, at a text position this frame drew, in view points; nil when the row is not drawn.
    func caretRect(for target: EditorTextTarget) -> CGRect? {
        guard let pane = panes.first(where: { $0.windowID == target.windowID }),
              let row = pane.rows.first(where: { $0.rowID == target.rowID }) else { return nil }
        return CGRect(x: row.x(at: target.utf16Offset) - 1, y: row.rect.minY, width: 2, height: row.rect.height)
    }

    package func cursor(windowID: UInt16, row: UInt16, utf16: UInt32) -> CGPoint? {
        guard let pane = panes.first(where: { $0.windowID == windowID }),
              let row = pane.rows.first(where: { $0.presentationRow == Int(row) }) else { return nil }
        // The cursor pass applies the captured scroll offset after cursor animation.
        return CGPoint(x: row.x(at: utf16) + pane.scrollOffset.x, y: row.rect.minY + pane.scrollOffset.y)
    }
}
