import MingaUI
import Dispatch
import Metal
import QuartzCore
import AppKit
import os.log
import os.signpost
import MingaProtocol
import MingaRustCore

/// Selection ranges indexed by presentation row once per prepared surface and frame.
package struct AccessibilitySelectionOverlay {
    /// Shares the decoded array when its ranges already follow presentation-row order.
    private let ranges: [GUIAccessibilityRange]
    /// Characterwise rows above this row extend to the right clip edge to show the selected newline.
    private let newlineEndRow: Int?
    private let color: SIMD3<Float>

    /// Linewise selection ranges are painted by the cell-geometry pass, not this overlay.
    /// A nil selection still paints its ranges.
    package init(ranges: [GUIAccessibilityRange], selection: GUISelectionOverlay?, color: SIMD3<Float>) {
        if selection?.type == .line {
            self.ranges = []
        } else if zip(ranges, ranges.dropFirst()).allSatisfy({ $0.row <= $1.row }) {
            self.ranges = ranges
        } else {
            self.ranges = ranges.enumerated()
                .sorted { ($0.element.row, $0.offset) < ($1.element.row, $1.offset) }
                .map(\.element)
        }
        newlineEndRow = selection.flatMap { $0.type == .char ? Int($0.endRow) : nil }
        self.color = color
    }

    /// Appends one quad per range on `textRow`, in input order, clipped to the content rect.
    package func appendQuads(
        for textRow: PresentedTextLayout.Row,
        y: Float, height: Float, scale: Float,
        clipLeft: Float, clipRight: Float, clipTop: Float, clipBottom: Float,
        to quads: inout [QuadGPU]
    ) {
        // A closing fold's row has no committed place, so no committed range lies on it.
        guard let row = textRow.presentationRow else { return }
        var index = firstIndex(atOrAfter: row)
        guard index < ranges.count, Int(ranges[index].row) == row,
              let clipped = CoreTextMetalRenderer.clipVerticalQuad(y: y, height: height, top: clipTop, bottom: clipBottom) else { return }
        let includesNewline = newlineEndRow.map { row < $0 } ?? false
        while index < ranges.count, Int(ranges[index].row) == row {
            let range = ranges[index]
            index += 1
            let x = max(Float(textRow.x(at: range.startUTF16)) * scale, clipLeft)
            let right = includesNewline ? clipRight : min(Float(textRow.x(at: range.endUTF16)) * scale, clipRight)
            guard right > x else { continue }
            var quad = QuadGPU()
            quad.position = SIMD2<Float>(x, clipped.y)
            quad.size = SIMD2<Float>(right - x, clipped.height)
            quad.color = color
            quad.alpha = 1
            quads.append(quad)
        }
    }

    private func firstIndex(atOrAfter row: Int) -> Int {
        var low = 0
        var high = ranges.count
        while low < high {
            let mid = (low + high) / 2
            if Int(ranges[mid].row) < row {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low
    }
}

extension CoreTextMetalRenderer {
    package struct SelectionSlice {
        package let type: GUISelectionType
        package let startRow: Int
        package let endRow: Int
        /// `nil` is a character selection continuing from outside the visible rows.
        package let startCol: UInt16?
        package let endCol: UInt16?

        package nonisolated init(type: GUISelectionType, startRow: Int, endRow: Int, startCol: UInt16?, endCol: UInt16?) {
            self.type = type
            self.startRow = startRow
            self.endRow = endRow
            self.startCol = startCol
            self.endCol = endCol
        }

        package nonisolated init(_ selection: GUISelectionOverlay) {
            self.init(type: selection.type, startRow: Int(selection.startRow), endRow: Int(selection.endRow),
                      startCol: selection.startCol, endCol: selection.endCol)
        }
    }

    /// Projects a resident selection, whose rows are store indices, onto the `visibleRows` rows from visible rank `visibleStart`.
    ///
    /// An end on a row a closed fold hides moves to the nearest row that shows inside the selection, and a character selection then continues across that row's edge. A selection that covers only hidden rows shows nothing.
    package nonisolated static func projectedSelection(
        _ selection: GUIResidentSelection?, hiddenRows: MingaHiddenRows, visibleStart: Int, visibleRows: Int
    ) -> SelectionSlice? {
        guard let selection, visibleRows > 0 else { return nil }
        let startIndex = Int(selection.startRow)
        let endIndex = Int(selection.endRow)
        let startHidden = hiddenRows.isHidden(storeIndex: startIndex)
        let endHidden = hiddenRows.isHidden(storeIndex: endIndex)
        guard let start = hiddenRows.visibleRank(ofStoreIndex: hiddenRows.firstVisibleStoreIndex(atOrAfter: startIndex)),
              let end = hiddenRows.visibleRank(ofStoreIndex: hiddenRows.lastVisibleStoreIndex(atOrBefore: endIndex)),
              start <= end else { return nil }
        let visibleEnd = visibleStart + visibleRows - 1
        guard start <= visibleEnd, end >= visibleStart else { return nil }
        return SelectionSlice(
            type: selection.type,
            startRow: max(start, visibleStart) - visibleStart,
            endRow: min(end, visibleEnd) - visibleStart,
            startCol: selection.type == .char && (start < visibleStart || startHidden) ? nil : selection.startCol,
            endCol: selection.type == .char && (end > visibleEnd || endHidden) ? nil : selection.endCol
        )
    }

    func appendSelectionQuads(
        selection: SelectionSlice,
        rowOffset: Float, colOffset: Float,
        scrollLeft: Int,
        visibleRows: Int,
        cellW: Float, cellH: Float, scale: Float,
        clipRight: Float,
        clipLeft: Float,
        clipTop: Float,
        clipBottom: Float,
        motion: FoldMotionFrame? = nil,
        quads: inout [QuadGPU]
    ) {
        guard visibleRows > 0, clipRight > clipLeft else { return }
        let startRow = max(selection.startRow, 0)
        let endRow = min(selection.endRow, visibleRows - 1)
        guard startRow <= endRow else { return }

        let selColor = currentThemeColors?.selectionBgSIMD ?? Self.systemSelectionColor
        let lineHeightPx = cellH * scale
        let colWidthPx = cellW * scale

        // Translate finite column endpoints into the presented space before clipping. A
        // continuing character selection (or a line selection) reaches the actual pane edge.
        for row in startRow...endRow {
            let startCol = selection.type == .block || (selection.type == .char && row == selection.startRow)
                ? selection.startCol : nil
            let endCol = selection.type == .block || (selection.type == .char && row == selection.endRow)
                ? selection.endCol : nil
            let rawX = startCol.map { colOffset + Float(Int($0) - scrollLeft) * colWidthPx } ?? clipLeft
            let rawRight = endCol.map { colOffset + Float(Int($0) - scrollLeft) * colWidthPx } ?? clipRight
            let x = max(rawX, clipLeft)
            let right = min(rawRight, clipRight)
            let y = Self.viewportLocalRowY(localRow: row, origin: rowOffset, cellHeight: cellH, scale: scale, motion: motion)
            let bottom = motion?.clipBottomPx(row: row, originPx: rowOffset, pitchPx: lineHeightPx, paneBottom: clipBottom) ?? clipBottom
            guard right > x, let clipped = Self.clipVerticalQuad(y: y, height: lineHeightPx, top: clipTop, bottom: bottom) else { continue }

            var quad = QuadGPU()
            quad.position = SIMD2<Float>(x, clipped.y)
            quad.size = SIMD2<Float>(right - x, clipped.height)
            quad.color = selColor
            quad.alpha = 1.0
            quads.append(quad)
        }
    }

    /// Calculate the display width (in cell columns) of a string,
    /// accounting for wide characters (CJK, emoji, etc.).
    nonisolated static func displayWidth(_ text: String) -> Int {
        var width = 0
        for scalar in text.unicodeScalars {
            let v = scalar.value
            // CJK Unified Ideographs and common fullwidth ranges
            if (v >= 0x1100 && v <= 0x115F)    // Hangul Jamo
                || (v >= 0x2E80 && v <= 0x303E)  // CJK Radicals, Kangxi, Ideographic Description, CJK Symbols
                || (v >= 0x3040 && v <= 0x33BF)  // Hiragana, Katakana, Bopomofo, etc.
                || (v >= 0x3400 && v <= 0x4DBF)  // CJK Unified Ideographs Extension A
                || (v >= 0x4E00 && v <= 0xA4CF)  // CJK Unified Ideographs, Yi
                || (v >= 0xAC00 && v <= 0xD7AF)  // Hangul Syllables
                || (v >= 0xF900 && v <= 0xFAFF)  // CJK Compatibility Ideographs
                || (v >= 0xFE30 && v <= 0xFE6F)  // CJK Compatibility Forms
                || (v >= 0xFF01 && v <= 0xFF60)  // Fullwidth Forms
                || (v >= 0xFFE0 && v <= 0xFFE6)  // Fullwidth Signs
                || (v >= 0x20000 && v <= 0x2FA1F) // CJK Extensions B-F, Compatibility Supplement
            {
                width += 2
            } else {
                width += 1
            }
        }
        return width
    }
}
