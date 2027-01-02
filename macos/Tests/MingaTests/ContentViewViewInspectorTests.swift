import MingaCore
import AppKit
import MingaProtocol
@testable import MingaUI
import SwiftUI
import Testing
import ViewInspector

extension ContentViewTests {
    @Test("Split labels focus their committed pane without dismissing Diagnostics or becoming text rows")
    func splitFileLabelFocusAndCollapse() throws {
        let spy = SpyEncoder()
        let harness = CoreFrameHarness()
        let fixture = try makeNativeViewFixture(orderWindowFront: true, encoder: spy, harness: harness)
        let dispatcher = fixture.dispatcher
        let view = fixture.view
        defer {
            fixture.window.orderOut(nil)
            fixture.window.contentView = nil
        }

        func identity(_ directory: String, focused: Bool, split: Bool = true) -> GUIFileIdentity {
            GUIFileIdentity(basename: "config.ex", directory: "services/\(directory)/src", qualifier: "\(directory)/src",
                           isFocused: focused, isModified: directory == "web", showsLabel: split)
        }
        func pane(_ id: UInt16, col: UInt16, file: GUIFileIdentity) throws -> GUIWindowContent {
            let width: UInt16 = file.showsLabel ? 24 : 49
            let total = GUICellRect(row: 0, col: col, width: width, height: 8)
            let regions = [GUIHitRegion(kind: .text, rect: total, windowId: id)]
            let geometry = GUIPaneGeometry(
                windowId: id, totalRect: total, contentRect: total, textRect: total,
                gutterRect: GUICellRect(row: 0, col: col, width: 0, height: total.height),
                clipRect: total,
                viewport: GUIViewportSummary(top: 0, left: 0, rows: file.showsLabel ? 6 : 8, cols: width, totalLines: 1, visualRowOffset: 0, totalVisualRows: 1),
                gutterMetrics: GUIGutterMetrics(lineNumberWidth: 0, signColWidth: 0), hitRegions: regions
            )
            return GUIWindowContent(
                windowId: id, fullRefresh: true, contentEpoch: 1, cursorVisible: false,
                cursorRow: 0, cursorCol: 0, cursorShape: .block,
                rows: [GUIVisualRow(kind: .normal, rowId: UInt64(id) * 10, bufLine: 0, contentHash: 1, text: "real text", spans: [])],
                selection: nil, searchMatches: [], diagnosticUnderlines: [], documentHighlights: [],
                paneGeometry: geometry, accessibilityGeneration: UInt64(id) + 100, fileIdentity: file
            )
        }
        func displayFrame(_ frame: UInt32) throws {
            let offset = fixture.completions.completions.count
            drawAtNextPresentationBoundary(view)
            try #require(fixture.completions.completions.count == offset + 1)
            fixture.completions.complete(offset)
            try #require(fixture.completions.completions.count == offset + 2)
            fixture.completions.complete(offset + 1)
            try #require(dispatcher.visibleEditorSnapshot?.frameSeq == frame)
        }
        func keyframe(_ frame: UInt32, panes: [GUIWindowContent], diagnostics: Wire.StructuredList = .hidden(surface: .diagnostics)) {
            let content = panes.flatMap { pane -> [FrameCommand] in
                [.guiWindowContent(data: pane), .guiTextPresentation(windowID: pane.windowId, presentationID: UInt64(frame))]
            }
            harness.send(CoreFrameHarness.keyframe(frameSeq: frame, content), to: dispatcher,
                         coreOnly: CoreFrameHarness.structuredList(diagnostics))
        }
        func click(_ point: NSPoint) throws {
            for kind: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
                let event = try #require(mouseEvent(type: kind, locationInWindow: view.convert(point, to: nil),
                                                    windowNumber: fixture.window.windowNumber))
                if kind == .leftMouseDown { view.mouseDown(with: event) } else { view.mouseUp(with: event) }
            }
        }
        func titleBarOmitsFocusedFile() throws {
            let root = ContentView(gui: dispatcher.guiState, encoder: { nil }, editorGeometry: { .preview },
                                   chrome: .preview, onAgentChatVisibleChange: { _ in }) { Color.clear }
            #expect((try? root.inspect().find(viewWithAccessibilityIdentifier: "workspace-focused-file")) == nil)
        }

        let api = identity("api", focused: true)
        let web = identity("web", focused: false)
        let diagnostics = Wire.StructuredList(
            surface: .diagnostics, offer: 71, focused: true, flags: [.requiresFocusForHitTesting],
            selectedID: 1, currentID: 0, title: "Diagnostics", hints: [], empty: nil,
            rows: [.init(id: 1, glyph: .error, tone: .error, flags: [.tinted, .edgeMark], title: "Unused variable", badge: "test", meta: "1:1")]
        )
        keyframe(1, panes: [try pane(1, col: 0, file: api), try pane(2, col: 25, file: web)], diagnostics: diagnostics)
        try displayFrame(1)
        #expect(dispatcher.guiState.focusedFileIdentity == api)
        #expect(dispatcher.guiState.diagnosticsDrawerState.list.offer == diagnostics.offer)
        #expect(dispatcher.guiState.diagnosticsDrawerState.list.title == diagnostics.title)
        #expect(Array(dispatcher.guiState.diagnosticsDrawerState.rows) == diagnostics.rows)
        try titleBarOmitsFocusedFile()

        let documentPoint = NSPoint(x: view.cellWidth * 27, y: PaneHeaderMetrics.height + view.cellHeight / 2)
        let headerView = try SplitPaneHeaderView(
            kind: .file(web, icon: nil, reviewSource: nil),
            focused: false,
            accessibilityID: "minga.pane-header.2.102",
            onFocus: { _ = spy.send(.focusWindow(windowID: 2, generation: 102)) }
        ).environment(\.themeColors, ThemeColors()).inspect()
        #expect(try headerView.find(viewWithAccessibilityIdentifier: "minga.pane-header.2.102").accessibilityLabel().string() == "config.ex, services/web/src, unsaved changes")
        try headerView.find(viewWithAccessibilityIdentifier: "minga.pane-header.2.102").callOnTapGesture()
        #expect(spy.actions.contains(.focusWindow(windowID: 2, generation: 102)))
        #expect(dispatcher.guiState.splitPaneHeaderState.headers.map(\.id) == [1, 2])

        // Focus-only A2 updates change the title and header state without replacing either document.
        let focusedWeb = identity("web", focused: true)
        var focusDelta: [FrameCommand] = []
        for (id, file) in [(UInt16(1), identity("api", focused: false)), (UInt16(2), focusedWeb)] {
            focusDelta.append(.guiWindowRowsDelta(data: GUIWindowRowsDelta(
                windowId: id, contentEpoch: 1, cursorVisible: false, cursorRow: 0, cursorCol: 0,
                cursorShape: .block, scrollLeft: 0, baseRowCount: 1, resultRowCount: 1, rowSplices: [],
                selection: nil, searchMatches: [], diagnosticUnderlines: [], documentHighlights: [], lineAnnotations: [],
                paneGeometry: nil, cursorline: nil, accessibilityGeneration: UInt64(id) + 100,
                fileIdentityUpdate: .set(file)
            )))
            focusDelta.append(.guiTextPresentation(windowID: id, presentationID: 1))
        }
        // The frame spans two packets, so the focus-only rows delta is staged but not committed after the first.
        harness.send([.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1)] + focusDelta, to: dispatcher)
        #expect(dispatcher.guiState.focusedFileIdentity == api)
        harness.send([.commitFrame(frameSeq: 2, seq: 0)], to: dispatcher, coreOnly: CoreFrameHarness.structuredList(
            Wire.StructuredList(
                surface: .diagnostics, offer: diagnostics.offer, focused: false, flags: [.requiresFocusForHitTesting],
                selectedID: diagnostics.selectedID, currentID: 0, title: diagnostics.title, hints: [], empty: nil, rows: []
            ),
            replaceRows: false
        ))
        #expect(dispatcher.guiState.focusedFileIdentity == focusedWeb)
        try displayFrame(2)
        #expect(dispatcher.guiState.splitPaneHeaderState.headers.first(where: { $0.id == 2 })?.fileIdentity.isFocused == true)
        #expect(dispatcher.guiState.diagnosticsDrawerState.list.offer == diagnostics.offer)
        #expect(Array(dispatcher.guiState.diagnosticsDrawerState.rows) == diagnostics.rows)
        #expect(!dispatcher.guiState.diagnosticsDrawerState.list.focused)
        try click(documentPoint)
        #expect(textPressTargets(spy).map(\.rowID) == [20])

        let remaining = identity("web", focused: true, split: false)
        keyframe(3, panes: [try pane(2, col: 0, file: remaining)])
        try displayFrame(3)
        #expect(dispatcher.guiState.focusedFileIdentity == remaining)
        #expect(dispatcher.guiState.splitPaneHeaderState.headers.isEmpty)
        // With the split header removed, row 0 in the Metal canvas now addresses document row zero.
        try click(NSPoint(x: documentPoint.x, y: view.cellHeight / 2))
        #expect(textPressTargets(spy).map(\.rowID) == [20, 20])
        #expect(textPressTargets(spy).map(\.rowIndex) == [0, 0])
        #expect(spy.actions.filter { $0 == .focusWindow(windowID: 2, generation: 102) }.count == 1)

        keyframe(4, panes: [])
        #expect(dispatcher.guiState.focusedFileIdentity == nil)
        for semanticTitle in ["Home — Minga", "Agent — Minga"] {
            let chrome = WindowChrome(isFullScreen: false, title: semanticTitle, backgroundIsDark: true)
            let root = ContentView(gui: dispatcher.guiState, encoder: { nil }, editorGeometry: { .preview },
                                   chrome: chrome, onAgentChatVisibleChange: { _ in }) { Color.clear }
            _ = try root.inspect().find(text: semanticTitle)
            #expect((try? root.inspect().find(viewWithAccessibilityIdentifier: "workspace-focused-file")) == nil)
        }
    }

}
