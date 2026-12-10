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
        let fixture = try makeNativeSaturationFixture(encoder: spy)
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
            let firstRow: UInt16 = file.showsLabel ? 1 : 0
            let total = GUICellRect(row: 0, col: col, width: width, height: 8)
            let text = GUICellRect(row: firstRow, col: col, width: width, height: 8 - firstRow)
            var regions = [GUIHitRegion(kind: .text, rect: text, windowId: id)]
            if file.showsLabel {
                regions.append(GUIHitRegion(kind: .fileLabel, rect: GUICellRect(row: 0, col: col, width: width, height: 1), windowId: id))
            }
            let geometry = GUIPaneGeometry(
                windowId: id, totalRect: total, contentRect: text, textRect: text,
                gutterRect: GUICellRect(row: firstRow, col: col, width: 0, height: text.height),
                clipRect: text,
                viewport: GUIViewportSummary(top: 0, left: 0, rows: text.height, cols: width, totalLines: 1, visualRowOffset: 0, totalVisualRows: 1),
                gutterMetrics: GUIGutterMetrics(lineNumberWidth: 0, signColWidth: 0), hitRegions: regions
            )
            return try GUIWindowContent(
                windowId: id, fullRefresh: true, contentEpoch: 1, cursorVisible: false,
                cursorRow: 0, cursorCol: 0, cursorShape: .block,
                rows: [GUIVisualRow(kind: .normal, rowId: UInt64(id) * 10, bufLine: 0, contentHash: 1, text: "real text", spans: [])],
                selection: nil, searchMatches: [], diagnosticUnderlines: [], documentHighlights: [],
                paneGeometry: geometry, accessibilityGeneration: UInt64(id) + 100, fileIdentity: file
            )
        }
        func displayFrame(_ frame: UInt32) throws {
            let offset = fixture.completions.completions.count
            view.draw(view.bounds)
            try #require(fixture.completions.completions.count == offset + 1)
            fixture.completions.complete(offset)
            try #require(fixture.completions.completions.count == offset + 2)
            fixture.completions.complete(offset + 1)
            try #require(dispatcher.visibleEditorSnapshot?.frameSeq == frame)
        }
        func keyframe(_ frame: UInt32, panes: [GUIWindowContent], diagnostics: Wire.DiagnosticsDrawer = .hidden) {
            dispatcher.dispatch(.beginFrame(frameSeq: frame, baseFrameSeq: 0, generation: 1))
            dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
            for pane in panes {
                dispatcher.dispatch(.guiWindowContent(data: pane))
                dispatcher.dispatch(.guiTextPresentation(windowID: pane.windowId, presentationID: UInt64(frame)))
            }
            dispatcher.dispatch(.guiDiagnosticsDrawer(diagnostics))
            dispatcher.dispatch(.commitFrame(frameSeq: frame, seq: 0))
        }
        func click(_ point: NSPoint) throws {
            for kind: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
                let event = try #require(mouseEvent(type: kind, locationInWindow: view.convert(point, to: nil),
                                                    windowNumber: fixture.window.windowNumber))
                if kind == .leftMouseDown { view.mouseDown(with: event) } else { view.mouseUp(with: event) }
            }
        }
        func titleIsVisible() throws {
            let root = ContentView(gui: dispatcher.guiState, encoder: { nil }, editorGeometry: { .preview },
                                   chrome: .preview, onAgentChatVisibleChange: { _ in }) { Color.clear }
            _ = try root.inspect().find(viewWithAccessibilityIdentifier: "workspace-focused-file")
        }

        let api = identity("api", focused: true)
        let web = identity("web", focused: false)
        let diagnostics = Wire.DiagnosticsDrawer(
            offer: 71, focused: true, selectedID: 1, title: "Diagnostics",
            hints: [], empty: nil, replaceRows: true,
            rows: [.init(id: 1, severity: 1, message: "Unused variable", location: "1:1", producer: "test")]
        )
        keyframe(1, panes: [try pane(1, col: 0, file: api), try pane(2, col: 25, file: web)], diagnostics: diagnostics)
        try displayFrame(1)
        #expect(dispatcher.guiState.focusedFileIdentity == api)
        #expect(dispatcher.guiState.diagnosticsDrawerState.drawer == diagnostics)
        try titleIsVisible()

        let labelPoint = NSPoint(x: view.cellWidth * 27, y: view.cellHeight / 2)
        let documentPoint = NSPoint(x: labelPoint.x, y: labelPoint.y + view.cellHeight)
        let label = try #require(view.accessibilityHitTest(view.accessibilityScreenRect(
            for: CGRect(origin: labelPoint, size: .zero)
        ).origin) as? EditorFileLabelAccessibilityElement)
        #expect(label.accessibilityRole() == .button)
        #expect(label.accessibilityLabel() == "config.ex, services/web/src, unsaved changes")
        #expect(label.accessibilityValue() == nil)

        let move = try #require(mouseEvent(type: .mouseMoved, locationInWindow: view.convert(labelPoint, to: nil),
                                          windowNumber: fixture.window.windowNumber))
        view.mouseMoved(with: move)
        view.scrollWheel(with: preciseScrollEvent(window: fixture.window, locationInWindow: view.convert(labelPoint, to: nil),
                                                  deltaY: -2 * view.cellHeight, phase: .began))
        let beforeLabelClick = spy.actions.count
        try click(labelPoint)
        #expect(Array(spy.actions.dropFirst(beforeLabelClick)) == [.focusWindow(windowID: 2, generation: 102)])
        #expect(spy.mouseEventCalls.isEmpty)
        #expect(textPressTargets(spy).isEmpty)
        #expect(!spy.actions.contains { if case .scrollBatch = $0 { return true }; return false })

        // Focus-only A2 updates change the title and label state without replacing either document.
        let focusedWeb = identity("web", focused: true)
        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        for (id, file) in [(UInt16(1), identity("api", focused: false)), (UInt16(2), focusedWeb)] {
            dispatcher.dispatch(.guiWindowRowsDelta(data: GUIWindowRowsDelta(
                windowId: id, contentEpoch: 1, cursorVisible: false, cursorRow: 0, cursorCol: 0,
                cursorShape: .block, scrollLeft: 0, baseRowCount: 1, resultRowCount: 1, rowSplices: [],
                selection: nil, searchMatches: [], diagnosticUnderlines: [], documentHighlights: [], lineAnnotations: [],
                paneGeometry: nil, cursorline: nil, accessibilityGeneration: UInt64(id) + 100,
                fileIdentityUpdate: .set(file)
            )))
            dispatcher.dispatch(.guiTextPresentation(windowID: id, presentationID: 1))
        }
        dispatcher.dispatch(.guiDiagnosticsDrawer(Wire.DiagnosticsDrawer(
            offer: diagnostics.offer, focused: false, selectedID: diagnostics.selectedID,
            title: diagnostics.title, hints: [], empty: nil, replaceRows: false, rows: []
        )))
        #expect(dispatcher.guiState.focusedFileIdentity == api)
        dispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 0))
        #expect(dispatcher.guiState.focusedFileIdentity == focusedWeb)
        #expect(label.accessibilityValue() == nil)
        try displayFrame(2)
        #expect(label.accessibilityValue() as? String == "Active pane")
        #expect(dispatcher.guiState.diagnosticsDrawerState.drawer.offer == diagnostics.offer)
        #expect(dispatcher.guiState.diagnosticsDrawerState.drawer.rows == diagnostics.rows)
        #expect(!dispatcher.guiState.diagnosticsDrawerState.drawer.focused)
        try click(documentPoint)
        #expect(textPressTargets(spy).map(\.rowID) == [20])

        let remaining = identity("web", focused: true, split: false)
        keyframe(3, panes: [try pane(2, col: 0, file: remaining)])
        try displayFrame(3)
        #expect(dispatcher.guiState.focusedFileIdentity == remaining)
        #expect(view.accessibilityChildren()?.contains { $0 is EditorFileLabelAccessibilityElement } == false)
        #expect(!label.accessibilityPerformPress())
        // The same physical point now addresses document row zero.
        view.mouseMoved(with: move)
        try click(labelPoint)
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
