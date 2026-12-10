/// Tests for extension overlay/panel state routing and view rendering.
///
/// These cover the wiring added when `ExtensionOverlayView` and
/// `ExtensionPanelView` were mounted in `ContentView`: the state helpers
/// that the mount points read (`windowIDs`, `panels(forPosition:)`) and that
/// the views render populated content rather than silently showing nothing.

import Testing
@testable import MingaUI
import SwiftUI
import ViewInspector
import MingaProtocol


// MARK: - ExtensionOverlayView

@Suite("ExtensionOverlayView Structure")
struct ExtensionOverlayViewTests {
    @Test("label entry renders its content text")
    @MainActor func labelContentRenders() throws {
        let state = ExtensionOverlayState()
        state.update([overlayEntry(window: 1, shape: 2, content: "Alice")])

        let sut = ExtensionOverlayView(
            overlayState: state,
            windowID: 1,
            cellWidth: 8,
            cellHeight: 16,
            contentOrigin: .zero
        )

        let texts = try sut.inspect().findAll(ViewInspectorQuery.text)
        let strings = texts.compactMap { try? $0.string() }
        #expect(strings.contains("Alice"))
    }

    @Test("entries for other windows do not render")
    @MainActor func otherWindowHidden() throws {
        let state = ExtensionOverlayState()
        state.update([overlayEntry(window: 9, shape: 2, content: "Hidden")])

        let sut = ExtensionOverlayView(
            overlayState: state,
            windowID: 1,
            cellWidth: 8,
            cellHeight: 16,
            contentOrigin: .zero
        )

        let strings = try sut.inspect().findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }
        #expect(!strings.contains("Hidden"))
    }
}


// MARK: - ExtensionPanelView

@Suite("ExtensionPanelView Structure")
struct ExtensionPanelViewTests {
    @Test("panel renders title and structured block content")
    @MainActor func rendersTitleAndBlocks() throws {
        let panel = panelEntry(
            title: "My Panel",
            position: 1,
            blocks: [
                .text("plain line"),
                .keyValue(pairs: [(key: "Status", value: "Ready")]),
            ]
        )

        let sut = ExtensionPanelView(panel: panel)

        let strings = try sut.inspect().findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }
        #expect(strings.contains("My Panel"))
        #expect(strings.contains("plain line"))
        #expect(strings.contains("Status"))
        #expect(strings.contains("Ready"))
    }
}
