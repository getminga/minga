/// Tests for extension overlay/panel state routing and layout math.

import Testing
@testable import MingaUI
import SwiftUI
import MingaProtocol

// MARK: - Fixtures

func overlayEntry(
    window: UInt16,
    id: String = "o",
    row: UInt16 = 0,
    col: UInt16 = 0,
    shape: UInt8 = 2,
    content: String = ""
) -> Wire.ExtensionOverlayEntry {
    Wire.ExtensionOverlayEntry(
        extensionName: "ext",
        overlayID: id,
        windowID: window,
        row: row,
        col: col,
        shape: shape,
        colorR: 200,
        colorG: 100,
        colorB: 50,
        opacity: 255,
        content: content
    )
}

func panelEntry(
    id: String = "p",
    title: String = "",
    position: UInt8,
    visible: Bool = true,
    blocks: [Wire.PanelContentBlock] = []
) -> Wire.ExtensionPanelEntry {
    Wire.ExtensionPanelEntry(
        extensionName: "ext",
        panelID: id,
        title: title,
        position: position,
        sizeType: 0,
        sizeValue: 30,
        visible: visible,
        blocks: blocks
    )
}


// MARK: - ExtensionOverlayState

@Suite("ExtensionOverlayState")
@MainActor
struct ExtensionOverlayStateTests {
    @Test("windowIDs returns distinct window ids in first-seen order")
    func distinctWindowIDs() {
        let state = ExtensionOverlayState()
        state.update([
            overlayEntry(window: 2, id: "a"),
            overlayEntry(window: 1, id: "b"),
            overlayEntry(window: 2, id: "c"),
        ])

        #expect(state.windowIDs == [2, 1])
    }

    @Test("entries(forWindow:) filters to the requested window")
    func filtersByWindow() {
        let state = ExtensionOverlayState()
        state.update([
            overlayEntry(window: 1, id: "a"),
            overlayEntry(window: 2, id: "b"),
        ])

        #expect(state.entries(forWindow: 1).map(\.overlayID) == ["a"])
    }
}

// MARK: - PopoverCardCollectionState

@Suite("PopoverCardCollectionState")
@MainActor
struct ExtensionPanelStateTests {
    private func card(id: UInt64, placement: Wire.PopoverPlacement, offer: UInt64 = 1) -> Wire.PopoverCard {
        Wire.PopoverCard(surface: .extensionPanel, cardID: id, offer: offer, placement: placement, title: "Panel \(id)")
    }

    @Test("update drops hidden cards")
    func dropsInvisible() {
        let state = PopoverCardCollectionState(surface: .extensionPanel)
        state.update([
            card(id: 1, placement: .dockRight, offer: 1),
            card(id: 2, placement: .dockRight, offer: 0),
        ])

        #expect(state.cards.map(\.cardID) == [1])
        #expect(state.hasVisibleCards)
    }

    @Test("cards(for:) routes by dockBottom/dockRight/floating")
    func routesByPosition() {
        let state = PopoverCardCollectionState(surface: .extensionPanel)
        state.update([
            card(id: 1, placement: .dockBottom),
            card(id: 2, placement: .dockRight),
            card(id: 3, placement: .floating),
        ])

        #expect(state.cards(for: .dockBottom).map(\.cardID) == [1])
        #expect(state.cards(for: .dockRight).map(\.cardID) == [2])
        #expect(state.cards(for: .floating).map(\.cardID) == [3])
    }

    @Test("no visible cards reported when empty")
    func emptyHasNoPanels() {
        let state = PopoverCardCollectionState(surface: .extensionPanel)
        #expect(!state.hasVisibleCards)
    }
}

// MARK: - Overlay viewport visibility

@Suite("ExtensionOverlayState.isVisible")
@MainActor
struct OverlayVisibilityTests {
    private func entry(col: UInt16, row: UInt16) -> ExtensionOverlayState.OverlayEntry {
        ExtensionOverlayState.OverlayEntry(
            extensionName: "ext", overlayID: "o", windowID: 1,
            row: row, col: col, shape: 2,
            colorR: 0, colorG: 0, colorB: 0, opacity: 255, content: "x"
        )
    }

