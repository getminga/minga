/// Tests for extension overlay/panel state routing and layout math.

import MingaCore
import MingaProtocol
import MingaRustCore
@testable import MingaUI
import SwiftUI
import Testing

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

@Suite("Sidebar width budget")
@MainActor
struct SidebarWidthBudgetTests {
    @Test func nestedSplitsReserveOnlyConcurrentDividers() {
        let top: (startRow: UInt16, endRow: UInt16) = (0, 19)
        let bottom: (startRow: UInt16, endRow: UInt16) = (20, 39)
        let dividers = SidebarGeometry.simultaneousVerticalDividers([bottom, top])

        let wide = SidebarWidthBudget(width: 800, dockWidth: 0, verticalDividerCount: dividers)
        #expect(wide.slots == 1)
        let fitted = wide.allocation(left: 288, right: 288, rightFocused: true)
        #expect(fitted.left == 0)
        #expect(fitted.right == 239)

        let narrow = SidebarWidthBudget(width: 680, dockWidth: 0, verticalDividerCount: dividers)
        #expect(narrow.slots == 0)
        let hidden = narrow.allocation(left: 288, right: 288, rightFocused: true)
        #expect(hidden.left == 0)
        #expect(hidden.right == 0)

        // Sharing one row still requires space for both dividers on that row.
        let acrossBoundary: (startRow: UInt16, endRow: UInt16) = (0, 20)
        let deeper = SidebarGeometry.simultaneousVerticalDividers([bottom, acrossBoundary, top])
        #expect(SidebarWidthBudget(width: 980, dockWidth: 0, verticalDividerCount: deeper).slots == 0)
        #expect(SidebarWidthBudget(width: 982, dockWidth: 0, verticalDividerCount: deeper).slots == 1)
    }

    @Test func dockAndSplitShareOneFitBudget() throws {
        let dock = Wire.PopoverCard(
            surface: .extensionPanel, cardID: 1, offer: 1, placement: .dockRight,
            extentKind: .percent, extentValue: 20, title: "Docked tasks"
        )
        func budget(dockPanels: [Wire.PopoverCard]) -> SidebarWidthBudget {
            ContentView<Color>.sidebarWidthBudget(
                width: 1000, dockPanels: dockPanels, cellWidth: 8, verticalDividerCount: 1
            )
        }
        let occupied = budget(dockPanels: [dock])
        let fitted = occupied.allocation(left: 288, right: 288, rightFocused: true)
        #expect(occupied.dockWidth == 200)
        #expect(fitted.left == 0)
        #expect(fitted.right == 239)
        #expect(1000 - occupied.dockWidth - fitted.left - fitted.right == 561)

        let geometry = SidebarGeometry()
        let context = SidebarLayoutContext(token: 3, epoch: 5, verticalDividerCount: 1)
        var packets: [Data] = []
        geometry.commit(context) { packets.append($0) }
        geometry.observe(SidebarCapacitySample(context: context, slots: occupied.slots))

        // Removing the unrelated dock at the same outer width lets both rails fit.
        let unoccupied = budget(dockPanels: [])
        let restored = unoccupied.allocation(left: 288, right: 288, rightFocused: true)
        #expect(restored.left == 151)
        #expect(restored.right == 288)
        geometry.observe(SidebarCapacitySample(context: context, slots: unoccupied.slots))
        let one = try #require(MingaOutboundEncoder.encode(
            MingaOutboundMessage(opcode: OP_SIDEBAR_CAPACITY, u8s: [1], u64s: [3, 5, 1])
        ))
        let two = try #require(MingaOutboundEncoder.encode(
            MingaOutboundMessage(opcode: OP_SIDEBAR_CAPACITY, u8s: [2], u64s: [3, 5, 2])
        ))
        #expect(packets == [one, two])
    }

    @Test func singlePaneFitTracksOuterWidth() {
        let wide = SidebarWidthBudget(width: 510, dockWidth: 0, verticalDividerCount: 0)
        let narrow = SidebarWidthBudget(width: 390, dockWidth: 0, verticalDividerCount: 0)

        #expect(wide.slots == 1)
        #expect(wide.allocation(left: 0, right: 288, rightFocused: true).right == 230)
        #expect(narrow.slots == 0)
        #expect(narrow.allocation(left: 0, right: 288, rightFocused: true).right == 0)
    }
}
