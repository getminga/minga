@testable import MingaUI
import Testing
import SwiftUI

// MARK: - AnchoredOverlayPlacement

@Suite("AnchoredOverlayPlacement")
@MainActor
struct AnchoredOverlayPlacementTests {
    private let cellHeight: CGFloat = 18
    private let viewportHeight: CGFloat = 300
    private let desiredMaxHeight: CGFloat = 300
    private let gap: CGFloat = 4
    private let bottomInset: CGFloat = 8

    @Test("small popup prefers above when there is room")
    func smallPopupPrefersAbove() {
        let measuredHeight: CGFloat = 80
        let placement = resolve(anchorRow: 10, measuredHeight: measuredHeight)
        let anchorTop = CGFloat(10) * cellHeight

        #expect(placement.showsAbove)
        #expect(placement.offsetY + measuredHeight <= anchorTop)
    }

    @Test("tall popup near upper viewport chooses below without covering anchor row")
    func tallPopupNearUpperViewportChoosesBelow() {
        let anchorRow = 7
        let placement = resolve(anchorRow: anchorRow, measuredHeight: 260)
        let anchorBottom = CGFloat(anchorRow + 1) * cellHeight

        #expect(!placement.showsAbove)
        #expect(placement.offsetY >= anchorBottom + gap)
        #expect(placement.offsetY + placement.maxHeight <= viewportHeight - bottomInset)
    }

    @Test("tall popup near lower viewport chooses above without covering anchor row")
    func tallPopupNearLowerViewportChoosesAbove() {
        let anchorRow = 14
        let placement = resolve(anchorRow: anchorRow, measuredHeight: 260)
        let anchorTop = CGFloat(anchorRow) * cellHeight

        #expect(placement.showsAbove)
        #expect(placement.offsetY + placement.maxHeight <= anchorTop)
    }

    @Test("completion-style popup prefers below when there is room")
    func completionStylePopupPrefersBelow() {
        let placement = AnchoredOverlayPlacement.resolve(anchorRow: 4, cellHeight: cellHeight, measuredHeight: 80, viewportHeight: viewportHeight, desiredMaxHeight: desiredMaxHeight, preferredSide: .below, gap: gap, bottomInset: bottomInset)

        #expect(!placement.showsAbove)
    }

    @Test("horizontal placement includes gutter padding and clamps to viewport")
    func horizontalPlacementIncludesGutterPaddingAndClamps() {
        let unclamped = AnchoredOverlayPlacement.offsetX(anchorCol: 10, cellWidth: 8, measuredWidth: 100, viewportWidth: 300, gutterPad: 24)
        let clamped = AnchoredOverlayPlacement.offsetX(anchorCol: 30, cellWidth: 8, measuredWidth: 100, viewportWidth: 300, gutterPad: 24)

        #expect(unclamped == 104)
        #expect(clamped == 192)
    }

    @Test("pointer hover leaves a different displayed caret row uncovered", arguments: [true, false])
    func pointerHoverProtectsCaret(caretIsAbove: Bool) {
        let caret = CGRect(x: 80, y: caretIsAbove ? 72 : 160, width: 8, height: cellHeight)
        let placement = AnchoredOverlayPlacement.resolve(anchorRow: 6, cellHeight: cellHeight, measuredHeight: 260, viewportHeight: viewportHeight, desiredMaxHeight: desiredMaxHeight, preferredSide: .above, gap: gap, bottomInset: bottomInset, protectedCaret: caret)
        #expect(placement.showsAbove != caretIsAbove)
        if caretIsAbove {
            #expect(placement.offsetY >= 7 * cellHeight + gap)
        } else {
            #expect(placement.offsetY + placement.maxHeight <= 6 * cellHeight - gap)
        }
    }

    @Test("topInset keeps row 0-1 popups clear of the persistent 32 pt Jump Bar")
    func topInsetClearsJumpBar() {
        let topInset: CGFloat = 32
        let below = AnchoredOverlayPlacement.resolve(
            anchorRow: 0, cellHeight: cellHeight, measuredHeight: 80,
            viewportHeight: viewportHeight, desiredMaxHeight: desiredMaxHeight,
            preferredSide: .below, gap: gap, bottomInset: bottomInset, topInset: topInset
        )
        #expect(!below.showsAbove)
        #expect(below.offsetY == topInset + cellHeight + gap)

        let aboveClamped = AnchoredOverlayPlacement.resolve(
            anchorRow: 1, cellHeight: cellHeight, measuredHeight: 80,
            viewportHeight: viewportHeight, desiredMaxHeight: desiredMaxHeight,
            preferredSide: .above, gap: gap, bottomInset: bottomInset, topInset: topInset
        )
        #expect(!aboveClamped.showsAbove)
        #expect(aboveClamped.offsetY >= topInset + 2 * cellHeight + gap)
    }

    private func resolve(anchorRow: Int, measuredHeight: CGFloat) -> AnchoredOverlayPlacement {
        AnchoredOverlayPlacement.resolve(anchorRow: anchorRow, cellHeight: cellHeight, measuredHeight: measuredHeight, viewportHeight: viewportHeight, desiredMaxHeight: desiredMaxHeight, preferredSide: .above, gap: gap, bottomInset: bottomInset)
    }
}