    @Test("entry inside the viewport is visible")
    func insideViewport() {
        #expect(ExtensionOverlayState.isVisible(
            entry(col: 12, row: 3), firstColumn: 10, columnCount: 40, rowCount: 20
        ))
    }

    @Test("entry scrolled left of the viewport is suppressed")
    func leftOfViewport() {
        #expect(!ExtensionOverlayState.isVisible(
            entry(col: 4, row: 3), firstColumn: 10, columnCount: 40, rowCount: 20
        ))
    }

    @Test("entry right of the viewport is suppressed")
    func rightOfViewport() {
        #expect(!ExtensionOverlayState.isVisible(
            entry(col: 60, row: 3), firstColumn: 10, columnCount: 40, rowCount: 20
        ))
    }

    @Test("entry below the pane is suppressed")
    func belowPane() {
        #expect(!ExtensionOverlayState.isVisible(
            entry(col: 12, row: 25), firstColumn: 10, columnCount: 40, rowCount: 20
        ))
    }

    @Test("unknown viewport size suppresses nothing")
    func unknownViewport() {
        #expect(ExtensionOverlayState.isVisible(
            entry(col: 999, row: 999), firstColumn: 0, columnCount: 0, rowCount: 0
        ))
    }
}


// MARK: - Overlay origin resolution

@Suite("ContentView.overlayContentOrigin")
struct OverlayContentOriginTests {
    @Test("origin offsets past the gutter text column")
    func gutterOffset() {
        let origin = ContentView<Color>.overlayContentOrigin(
            textCol: 5, textRow: 0, scrollLeft: 0,
            cellWidth: 8, cellHeight: 16, gutterPad: 14
        )
        // 5 * 8 + 14 = 54
        #expect(origin.x == 54)
        #expect(origin.y == 0)
    }

    @Test("split pane uses the pane's text rect row/col")
    func splitPaneOffset() {
        let origin = ContentView<Color>.overlayContentOrigin(
            textCol: 40, textRow: 20, scrollLeft: 0,
            cellWidth: 8, cellHeight: 16, gutterPad: 0
        )
        #expect(origin.x == 320)
        #expect(origin.y == 320)
    }

    @Test("horizontal scroll shifts the origin left")
    func horizontalScroll() {
        let origin = ContentView<Color>.overlayContentOrigin(
            textCol: 5, textRow: 0, scrollLeft: 3,
            cellWidth: 8, cellHeight: 16, gutterPad: 14
        )
        // 5*8 + 14 - 3*8 = 30
        #expect(origin.x == 30)
    }
}

// MARK: - Panel size resolution

@Suite("ContentView.panelCrossSize")
struct PanelCrossSizeTests {
    @Test("percent resolves against the basis")
    func percentOfBasis() {
        let size = ContentView<Color>.panelCrossSize(
            extentKind: .percent, extentValue: 30, cellExtent: 8, basis: 1000, minimum: 160
        )
        #expect(size == 300)
    }

    @Test("lines resolves against the cell extent")
    func linesByCellExtent() {
        let size = ContentView<Color>.panelCrossSize(
            extentKind: .lines, extentValue: 20, cellExtent: 8, basis: 1000, minimum: 160
        )
        #expect(size == 160)
    }

    @Test("tiny requests clamp up to the minimum")
    func clampsToMinimum() {
        let size = ContentView<Color>.panelCrossSize(
            extentKind: .percent, extentValue: 1, cellExtent: 8, basis: 1000, minimum: 160
        )
        #expect(size == 160)
    }

    @Test("oversized requests clamp to 80% of the basis")
    func clampsToBasisFraction() {
        let size = ContentView<Color>.panelCrossSize(
            extentKind: .percent, extentValue: 95, cellExtent: 8, basis: 1000, minimum: 160
        )
        #expect(size == 800)
    }
}

