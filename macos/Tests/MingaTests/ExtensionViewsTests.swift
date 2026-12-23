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


// MARK: - PopoverCardView (ExtensionPanel)

@Suite("ExtensionPanelView Structure")
struct ExtensionPanelViewTests {
    @Test("panel renders title and structured block content")
    @MainActor func rendersTitleAndBlocks() throws {
        let card = Wire.PopoverCard(
            surface: .extensionPanel, cardID: 1, offer: 1,
            placement: .dockRight, title: "My Panel",
            blocks: [
                Wire.PopoverBlock(kind: .paragraph, text: "plain line"),
                Wire.PopoverBlock(kind: .paragraph, spans: [
                    Wire.PopoverSpan(tone: .accent, flags: [.bold], text: "styled"),
                ]),
                Wire.PopoverBlock(kind: .tableHeader, cells: ["Name", "State"]),
                Wire.PopoverBlock(kind: .tableRow, flags: [.selected], cells: ["Worker", "Running"]),
                Wire.PopoverBlock(kind: .keyValue, label: "Status", text: "Ready"),
                Wire.PopoverBlock(kind: .rule),
                Wire.PopoverBlock(kind: .progress, value: 5000, label: "Indexing", text: "50%"),
                Wire.PopoverBlock(kind: .treeRow, flags: [.expandable, .expanded], level: 0, label: "Root"),
                Wire.PopoverBlock(kind: .treeRow, level: 1, label: "Leaf"),
            ]
        )

        let sut = PopoverCardView(card: card)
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
