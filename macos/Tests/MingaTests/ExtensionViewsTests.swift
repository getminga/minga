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

    @Test("cursor_with_label renders with themeColors injected")
    @MainActor func cursorWithLabelRenders() throws {
        let state = ExtensionOverlayState()
        state.update([overlayEntry(window: 1, shape: 1, content: "Bob")])

        let sut = ExtensionOverlayView(
            overlayState: state,
            windowID: 1,
            cellWidth: 8,
            cellHeight: 16,
            contentOrigin: .zero
        )
        .environment(\.themeColors, PreviewFixtures.theme())

        let strings = try sut.inspect().findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }
        #expect(strings.contains("Bob"))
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
                .styledText(runs: [(text: "styled", r: 0x51, g: 0xAF, b: 0xEF, bold: true, italic: false)]),
                .table(columns: ["Name", "State"], rows: [["Worker", "Running"]], selected: 0),
                .keyValue(pairs: [(key: "Status", value: "Ready")]),
                .separator,
                .progress(label: "Indexing", percent: 0.5),
                .tree(nodes: [Wire.PanelTreeNode(label: "Root", expanded: true, children: [
                    Wire.PanelTreeNode(label: "Leaf", expanded: false, children: [])
                ])]),
            ]
        )

        let sut = ExtensionPanelView(panel: panel)
            .environment(\.themeColors, PreviewFixtures.theme())

        let strings = try sut.inspect().findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }
        #expect(strings.contains("My Panel"))
        #expect(strings.contains("plain line"))
        #expect(strings.contains("styled"))
        #expect(strings.contains("Name"))
        #expect(strings.contains("Worker"))
        #expect(strings.contains("Status"))
        #expect(strings.contains("Ready"))
        #expect(strings.contains("Indexing"))
        #expect(strings.contains("Root"))
        #expect(strings.contains("Leaf"))
    }
}
