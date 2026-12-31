/// View structure tests for sidebar components (FileTreeView, SidebarContainer, SidebarHeaderButton).
///
/// Verifies that structural refactors (header backgrounds, button extraction,
/// shared resize handle) didn't break text rendering or button counts.
/// Cosmetic details (opacity, padding, colors) are left to visual QA.

import MingaCore
@testable import MingaUI
import Testing
import SwiftUI
import AppKit
import ViewInspector
import MingaProtocol

private func currentModifierBitsForTest() -> UInt8 {
    var mods: UInt8 = 0
    let flags = NSEvent.modifierFlags
    if flags.contains(.shift) { mods |= 0x01 }
    if flags.contains(.control) { mods |= 0x02 }
    if flags.contains(.option) { mods |= 0x04 }
    if flags.contains(.command) { mods |= 0x08 }
    return mods
}

// MARK: - SidebarContainer

@Suite("SidebarContainer View Structure")
struct SidebarContainerViewTests {

    @Test("keyboard split footer sends the displayed selected row")
    @MainActor func splitFooterNamesTheSelectedRow() {
        let state = StructuredListState(surface: .extensionSidebar)
        state.update(Wire.StructuredList(
            surface: .extensionSidebar,
            instanceID: 42,
            placement: Wire.StructuredListPlacement.sidebar.rawValue,
            offer: 7,
            focused: true,
            flags: [],
            status: .ready,
            selectedID: 9,
            currentID: 0,
            title: "Sessions",
            hints: [],
            controls: [
                Wire.StructuredListControl(kind: .footer, key: "", label: "Open in split", value: "", actionID: "open_split_menu", accessibilityLabel: "Open in split", tone: .none, flags: []),
                Wire.StructuredListControl(kind: .footer, key: "", label: "More", value: "", actionID: "more", accessibilityLabel: "More", tone: .none, flags: []),
            ],
            empty: nil,
            rows: [Wire.StructuredListRow(id: 9, flags: [.actionable], title: "Selected")]
        ))

        let targets = StructuredListView.keyboardTargets(for: state.list, rows: state.rows)
        #expect(targets.first { $0.actionID == "open_split_menu" }?.rowID == 9)
        #expect(targets.first { $0.actionID == "more" }?.rowID == 0)
    }
    @Test("Each supported kind composes its concrete header and body")
    @MainActor func supportedKindsComposeConcreteViews() throws {
        let guiState = GUIState()
        guiState.fileTreeState.projectRoot = "/tmp/minga"

        let fileTreeHeader = NativeSidebarHeader(input: guiState.shellInput, slot: .fileTree, sendAction: nil, projectName: "minga", gitBranch: "main", leadingPadding: 10)
        guiState.observatoryListState.update(Wire.StructuredList(
            surface: .observatory, placement: Wire.StructuredListPlacement.sidebar.rawValue,
            offer: 1, focused: true, flags: [], status: .ready, statusLabel: "0",
            selectedID: 0, currentID: 0, title: "BEAM Observatory", hints: [], empty: nil
        ))
        let observatorySlot = ActiveSidebarSlot.structuredList(guiState.observatoryListState)
        let observatoryHeader = NativeSidebarHeader(input: guiState.shellInput, slot: observatorySlot, sendAction: nil, projectName: "minga", gitBranch: "main", leadingPadding: 10)

        #expect(try fileTreeHeader.inspect().findAll(FileTreeHeaderView.self).count == 1)
        let observatoryHeaderText = try observatoryHeader.inspect().findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }
        #expect(observatoryHeaderText.contains("BEAM Observatory"))

        let fileTreeBody = NativeSidebarBody(input: guiState.shellInput, slot: .fileTree, sendAction: nil, frameProbe: nil)
        let observatoryBody = NativeSidebarBody(input: guiState.shellInput, slot: observatorySlot, sendAction: nil, frameProbe: nil)

        #expect(try fileTreeBody.inspect().findAll(FileTreeView.self).count == 1)
        #expect(try observatoryBody.inspect().findAll(StructuredListView.self).count == 1)
    }

    @Test("Observatory preferred width expands initial and maximum sidebar width")
    @MainActor func observatoryPreferredWidthExpandsSidebarWidth() {
        let observatoryState = StructuredListState(surface: .observatory)
        observatoryState.update(Wire.StructuredList(
            surface: .observatory, placement: Wire.StructuredListPlacement.sidebar.rawValue,
            offer: 1, focused: true, flags: [], status: .ready, statusLabel: "0",
            selectedID: 0, currentID: 0, title: "BEAM Observatory", hints: [], empty: nil
        ))
        let slot: ActiveSidebarSlot = .structuredList(observatoryState)

        #expect(SidebarSizing.preferredWidth(for: slot) == 416)
        #expect(SidebarSizing.maxWidth(for: slot) == 560)
        #expect(SidebarSizing.widthByApplyingPreferred(for: slot, currentWidth: 240) == 416)
    }

    @Test("Default-width sidebars keep compact maximum width")
    @MainActor func defaultWidthSidebarsKeepCompactMaximumWidth() {
        let slot: ActiveSidebarSlot = .fileTree

        #expect(SidebarSizing.preferredWidth(for: slot) == 240)
        #expect(SidebarSizing.maxWidth(for: slot) == 360)
        #expect(SidebarSizing.widthByApplyingPreferred(for: slot, currentWidth: 240) == 240)
    }

    @Test("The resize handle is an 8 point drag target centred on the sidebar's trailing edge (#4682)")
    @MainActor func resizeHandleStraddlesBoundary() throws {
        let guiState = GUIState()
        let sut = SidebarContainer(input: guiState.shellInput, activeSlot: .fileTree, sendAction: nil, sidebarWidth: .constant(240))
            .environment(\.themeColors, ThemeColors())
        let handle = try sut.inspect().find(viewWithAccessibilityLabel: "Sidebar resize handle")

        // At least as wide as the 8 point handle it replaces, overlaid on the trailing edge and moved out by half its width.
        #expect(try handle.fixedWidth() == SidebarSizing.resizeHandleWidth)
        #expect(SidebarSizing.resizeHandleWidth >= 8)
        #expect(try handle.offset() == CGSize(width: SidebarSizing.resizeHandleWidth / 2, height: 0))
        // The drag that resizes the sidebar rides on the same view as the hit target.
        _ = try handle.gesture(DragGesture.self)
    }

    @Test("Extension sidebar renders through StructuredListView instead of a fallback")
    @MainActor func extensionSidebarRendersStructuredList() throws {
        let guiState = GUIState()
        let extList = Wire.StructuredList(
            surface: .extensionSidebar,
            instanceID: 42,
            placement: Wire.StructuredListPlacement.sidebar.rawValue,
            offer: 9,
            focused: true,
            flags: [],
            status: .ready,
            selectedID: 0,
            currentID: 0,
            title: "Custom Tools",
            hints: [],
            empty: nil,
            rows: [Wire.StructuredListRow(id: 1, flags: [.actionable], title: "Check status")]
        )
        guiState.extensionSidebarsState.update([(list: extList, rows: StructuredListState.Rows(extList.rows))])
        let slot = try #require(guiState.shellInput.activeSidebarSlot)
        let sut = SidebarContainer(input: guiState.shellInput, activeSlot: slot, sendAction: nil, sidebarWidth: .constant(240))
            .environment(\.themeColors, ThemeColors())
        let strings = try sut.inspect().findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }

        #expect(strings.contains("Custom Tools"))
        #expect(!strings.contains("Unsupported sidebar"))
    }

    @Test("Extension sidebar hover toolbar actions map to expected SF Symbols")
    @MainActor func extensionSidebarHoverSymbols() {
        #expect(StructuredListView.extensionHoverSymbol(for: "archive") == "archivebox")
        #expect(StructuredListView.extensionHoverSymbol(for: "restore") == "arrow.uturn.backward")
        #expect(StructuredListView.extensionHoverSymbol(for: "act_menu") == "ellipsis")
        #expect(StructuredListView.extensionHoverSymbol(for: "unknown") == "ellipsis")
    }

    @Test("Extension sidebar hover toolbar controls stay hidden at rest and route Archive and Actions when hovered")
    @MainActor func extensionSidebarHoverControlsRenderAndRouteClicks() throws {
        let state = StructuredListState(surface: .extensionSidebar)
        let hoverActions: [Wire.StructuredListControl] = [
            Wire.StructuredListControl(kind: .toolbar, key: "A", label: "Archive session", actionID: "archive", accessibilityLabel: "Archive session", tone: .none),
            Wire.StructuredListControl(kind: .toolbar, key: "⌃.", label: "Actions", actionID: "act_menu", accessibilityLabel: "Actions", tone: .none),
        ]
        state.update(Wire.StructuredList(
            surface: .extensionSidebar,
            instanceID: 42,
            placement: Wire.StructuredListPlacement.sidebar.rawValue,
            offer: 9,
            focused: true,
            flags: [],
            status: .ready,
            selectedID: 2,
            currentID: 2,
            title: "Sessions",
            hints: [],
            controls: [],
            empty: nil,
            rows: [
                Wire.StructuredListRow(id: 1, flags: [.sectionHeader], title: "TODAY", meta: "2"),
                Wire.StructuredListRow(id: 2, glyph: .done, tone: .success, flags: [.actionable], title: "Look around", subtitle: "1 turn", meta: "now", actions: hoverActions),
                Wire.StructuredListRow(id: 3, glyph: .agentSession, tone: .info, flags: [.actionable], title: "Fix session sidebar hover controls", subtitle: "3 turns · GPT-5.6", meta: "4m", actions: hoverActions),
            ]
        ))

        let resting = StructuredListView(state: state, sendAction: { _ in }, availableHeight: 400)
            .environment(\.themeColors, ThemeColors())
        let restingLabels = try resting.inspect().findAll(ViewType.Button.self).compactMap { try? $0.accessibilityLabel().string() }
        #expect(!restingLabels.contains("Archive session"))
        #expect(!restingLabels.contains("Actions"))

        var emitted: [StructuredListView.Action] = []
        let hovered = StructuredListView(state: state, sendAction: { emitted.append($0) }, availableHeight: 400, initialHoveredRowID: 2)
            .environment(\.themeColors, ThemeColors())
            .environment(\.motionPaused, true)
        let hoveredButtons = try hovered.inspect().findAll(ViewType.Button.self)
        let archiveButton = try #require(hoveredButtons.first { (try? $0.accessibilityLabel().string()) == "Archive session" })
        let actionsButton = try #require(hoveredButtons.first { (try? $0.accessibilityLabel().string()) == "Actions" })
        try archiveButton.tap()
        try actionsButton.tap()
        #expect(emitted == [
            .trigger(surface: .extensionSidebar, offer: 9, actionID: "archive", rowID: 2),
            .trigger(surface: .extensionSidebar, offer: 9, actionID: "act_menu", rowID: 2),
        ])
    }

    @Test("Extension sidebar renders section headers and routes toolbar and secondary row actions")
    @MainActor func extensionSidebarSectionsAndActions() throws {
        let state = StructuredListState(surface: .extensionSidebar)
        let toolbar = Wire.StructuredListControl(kind: .toolbar, label: "Refresh", actionID: "refresh", accessibilityLabel: "Refresh outline", tone: .accent)
        let rowAction = Wire.StructuredListControl(kind: .rowAction, label: "Pin", actionID: "pin", accessibilityLabel: "Pin item", tone: .none)
        state.update(Wire.StructuredList(
            surface: .extensionSidebar,
            instanceID: 42,
            placement: Wire.StructuredListPlacement.sidebar.rawValue,
            offer: 12,
            focused: true,
            flags: [],
            status: .ready,
            selectedID: 0,
            currentID: 0,
            title: "Outline",
            hints: [],
            controls: [toolbar],
            empty: nil,
            rows: [
                Wire.StructuredListRow(id: 1, flags: [.sectionHeader], title: "Pinned"),
                Wire.StructuredListRow(id: 2, flags: [.actionable], title: "foo/1", actions: [rowAction]),
            ]
        ))

        let spy = SpyEncoder()
        let guiState = GUIState()
        guiState.extensionSidebarsState.update([(list: state.list, rows: state.rows)])
        let slot = try #require(guiState.shellInput.activeSidebarSlot)
        let sut = SidebarContainer(input: guiState.shellInput, activeSlot: slot, sendAction: { action in
            _ = spy.send(FrontendActionComposition.outbound(action))
        }, sidebarWidth: .constant(288)).environment(\.themeColors, ThemeColors())

        let inspected = try sut.inspect()
        let buttons = inspected.findAll(ViewType.Button.self)
        #expect(!buttons.contains { (try? $0.accessibilityLabel().string()) == "Pinned" })
        let texts = inspected.findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }
        #expect(texts.contains("Pinned"))

        let refreshButton = try #require(buttons.first { (try? $0.accessibilityLabel().string()) == "Refresh outline" })
        try refreshButton.tap()

        let pinButton = try #require(buttons.first { (try? $0.accessibilityLabel().string()) == "Pin item" })
        try pinButton.tap()

        #expect(spy.actions == [
            .surfaceAction(surface: .structuredList(.extensionSidebar), offer: 12, actionID: "refresh", rowID: 0),
            .surfaceAction(surface: .structuredList(.extensionSidebar), offer: 12, actionID: "pin", rowID: 2),
        ])
    }

    @Test("Blurred no-results keeps the Clear button visible but disabled")
    @MainActor func snapshotEmptyClearRequiresFilterOffer() throws {
        let state = StructuredListState(surface: .snapshotDrawer)
        let spy = SpyEncoder()
        let view = StructuredListView(state: state, sendAction: { action in
            _ = spy.send(FrontendActionComposition.outbound(action))
        }, availableHeight: 320)
        .environment(\.themeColors, ThemeColors())
        func show(focused: Bool, filterOffer: UInt64?) throws -> Bool {
            state.update(.init(
                surface: .snapshotDrawer, offer: 31, focused: focused, flags: [],
                selectedID: 0, currentID: 0, title: "Hosts", hints: [],
                empty: .init(title: "No matching hosts", actions: [
                    .init(id: "clear_filter", key: "", label: "Clear query filter")
                ])
            ), rows: .empty, filterOffer: filterOffer)
            let clear = try #require(view.inspect().findAll(ViewType.Button.self).first {
                (try? $0.accessibilityLabel().string()) == "Clear query filter"
            })
            if filterOffer != nil { try clear.tap() }
            return clear.isDisabled()
        }

        #expect(try show(focused: false, filterOffer: nil))
        #expect(try !show(focused: true, filterOffer: 43))
        #expect(spy.actions == [
            .surfaceAction(surface: .structuredList(.snapshotDrawer), offer: 43, actionID: "clear_filter", rowID: 0)
        ])
    }

    @Test("A held snapshot row control echoes its original offer, row and opaque action")
    @MainActor func heldSnapshotRowControl() throws {
        let state = StructuredListState(surface: .snapshotDrawer)
        let spy = SpyEncoder()
        let view = StructuredListView(state: state, sendAction: { action in
            _ = spy.send(FrontendActionComposition.outbound(action))
        }, availableHeight: 320)
        .environment(\.themeColors, ThemeColors())
        let oldAction = "opaque-before-reorder"
        let newAction = "opaque-after-reorder"

        func publish(offer: UInt64, row: UInt64, action: String) {
            state.update(Wire.StructuredList(
                surface: .snapshotDrawer,
                instanceID: 0,
                placement: Wire.StructuredListPlacement.drawer.rawValue,
                offer: offer,
                focused: true,
                flags: [],
                status: .ready,
                selectedID: row,
                currentID: 0,
                title: "Remote Hosts",
                hints: [],
                controls: [],
                empty: nil,
                rows: [Wire.StructuredListRow(
                    id: row,
                    flags: [.actionable],
                    title: "studio",
                    actions: [Wire.StructuredListControl(
                        kind: .rowAction,
                        key: "d",
                        label: "Disconnect",
                        actionID: action,
                        accessibilityLabel: "Disconnect studio"
                    )]
                )]
            ))
        }

        publish(offer: 31, row: 2, action: oldAction)
        let old = try #require(view.inspect().findAll(ViewType.Button.self).first {
            (try? $0.accessibilityLabel().string()) == "Disconnect studio"
        })

        publish(offer: 32, row: 4, action: newAction)
        try old.tap()
        let current = try #require(view.inspect().findAll(ViewType.Button.self).first {
            (try? $0.accessibilityLabel().string()) == "Disconnect studio"
        })
        try current.tap()

        #expect(spy.actions == [
            .surfaceAction(surface: .structuredList(.snapshotDrawer), offer: 31, actionID: oldAction, rowID: 2),
            .surfaceAction(surface: .structuredList(.snapshotDrawer), offer: 32, actionID: newAction, rowID: 4)
        ])
    }

    @Test("StructuredListView secondary-click emits surfaceAction act_menu on non-section sidebar rows and drawer rows without blocking primary clicks")
    @MainActor func structuredListSecondaryClickEmitsActMenu() throws {
        let sidebarState = StructuredListState(surface: .extensionSidebar)
        sidebarState.update(Wire.StructuredList(
            surface: .extensionSidebar,
            instanceID: 7,
            placement: Wire.StructuredListPlacement.sidebar.rawValue,
            offer: 15,
            focused: true,
            flags: [],
            status: .ready,
            selectedID: 2,
            currentID: 0,
            title: "Sessions",
            hints: [],
            controls: [],
            empty: nil,
            rows: [
                Wire.StructuredListRow(id: 1, flags: [.sectionHeader], title: "Active"),
                Wire.StructuredListRow(id: 2, flags: [.actionable], title: "Fix auth flow"),
            ]
        ))

        let spy = SpyEncoder()
        let sidebarView = StructuredListView(state: sidebarState, sendAction: { action in
            _ = spy.send(FrontendActionComposition.outbound(action))
        }, availableHeight: 320).environment(\.themeColors, ThemeColors())

        let inspectedSidebar = try sidebarView.inspect()
        let secondaryHandlers = inspectedSidebar.findAll(SecondaryClick.self)
        #expect(secondaryHandlers.count == 1)
        try secondaryHandlers[0].actualView().perform()

        let rowButton = try #require(
            inspectedSidebar.findAll(ViewType.Button.self).first {
                (try? $0.accessibilityLabel().string()) == "Fix auth flow"
            }
        )
        try rowButton.tap()

        #expect(spy.actions == [
            .surfaceAction(surface: .structuredList(.extensionSidebar), offer: 15, actionID: "act_menu", rowID: 2),
            .surfaceAction(surface: .structuredList(.extensionSidebar), offer: 15, actionID: "visit", rowID: 2),
        ])

        let drawerState = StructuredListState(surface: .diagnostics)
        drawerState.update(Wire.StructuredList(
            surface: .diagnostics,
            instanceID: 0,
            placement: Wire.StructuredListPlacement.drawer.rawValue,
            offer: 18,
            focused: true,
            flags: [],
            status: .ready,
            selectedID: 9,
            currentID: 0,
            title: "Diagnostics",
            hints: [],
            controls: [],
            empty: nil,
            rows: [
                Wire.StructuredListRow(id: 9, flags: [.actionable], title: "unused variable"),
            ]
        ))

        let drawerSpy = SpyEncoder()
        let drawerView = StructuredListView(state: drawerState, sendAction: { action in
            _ = drawerSpy.send(FrontendActionComposition.outbound(action))
        }, availableHeight: 320).environment(\.themeColors, ThemeColors())

        let inspectedDrawer = try drawerView.inspect()
        let drawerSecondary = inspectedDrawer.findAll(SecondaryClick.self)
        #expect(drawerSecondary.count == 1)
        try drawerSecondary[0].actualView().perform()

        #expect(drawerSpy.actions == [
            .surfaceAction(surface: .structuredList(.diagnostics), offer: 18, actionID: "act_menu", rowID: 9),
        ])
    }

    @Test("Extension sidebar prefers 288 pt width and keeps Active label on scope tabs")
    @MainActor func extensionSidebarPreferredWidthAndScopeTabLabel() throws {
        let state = StructuredListState(surface: .extensionSidebar)
        let activeTab = Wire.StructuredListControl(
            kind: .filter, key: "[", label: "Active", value: "3",
            actionID: "scope_active", tone: .warning, flags: []
        )
        state.update(Wire.StructuredList(
            surface: .extensionSidebar,
            instanceID: 42,
            placement: Wire.StructuredListPlacement.sidebar.rawValue,
            offer: 7,
            focused: true,
            flags: [.selectionOnlyWhenFocused],
            status: .waiting,
            statusLabel: "1 waiting",
            selectedID: 0,
            currentID: 0,
            title: "minga",
            subtitle: "· Sessions",
            hints: [],
            controls: [activeTab],
            empty: nil,
            rows: []
        ))

        let slot = ActiveSidebarSlot.structuredList(state)
        #expect(slot.preferredWidth(fileTreeColumns: 30) == 288)
        #expect(SidebarSizing.widthByApplyingPreferred(for: slot, fileTreeColumns: 30, currentWidth: 240) == 288)

        let sut = StructuredListView(state: state, sendAction: nil, availableHeight: 600)
            .environment(\.themeColors, ThemeColors())
        let texts = try sut.inspect().findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }
        #expect(texts.contains("Active"))
        #expect(texts.contains("3"))
    }

    @Test("Keyboard activation of extension sidebar set_query focuses the filter field instead of sending a bare action")
    @MainActor func extensionSidebarSetQueryKeyboardFocusesField() throws {
        let state = StructuredListState(surface: .extensionSidebar)
        let queryControl = Wire.StructuredListControl(
            kind: .filter, label: "Filter...", value: "", actionID: "set_query",
            accessibilityLabel: "Filter sessions", tone: .none, flags: [.active]
        )
        state.update(Wire.StructuredList(
            surface: .extensionSidebar,
            instanceID: 42,
            placement: Wire.StructuredListPlacement.sidebar.rawValue,
            offer: 21,
            focused: true,
            flags: [],
            status: .ready,
            selectedID: 0,
            currentID: 0,
            title: "Sessions",
            hints: [],
            controls: [queryControl],
            empty: nil,
            rows: []
        ))

        var received: [StructuredListView.Action] = []
        let guiState = GUIState()
        let editor = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        let policy = EditorFocusPolicy(editorView: editor, focusOwnerState: guiState.focusOwnerState)
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        let textField = NSTextField(string: "")
        textField.isEditable = true
        textField.frame = NSRect(x: 0, y: 180, width: 280, height: 24)
        let responder = StructuredListKeyboardResponder()
        responder.frame = NSRect(x: 0, y: 0, width: 320, height: 180)
        responder.configure(state: state, kind: .sidebar, focusPolicy: policy, sendAction: { received.append($0) })
        container.addSubview(editor)
        container.addSubview(textField)
        container.addSubview(responder)

        let window = NSWindow(contentRect: container.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = container
        window.layoutIfNeeded()
        policy.attach(to: window)
        policy.focusOwnerDidChange(.init(responder: 0, surface: 0, windowID: 1, generation: 1))
        responder.enterPanelFocus(fromEnd: false)

        let beforeCount = state.filterFocusRequestCount
        #expect(state.focusedKeyboardTarget?.actionID == "set_query")

        let ret = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil,
            characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
        ))
        responder.keyDown(with: ret)

        #expect(state.filterFocusRequestCount == beforeCount + 1)
        #expect(window.firstResponder === textField || (window.firstResponder as? NSTextView)?.delegate as? NSTextField === textField)
        #expect(received.isEmpty)
    }

    @Test("Clicking back into the editor releases sidebar filter focus and restores editor keys")
    @MainActor func extensionSidebarSetQueryClickBackToEditorRestoresEditorFocus() async throws {
        final class KeyRecordingEditorView: NSView {
            var receivedKeys: [String] = []
            override var acceptsFirstResponder: Bool { true }
            override func keyDown(with event: NSEvent) {
                receivedKeys.append(event.characters ?? "")
            }
        }

        let state = StructuredListState(surface: .extensionSidebar)
        let activeQueryControl = Wire.StructuredListControl(
            kind: .filter, label: "Filter...", value: "", actionID: "set_query",
            accessibilityLabel: "Filter sessions", tone: .none, flags: [.active]
        )
        let listWithFilter = Wire.StructuredList(
            surface: .extensionSidebar,
            instanceID: 42,
            placement: Wire.StructuredListPlacement.sidebar.rawValue,
            offer: 21,
            focused: true,
            flags: [],
            status: .ready,
            selectedID: 0,
            currentID: 0,
            title: "Sessions",
            hints: [],
            controls: [activeQueryControl],
            empty: nil,
            rows: []
        )
        state.update(listWithFilter)

        let guiState = GUIState()
        let editor = KeyRecordingEditorView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        let policy = EditorFocusPolicy(editorView: editor, focusOwnerState: guiState.focusOwnerState)
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        let textField = NSTextField(string: "")
        textField.isEditable = true
        textField.frame = NSRect(x: 0, y: 180, width: 280, height: 24)
        var recordedActions: [(actionID: String, offer: UInt64, rowID: UInt64)] = []
        let responder = StructuredListKeyboardResponder()
        responder.frame = NSRect(x: 0, y: 0, width: 320, height: 180)
        responder.configure(state: state, kind: .sidebar, focusPolicy: policy, sendAction: { action in
            if case .trigger(_, let offer, let actionID, let rowID) = action {
                recordedActions.append((actionID: actionID, offer: offer, rowID: rowID))
            }
        })
        container.addSubview(editor)
        container.addSubview(textField)
        container.addSubview(responder)

        let window = NSWindow(contentRect: container.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = container
        window.layoutIfNeeded()
        policy.attach(to: window)
        policy.focusOwnerDidChange(.init(responder: 0, surface: 0, windowID: 1, generation: 1))
        responder.enterPanelFocus(fromEnd: false)

        let ret = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil,
            characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
        ))
        responder.keyDown(with: ret)
        #expect(window.firstResponder === textField || (window.firstResponder as? NSTextView)?.delegate as? NSTextField === textField)

        // Clicking back into the editor leaves the sidebar mounted, notifies the BEAM with finish_filter,
        // restores editor first responder, and routes the next key to the editor instead of the filter field.
        policy.pointerReturnedToEditor()
        await policy.deferredReclaimSettled()

        #expect(window.firstResponder === editor)
        #expect(!(window.firstResponder is NSText))
        #expect(recordedActions.contains { $0.actionID == "finish_filter" && $0.offer == 21 && $0.rowID == 0 })

        let letterJ = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil,
            characters: "j", charactersIgnoringModifiers: "j", isARepeat: false, keyCode: 38
        ))
        window.firstResponder?.keyDown(with: letterJ)
        #expect(editor.receivedKeys == ["j"])
        #expect(textField.stringValue.isEmpty)

        // Ending editing with Return emits finish_filter.
        recordedActions.removeAll()
        responder.enterPanelFocus(fromEnd: false)
        responder.keyDown(with: ret)
        #expect(window.firstResponder === textField || (window.firstResponder as? NSTextView)?.delegate as? NSTextField === textField)
        NotificationCenter.default.post(
            name: NSControl.textDidEndEditingNotification,
            object: textField,
            userInfo: ["NSTextMovement": NSTextMovement.return.rawValue]
        )
        #expect(recordedActions.count == 1)
        #expect(recordedActions[0].actionID == "finish_filter")
        #expect(recordedActions[0].offer == 21)

        // Ending editing with Escape (cancel) emits clear_filter and clears pending query draft.
        let clearCountBefore = state.clearPendingQueryCount
        recordedActions.removeAll()
        responder.enterPanelFocus(fromEnd: false)
        responder.keyDown(with: ret)
        #expect(window.firstResponder === textField || (window.firstResponder as? NSTextView)?.delegate as? NSTextField === textField)
        NotificationCenter.default.post(
            name: NSControl.textDidEndEditingNotification,
            object: textField,
            userInfo: ["NSTextMovement": NSTextMovement.cancel.rawValue]
        )
        #expect(recordedActions.count == 1)
        #expect(recordedActions[0].actionID == "clear_filter")
        #expect(recordedActions[0].offer == 21)
        #expect(state.clearPendingQueryCount == clearCountBefore + 1)

        // Refocusing and then deactivating set_query from the BEAM unregisters cleanly without a duplicate finish_filter.
        recordedActions.removeAll()
        responder.enterPanelFocus(fromEnd: false)
        responder.keyDown(with: ret)
        #expect(window.firstResponder === textField || (window.firstResponder as? NSTextView)?.delegate as? NSTextField === textField)

        let inactiveList = Wire.StructuredList(
            surface: .extensionSidebar,
            instanceID: 42,
            placement: Wire.StructuredListPlacement.sidebar.rawValue,
            offer: 22,
            focused: true,
            flags: [],
            status: .ready,
            selectedID: 0,
            currentID: 0,
            title: "Sessions",
            hints: [],
            controls: [
                Wire.StructuredListControl(
                    kind: .filter, label: "Filter...", value: "", actionID: "set_query",
                    accessibilityLabel: "Filter sessions", tone: .none, flags: []
                )
            ],
            empty: nil,
            rows: []
        )
        state.update(inactiveList)
        responder.configure(state: state, kind: .sidebar, focusPolicy: policy, sendAction: { action in
            if case .trigger(_, let offer, let actionID, let rowID) = action {
                recordedActions.append((actionID: actionID, offer: offer, rowID: rowID))
            }
        })
        await policy.deferredReclaimSettled()

        #expect(window.firstResponder === editor)
        #expect(recordedActions.isEmpty)

        // Activating set_query from the BEAM (false -> true) auto-focuses the filter field.
        let reactivatedList = Wire.StructuredList(
            surface: .extensionSidebar,
            instanceID: 42,
            placement: Wire.StructuredListPlacement.sidebar.rawValue,
            offer: 23,
            focused: true,
            flags: [],
            status: .ready,
            selectedID: 0,
            currentID: 0,
            title: "Sessions",
            hints: [],
            controls: [activeQueryControl],
            empty: nil,
            rows: []
        )
        state.update(reactivatedList)
        responder.configure(state: state, kind: .sidebar, focusPolicy: policy, sendAction: { action in
            if case .trigger(_, let offer, let actionID, let rowID) = action {
                recordedActions.append((actionID: actionID, offer: offer, rowID: rowID))
            }
        })
        await policy.deferredReclaimSettled()

        #expect(window.firstResponder === textField || (window.firstResponder as? NSTextView)?.delegate as? NSTextField === textField)
    }

    @Test("Disabled extension toolbar and row actions are disabled and emit nothing")
    @MainActor func disabledExtensionControlsEmitNoActions() throws {
        let state = StructuredListState(surface: .extensionSidebar)
        let disabledToolbar = Wire.StructuredListControl(
            kind: .toolbar, label: "Locked", actionID: "locked",
            accessibilityLabel: "Locked toolbar", tone: .none, flags: [.disabled]
        )
        let disabledRowAction = Wire.StructuredListControl(
            kind: .rowAction, label: "Mute", actionID: "mute",
            accessibilityLabel: "Mute item", tone: .none, flags: [.disabled]
        )
        state.update(Wire.StructuredList(
            surface: .extensionSidebar,
            instanceID: 42,
            placement: Wire.StructuredListPlacement.sidebar.rawValue,
            offer: 12,
            focused: true,
            flags: [],
            status: .ready,
            selectedID: 0,
            currentID: 0,
            title: "Outline",
            hints: [],
            controls: [disabledToolbar],
            empty: nil,
            rows: [Wire.StructuredListRow(id: 2, flags: [.actionable], title: "foo/1", actions: [disabledRowAction])]
        ))

        let spy = SpyEncoder()
        let guiState = GUIState()
        guiState.extensionSidebarsState.update([(list: state.list, rows: state.rows)])
        let slot = try #require(guiState.shellInput.activeSidebarSlot)
        let sut = SidebarContainer(input: guiState.shellInput, activeSlot: slot, sendAction: { action in
            _ = spy.send(FrontendActionComposition.outbound(action))
        }, sidebarWidth: .constant(288)).environment(\.themeColors, ThemeColors())

        let buttons = try sut.inspect().findAll(ViewType.Button.self)
        let locked = try #require(buttons.first { (try? $0.accessibilityLabel().string()) == "Locked toolbar" })
        let mute = try #require(buttons.first { (try? $0.accessibilityLabel().string()) == "Mute item" })
        #expect(locked.isDisabled())
        #expect(mute.isDisabled())
        #expect(throws: (any Error).self) { try locked.tap() }
        #expect(throws: (any Error).self) { try mute.tap() }
        #expect(spy.actions.isEmpty)
    }

    @Test("F6 cycles Editor -> Sidebar -> Edit Timeline -> Editor with Tab traversal and Escape return")
    @MainActor func keyboardNavigationCyclesEditorSidebarTimelineAndBack() throws {
        final class TestPanelCycleEditor: NSView {
            weak var focusPolicy: EditorFocusPolicy?
            override var acceptsFirstResponder: Bool { true }
            override func keyDown(with event: NSEvent) {
                if event.keyCode == 97,
                   event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
                   focusPolicy?.cycleNativePanelFocus(reverse: event.modifierFlags.contains(.shift)) == true {
                    return
                }
                super.keyDown(with: event)
            }
        }

        let spy = SpyEncoder()
        let guiState = GUIState()
        let editor = TestPanelCycleEditor(frame: NSRect(x: 240, y: 24, width: 560, height: 576))
        let policy = EditorFocusPolicy(editorView: editor, focusOwnerState: guiState.focusOwnerState)
        editor.focusPolicy = policy

        let sidebarState = StructuredListState(surface: .extensionSidebar)
        sidebarState.update(Wire.StructuredList(
            surface: .extensionSidebar,
            instanceID: 42,
            placement: Wire.StructuredListPlacement.sidebar.rawValue,
            offer: 10,
            focused: false,
            flags: [],
            status: .ready,
            selectedID: 0,
            currentID: 0,
            title: "Outline",
            hints: [],
            controls: [
                Wire.StructuredListControl(kind: .toolbar, label: "Refresh", actionID: "refresh", accessibilityLabel: "Refresh outline", tone: .accent),
                Wire.StructuredListControl(kind: .toolbar, label: "Locked", actionID: "locked", accessibilityLabel: "Locked toolbar", tone: .none, flags: [.disabled]),
            ],
            empty: nil,
            rows: [
                Wire.StructuredListRow(id: 1, flags: [.sectionHeader], title: "Pinned"),
                Wire.StructuredListRow(
                    id: 2,
                    flags: [.actionable],
                    title: "foo/1",
                    actions: [
                        Wire.StructuredListControl(kind: .rowAction, label: "Pin", actionID: "pin", accessibilityLabel: "Pin item"),
                        Wire.StructuredListControl(kind: .rowAction, label: "Mute", actionID: "mute", accessibilityLabel: "Mute item", flags: [.disabled]),
                    ]
                ),
            ]
        ))

        let timelineState = StructuredListState(surface: .editTimeline)
        timelineState.update(Wire.StructuredList(
            surface: .editTimeline,
            placement: Wire.StructuredListPlacement.strip.rawValue,
            offer: 20,
            focused: false,
            flags: [],
            status: .ready,
            selectedID: 0,
            currentID: 1,
            title: "Edit Timeline",
            hints: [],
            controls: [
                Wire.StructuredListControl(kind: .toolbar, label: "All Changes", actionID: "browse_files", accessibilityLabel: "Search all Agent changed files", tone: .accent)
            ],
            empty: nil,
            rows: [Wire.StructuredListRow(id: 1, tone: .muted, flags: [.actionable], title: "lib/a.ex", subtitle: "Review")]
        ))

        let sendAction: ViewActionHandler<StructuredListView.Action> = { action in
            _ = spy.send(FrontendActionComposition.outbound(action))
        }
        let hostView = NSHostingView(rootView: VStack {
            StructuredListView(state: sidebarState, sendAction: sendAction, availableHeight: 240)
            StructuredListView(state: timelineState, sendAction: sendAction, availableHeight: 24)
        }
        .environment(\.themeColors, ThemeColors())
        .environment(\.editorFocusPolicy, policy))

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        editor.frame = NSRect(x: 240, y: 24, width: 560, height: 576)
        hostView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        container.addSubview(hostView)
        container.addSubview(editor)

        let window = NSWindow(
            contentRect: container.frame,
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = container
        window.layoutIfNeeded()
        policy.attach(to: window)
        policy.focusOwnerDidChange(.init(responder: 0, surface: 0, windowID: 1, generation: 1))
        #expect(window.firstResponder === editor)

        func key(_ keyCode: UInt16, chars: String = "", mods: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try #require(NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: mods,
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: chars,
                charactersIgnoringModifiers: chars,
                isARepeat: false,
                keyCode: keyCode
            ))
        }

        // Verify disabled controls and section headers are skipped in target order.
        let targets = StructuredListView.keyboardTargets(for: sidebarState.list, rows: sidebarState.rows)
        #expect(targets.map(\.actionID) == ["refresh", "visit", "pin"])

        // F6 from editor enters sidebar responder.
        editor.keyDown(with: try key(97))
        let sidebarResponder = try #require(window.firstResponder as? StructuredListKeyboardResponder)
        #expect(sidebarResponder !== editor)

        // Tab twice skips disabled/section controls: refresh -> visit -> pin; Return emits pin on row 2.
        sidebarResponder.keyDown(with: try key(48, chars: "\t"))
        sidebarResponder.keyDown(with: try key(48, chars: "\t"))
        sidebarResponder.keyDown(with: try key(36, chars: "\r"))

        // F6 from sidebar enters Edit Timeline responder; Tab moves to file pill; Space emits review_file on row 1.
        sidebarResponder.keyDown(with: try key(97))
        let timelineResponder = try #require(window.firstResponder as? StructuredListKeyboardResponder)
        #expect(timelineResponder !== sidebarResponder)
        timelineResponder.keyDown(with: try key(48, chars: "\t"))
        timelineResponder.keyDown(with: try key(49, chars: " "))

        // Escape returns focus to the editor.
        timelineResponder.keyDown(with: try key(53, chars: "\u{1B}"))
        #expect(window.firstResponder === editor)

        #expect(spy.actions == [
            .surfaceAction(surface: .structuredList(.extensionSidebar), offer: 10, actionID: "pin", rowID: 2),
            .surfaceAction(surface: .structuredList(.editTimeline), offer: 20, actionID: "review_file", rowID: 1),
        ])
    }

    @Test("Agent overlay event monitor yields Tab and Return when Edit Timeline holds focus")
    @MainActor func agentOverlayYieldsKeysToFocusedTimeline() throws {
        let spy = SpyEncoder()
        let guiState = GUIState()
        let fm = FontManager(name: "Menlo", size: 13.0, scale: 1.0)
        let disp = CommandDispatcher(cols: 80, rows: 24, guiState: guiState)
        let renderer = try #require(makeOffscreenRenderer(factories: offscreenNativeTestFactories(), fontManager: fm))
        let editor = EditorNSView(encoder: spy, dispatcher: disp, coreTextRenderer: renderer, fontManager: fm)
        editor.frame = NSRect(x: 240, y: 24, width: 560, height: 576)
        let policy = editor.focusPolicy
        policy.agentOverlayVisibilityDidChange(true)

        let timelineState = StructuredListState(surface: .editTimeline)
        timelineState.update(Wire.StructuredList(
            surface: .editTimeline,
            placement: Wire.StructuredListPlacement.strip.rawValue,
            offer: 30,
            focused: false,
            flags: [],
            status: .ready,
            selectedID: 0,
            currentID: 1,
            title: "Edit Timeline",
            hints: [],
            controls: [
                Wire.StructuredListControl(kind: .toolbar, label: "All Changes", actionID: "browse_files", accessibilityLabel: "Search all Agent changed files", tone: .accent)
            ],
            empty: nil,
            rows: [Wire.StructuredListRow(id: 1, tone: .muted, flags: [.actionable], title: "lib/a.ex", subtitle: "Review")]
        ))

        let sendAction: ViewActionHandler<StructuredListView.Action> = { action in
            _ = spy.send(FrontendActionComposition.outbound(action))
        }
        let hostView = NSHostingView(
            rootView: StructuredListView(state: timelineState, sendAction: sendAction, availableHeight: 24)
                .environment(\.themeColors, ThemeColors())
                .environment(\.editorFocusPolicy, policy)
        )
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        hostView.frame = NSRect(x: 0, y: 0, width: 800, height: 24)
        container.addSubview(hostView)
        container.addSubview(editor)

        let window = NSWindow(contentRect: container.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = container
        window.layoutIfNeeded()
        policy.attach(to: window)
        policy.focusOwnerDidChange(.init(responder: 0, surface: 0, windowID: 1, generation: 1))

        #expect(policy.cycleNativePanelFocus(reverse: false))
        let responder = try #require(window.firstResponder as? StructuredListKeyboardResponder)

        let tabEvent = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil,
            characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48
        ))
        let returnEvent = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil,
            characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
        ))

        #expect(policy.routeAgentOverlayEvent(tabEvent) === tabEvent)
        responder.keyDown(with: tabEvent)
        #expect(policy.routeAgentOverlayEvent(returnEvent) === returnEvent)
        responder.keyDown(with: returnEvent)

        let surfaceActions = spy.actions.filter {
            if case .surfaceAction = $0 { return true }
            return false
        }
        let keyActions = spy.actions.filter {
            if case .keyPress = $0 { return true }
            return false
        }
        #expect(keyActions.isEmpty)
        #expect(surfaceActions == [
            .surfaceAction(surface: .structuredList(.editTimeline), offer: 30, actionID: "review_file", rowID: 1),
        ])
    }

    @Test("StructuredListKeyboardResponder tracks unique stableID across updates and invalidates on removal or ambiguity")
    @MainActor func keyboardFocusTracksIdentityAcrossUpdates() throws {
        var received: [StructuredListView.Action] = []
        let state = StructuredListState(surface: .editTimeline)
        state.update(Wire.StructuredList(
            surface: .editTimeline,
            placement: Wire.StructuredListPlacement.strip.rawValue,
            offer: 40,
            focused: false,
            flags: [],
            status: .ready,
            selectedID: 0,
            currentID: 1,
            title: "Edit Timeline",
            hints: [],
            controls: [],
            empty: nil,
            rows: [
                Wire.StructuredListRow(id: 1, tone: .muted, flags: [.actionable], title: "lib/a.ex", subtitle: "Review"),
                Wire.StructuredListRow(id: 2, tone: .muted, flags: [.actionable], title: "lib/b.ex", subtitle: "Review"),
            ]
        ))

        let sendAction: ViewActionHandler<StructuredListView.Action> = { action in
            received.append(action)
        }
        let responder = StructuredListKeyboardResponder()
        responder.configure(state: state, kind: .editTimeline, focusPolicy: nil, sendAction: sendAction)

        func key(_ keyCode: UInt16, chars: String = "") throws -> NSEvent {
            try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil,
                characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: keyCode
            ))
        }

        responder.enterPanelFocus(fromEnd: false)

        // Metadata-only update (same offer, currentID moves) preserves focus on lib/a.ex.
        state.update(Wire.StructuredList(
            surface: .editTimeline,
            placement: Wire.StructuredListPlacement.strip.rawValue,
            offer: 40,
            focused: false,
            flags: [],
            status: .ready,
            selectedID: 0,
            currentID: 2,
            title: "Edit Timeline",
            hints: [],
            controls: [],
            empty: nil
        ), rows: nil)
        responder.configure(state: state, kind: .editTimeline, focusPolicy: nil, sendAction: sendAction)
        responder.keyDown(with: try key(36, chars: "\r"))
        #expect(received == [
            .trigger(surface: .editTimeline, offer: 40, actionID: "review_file", rowID: 1),
        ])

        // Reorder where lib/a.ex uniquely shifts to rowID 2 tracks lib/a.ex instead of firing lib/b.ex.
        received.removeAll()
        state.update(Wire.StructuredList(
            surface: .editTimeline,
            placement: Wire.StructuredListPlacement.strip.rawValue,
            offer: 41,
            focused: false,
            flags: [],
            status: .ready,
            selectedID: 0,
            currentID: 2,
            title: "Edit Timeline",
            hints: [],
            controls: [],
            empty: nil,
            rows: [
                Wire.StructuredListRow(id: 1, tone: .muted, flags: [.actionable], title: "lib/b.ex", subtitle: "Review"),
                Wire.StructuredListRow(id: 2, tone: .muted, flags: [.actionable], title: "lib/a.ex", subtitle: "Review"),
            ]
        ))
        responder.configure(state: state, kind: .editTimeline, focusPolicy: nil, sendAction: sendAction)
        responder.keyDown(with: try key(36, chars: "\r"))
        #expect(received == [
            .trigger(surface: .editTimeline, offer: 41, actionID: "review_file", rowID: 2),
        ])

        // Removal of lib/a.ex invalidates focus so Space emits nothing until Tab selects a new target.
        received.removeAll()
        state.update(Wire.StructuredList(
            surface: .editTimeline,
            placement: Wire.StructuredListPlacement.strip.rawValue,
            offer: 42,
            focused: false,
            flags: [],
            status: .ready,
            selectedID: 0,
            currentID: 1,
            title: "Edit Timeline",
            hints: [],
            controls: [],
            empty: nil,
            rows: [
                Wire.StructuredListRow(id: 1, tone: .muted, flags: [.actionable], title: "lib/new.ex", subtitle: "Review"),
                Wire.StructuredListRow(id: 2, tone: .muted, flags: [.actionable], title: "lib/b.ex", subtitle: "Review"),
            ]
        ))
        responder.configure(state: state, kind: .editTimeline, focusPolicy: nil, sendAction: sendAction)
        responder.keyDown(with: try key(49, chars: " "))
        #expect(received.isEmpty)
        responder.keyDown(with: try key(48, chars: "\t"))
        responder.keyDown(with: try key(49, chars: " "))
        #expect(received == [
            .trigger(surface: .editTimeline, offer: 42, actionID: "review_file", rowID: 1),
        ])

        // Ambiguous duplicate stableID invalidates focus so Return emits nothing.
        received.removeAll()
        state.update(Wire.StructuredList(
            surface: .editTimeline,
            placement: Wire.StructuredListPlacement.strip.rawValue,
            offer: 43,
            focused: false,
            flags: [],
            status: .ready,
            selectedID: 0,
            currentID: 1,
            title: "Edit Timeline",
            hints: [],
            controls: [],
            empty: nil,
            rows: [
                Wire.StructuredListRow(id: 1, tone: .muted, flags: [.actionable], title: "lib/new.ex", subtitle: "Review"),
                Wire.StructuredListRow(id: 2, tone: .muted, flags: [.actionable], title: "lib/new.ex", subtitle: "Review"),
            ]
        ))
        responder.configure(state: state, kind: .editTimeline, focusPolicy: nil, sendAction: sendAction)
        responder.keyDown(with: try key(36, chars: "\r"))
        #expect(received.isEmpty)
    }

    @Test("Extension sidebar offer change invalidates row focus even when visible title matches")
    @MainActor func extensionSidebarOfferChangeInvalidatesSameTitleRowFocus() throws {
        var received: [StructuredListView.Action] = []
        let state = StructuredListState(surface: .extensionSidebar)
        state.update(Wire.StructuredList(
            surface: .extensionSidebar,
            instanceID: 7,
            placement: Wire.StructuredListPlacement.sidebar.rawValue,
            offer: 10,
            focused: true,
            flags: [],
            status: .ready,
            selectedID: 0,
            currentID: 0,
            title: "Symbols",
            hints: [],
            controls: [],
            empty: nil,
            rows: [
                Wire.StructuredListRow(id: 1, flags: [.actionable], title: "Item"),
            ]
        ))

        let sendAction: ViewActionHandler<StructuredListView.Action> = { action in
            received.append(action)
        }
        let responder = StructuredListKeyboardResponder()
        responder.configure(state: state, kind: .sidebar, focusPolicy: nil, sendAction: sendAction)

        let ret = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil,
            characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
        ))

        responder.enterPanelFocus(fromEnd: false)
        #expect(state.focusedKeyboardTarget?.rowID == 1)

        // New offer with a different item sharing the same visible title clears row focus.
        state.update(Wire.StructuredList(
            surface: .extensionSidebar,
            instanceID: 7,
            placement: Wire.StructuredListPlacement.sidebar.rawValue,
            offer: 11,
            focused: true,
            flags: [],
            status: .ready,
            selectedID: 0,
            currentID: 0,
            title: "Symbols",
            hints: [],
            controls: [],
            empty: nil,
            rows: [
                Wire.StructuredListRow(id: 1, flags: [.actionable], title: "Item"),
            ]
        ))
        responder.configure(state: state, kind: .sidebar, focusPolicy: nil, sendAction: sendAction)
        #expect(state.focusedKeyboardTarget == nil)
        responder.keyDown(with: ret)
        #expect(received.isEmpty)
    }

    @Test("Reconfiguring keyboard responder to a different sidebar instance clears hint focus")
    @MainActor func reconfiguringResponderToDifferentInstanceClearsHintFocus() throws {
        var received: [StructuredListView.Action] = []
        let sendAction: ViewActionHandler<StructuredListView.Action> = { action in
            received.append(action)
        }
        let closeHint = Wire.StructuredListHint(key: "q", label: "close", actionID: "close", accessibilityLabel: "Close sidebar")

        let stateA = StructuredListState(surface: .extensionSidebar)
        stateA.update(Wire.StructuredList(
            surface: .extensionSidebar,
            instanceID: 42,
            placement: Wire.StructuredListPlacement.sidebar.rawValue,
            offer: 10,
            focused: true,
            flags: [],
            status: .ready,
            selectedID: 0,
            currentID: 0,
            title: "Sidebar A",
            hints: [closeHint],
            controls: [],
            empty: nil,
            rows: []
        ))
        let stateB = StructuredListState(surface: .extensionSidebar)
        stateB.update(Wire.StructuredList(
            surface: .extensionSidebar,
            instanceID: 99,
            placement: Wire.StructuredListPlacement.sidebar.rawValue,
            offer: 20,
            focused: true,
            flags: [],
            status: .ready,
            selectedID: 0,
            currentID: 0,
            title: "Sidebar B",
            hints: [closeHint],
            controls: [],
            empty: nil,
            rows: []
        ))

        let responder = StructuredListKeyboardResponder()
        responder.configure(state: stateA, kind: .sidebar, focusPolicy: nil, sendAction: sendAction)
        responder.enterPanelFocus(fromEnd: false)
        #expect(stateA.focusedKeyboardTarget?.stableID == "hint:close")

        responder.configure(state: stateB, kind: .sidebar, focusPolicy: nil, sendAction: sendAction)
        #expect(stateA.focusedKeyboardTarget == nil)
        #expect(stateB.focusedKeyboardTarget == nil)

        let ret = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil,
            characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
        ))
        responder.keyDown(with: ret)
        #expect(received.isEmpty)
    }

    @Test("Duplicate extension rows highlight and activate only the exact focused rowID and actionID")
    @MainActor func duplicateExtensionRowsFocusOnlyExactRowID() throws {
        var received: [StructuredListView.Action] = []
        let state = StructuredListState(surface: .extensionSidebar)
        state.update(Wire.StructuredList(
            surface: .extensionSidebar,
            instanceID: 8,
            placement: Wire.StructuredListPlacement.sidebar.rawValue,
            offer: 20,
            focused: true,
            flags: [],
            status: .ready,
            selectedID: 0,
            currentID: 0,
            title: "Matches",
            hints: [],
            controls: [],
            empty: nil,
            rows: [
                Wire.StructuredListRow(id: 1, flags: [.actionable], title: "Same", subtitle: "Detail"),
                Wire.StructuredListRow(id: 2, flags: [.actionable], title: "Same", subtitle: "Detail"),
            ]
        ))

        let sendAction: ViewActionHandler<StructuredListView.Action> = { action in
            received.append(action)
        }
        let responder = StructuredListKeyboardResponder()
        responder.configure(state: state, kind: .sidebar, focusPolicy: nil, sendAction: sendAction)
        responder.enterPanelFocus(fromEnd: false)

        let focused = try #require(state.focusedKeyboardTarget)
        #expect(focused.rowID == 1 && focused.actionID == "visit")
        #expect(!(focused.rowID == 2 && focused.actionID == "visit"))

        let ret = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil,
            characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
        ))
        responder.keyDown(with: ret)
        #expect(received == [
            .trigger(surface: .extensionSidebar, offer: 20, actionID: "visit", rowID: 1),
        ])
    }

    @Test("Committed Act menu owner blocks F6 panel cycling on macOS")
    @MainActor func actMenuOwnerBlocksF6PanelCycling() throws {
        let spy = SpyEncoder()
        let guiState = GUIState()
        let fm = FontManager(name: "Menlo", size: 13.0, scale: 1.0)
        let disp = CommandDispatcher(cols: 80, rows: 24, guiState: guiState)
        let renderer = try #require(makeOffscreenRenderer(factories: offscreenNativeTestFactories(), fontManager: fm))
        let editor = EditorNSView(encoder: spy, dispatcher: disp, coreTextRenderer: renderer, fontManager: fm)
        editor.frame = NSRect(x: 240, y: 0, width: 560, height: 400)
        let policy = editor.focusPolicy

        let obsState = StructuredListState(surface: .observatory)
        obsState.update(Wire.StructuredList(
            surface: .observatory,
            placement: Wire.StructuredListPlacement.sidebar.rawValue,
            offer: 70,
            focused: true,
            flags: [],
            status: .ready,
            selectedID: 0,
            currentID: 0,
            title: "BEAM Observatory",
            hints: [Wire.StructuredListHint(key: "q", label: "close", actionID: "close", accessibilityLabel: "Close BEAM Observatory")],
            controls: [],
            empty: nil,
            rows: []
        ))
        let sbHost = NSHostingView(
            rootView: StructuredListView(state: obsState, sendAction: nil, availableHeight: 400)
                .environment(\.themeColors, ThemeColors())
                .environment(\.editorFocusPolicy, policy)
        )
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
        sbHost.frame = NSRect(x: 0, y: 0, width: 240, height: 400)
        container.addSubview(sbHost)
        container.addSubview(editor)

        let window = NSWindow(contentRect: container.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = container
        window.layoutIfNeeded()
        policy.attach(to: window)
        policy.focusOwnerDidChange(.init(responder: 0, surface: 16, windowID: 1, generation: 2))
        #expect(guiState.focusOwnerState.decodedOwner?.ownsActMenu == true)

        #expect(!policy.cycleNativePanelFocus(reverse: false))
        let f6 = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil,
            characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 97
        ))
        editor.keyDown(with: f6)
        #expect(window.firstResponder === editor)
        #expect(obsState.focusedKeyboardTarget == nil)
    }

    @Test("Command completion, list-only picker, and hover owners block F6 and clear focused native panel")
    @MainActor func overlayOwnersBlockAndClearNativePanelFocus() throws {
        for surface in [
            Wire.FocusOwner.commandCompletionSurface,
            Wire.FocusOwner.pickerSurface,
            Wire.FocusOwner.hoverPopupSurface,
        ] {
            let guiState = GUIState()
            let editor = NSView(frame: NSRect(x: 240, y: 0, width: 560, height: 400))
            let policy = EditorFocusPolicy(editorView: editor, focusOwnerState: guiState.focusOwnerState)

            let obsState = StructuredListState(surface: .observatory)
            obsState.update(Wire.StructuredList(
                surface: .observatory,
                placement: Wire.StructuredListPlacement.sidebar.rawValue,
                offer: 71,
                focused: true,
                flags: [],
                status: .ready,
                selectedID: 0,
                currentID: 0,
                title: "BEAM Observatory",
                hints: [Wire.StructuredListHint(key: "q", label: "close", actionID: "close", accessibilityLabel: "Close BEAM Observatory")],
                controls: [],
                empty: nil,
                rows: []
            ))
            let sbHost = NSHostingView(
                rootView: StructuredListView(state: obsState, sendAction: { _ in }, availableHeight: 400)
                    .environment(\.themeColors, ThemeColors())
                    .environment(\.editorFocusPolicy, policy)
            )
            let container = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
            sbHost.frame = NSRect(x: 0, y: 0, width: 240, height: 400)
            container.addSubview(sbHost)
            container.addSubview(editor)

            let window = NSWindow(contentRect: container.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = container
            window.layoutIfNeeded()
            policy.attach(to: window)
            policy.focusOwnerDidChange(.init(responder: 0, surface: 0, windowID: 1, generation: 1))

            #expect(policy.cycleNativePanelFocus(reverse: false))
            #expect(obsState.focusedKeyboardTarget != nil)

            policy.focusOwnerDidChange(.init(responder: 0, surface: surface, windowID: 1, generation: 2))
            #expect(guiState.focusOwnerState.decodedOwner?.ownsBlockingOverlay == true)
            #expect(obsState.focusedKeyboardTarget == nil)
            #expect(!policy.cycleNativePanelFocus(reverse: false))
        }
    }

    @Test("Observatory refresh keeps focus on the same PID with new offer and rowID; exit invalidates focus")
    @MainActor func observatoryRefreshPreservesProcessFocusAndExitInvalidates() throws {
        var received: [StructuredListView.Action] = []
        let state = StructuredListState(surface: .observatory)
        let inspect = Wire.StructuredListControl(kind: .rowAction, label: "info.circle", actionID: "inspect", accessibilityLabel: "Inspect")
        state.update(Wire.StructuredList(
            surface: .observatory,
            placement: Wire.StructuredListPlacement.sidebar.rawValue,
            offer: 100,
            focused: true,
            flags: [],
            status: .ready,
            selectedID: 0,
            currentID: 0,
            title: "BEAM Observatory",
            hints: [],
            controls: [],
            empty: nil,
            rows: [
                Wire.StructuredListRow(id: 1, flags: [.actionable], title: "RootSup", subtitle: "Supervisor #PID<0.10.0>", badge: "1 KB", actions: [inspect]),
                Wire.StructuredListRow(id: 2, flags: [.actionable], title: "WorkerA", subtitle: "Worker #PID<0.20.0>", badge: "2 KB", actions: [inspect]),
            ]
        ))

        let sendAction: ViewActionHandler<StructuredListView.Action> = { action in received.append(action) }
        let responder = StructuredListKeyboardResponder()
        responder.configure(state: state, kind: .sidebar, focusPolicy: nil, sendAction: sendAction)

        func key(_ keyCode: UInt16, chars: String = "") throws -> NSEvent {
            try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil,
                characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: keyCode
            ))
        }

        // Focus WorkerA's inspect button (RootSup visit, RootSup inspect, WorkerA visit, WorkerA inspect).
        responder.enterPanelFocus(fromEnd: true)
        #expect(state.focusedKeyboardTarget?.stableID == "row:inspect:Worker #PID<0.20.0>")

        // Sample refresh adds WorkerNew and shifts WorkerA to rowID 3 with updated badge.
        state.update(Wire.StructuredList(
            surface: .observatory,
            placement: Wire.StructuredListPlacement.sidebar.rawValue,
            offer: 101,
            focused: true,
            flags: [],
            status: .ready,
            selectedID: 0,
            currentID: 0,
            title: "BEAM Observatory",
            hints: [],
            controls: [],
            empty: nil,
            rows: [
                Wire.StructuredListRow(id: 1, flags: [.actionable], title: "RootSup", subtitle: "Supervisor #PID<0.10.0>", badge: "1 KB", actions: [inspect]),
                Wire.StructuredListRow(id: 2, flags: [.actionable], title: "WorkerNew", subtitle: "Worker #PID<0.30.0>", badge: "512 B", actions: [inspect]),
                Wire.StructuredListRow(id: 3, flags: [.actionable], title: "WorkerA", subtitle: "Worker #PID<0.20.0>", badge: "4 KB", actions: [inspect]),
            ]
        ))
        responder.configure(state: state, kind: .sidebar, focusPolicy: nil, sendAction: sendAction)
        responder.keyDown(with: try key(36, chars: "\r"))
        #expect(received == [
            .trigger(surface: .observatory, offer: 101, actionID: "inspect", rowID: 3),
        ])

        // WorkerA exits on next refresh: focus invalidates and Return emits nothing.
        received.removeAll()
        state.update(Wire.StructuredList(
            surface: .observatory,
            placement: Wire.StructuredListPlacement.sidebar.rawValue,
            offer: 102,
            focused: true,
            flags: [],
            status: .ready,
            selectedID: 0,
            currentID: 0,
            title: "BEAM Observatory",
            hints: [],
            controls: [],
            empty: nil,
            rows: [
                Wire.StructuredListRow(id: 1, flags: [.actionable], title: "RootSup", subtitle: "Supervisor #PID<0.10.0>", badge: "1 KB", actions: [inspect]),
                Wire.StructuredListRow(id: 2, flags: [.actionable], title: "WorkerNew", subtitle: "Worker #PID<0.30.0>", badge: "512 B", actions: [inspect]),
            ]
        ))
        responder.configure(state: state, kind: .sidebar, focusPolicy: nil, sendAction: sendAction)
        #expect(state.focusedKeyboardTarget == nil)
        responder.keyDown(with: try key(36, chars: "\r"))
        #expect(received.isEmpty)
    }

    @Test("Loading Observatory accepts F6, focuses Close hint, and handles Return and q shortcuts")
    @MainActor func loadingObservatoryAcceptsF6AndCloseShortcuts() throws {
        var received: [StructuredListView.Action] = []
        let guiState = GUIState()
        let editor = NSView(frame: NSRect(x: 240, y: 0, width: 560, height: 400))
        let policy = EditorFocusPolicy(editorView: editor, focusOwnerState: guiState.focusOwnerState)

        let obsState = StructuredListState(surface: .observatory)
        obsState.update(Wire.StructuredList(
            surface: .observatory,
            placement: Wire.StructuredListPlacement.sidebar.rawValue,
            offer: 50,
            focused: true,
            flags: [],
            status: .loading,
            statusLabel: "Collecting processes...",
            selectedID: 0,
            currentID: 0,
            title: "BEAM Observatory",
            hints: [Wire.StructuredListHint(key: "q", label: "close", actionID: "close", accessibilityLabel: "Close BEAM Observatory")],
            controls: [],
            empty: nil,
            rows: []
        ))

        let sendAction: ViewActionHandler<StructuredListView.Action> = { action in received.append(action) }
        let hostView = NSHostingView(
            rootView: StructuredListView(state: obsState, sendAction: sendAction, availableHeight: 400)
                .environment(\.themeColors, ThemeColors())
                .environment(\.editorFocusPolicy, policy)
        )
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
        hostView.frame = NSRect(x: 0, y: 0, width: 240, height: 400)
        container.addSubview(hostView)
        container.addSubview(editor)

        let window = NSWindow(contentRect: container.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = container
        window.layoutIfNeeded()
        policy.attach(to: window)
        policy.focusOwnerDidChange(.init(responder: 0, surface: 0, windowID: 1, generation: 1))

        #expect(policy.cycleNativePanelFocus(reverse: false))
        let responder = try #require(window.firstResponder as? StructuredListKeyboardResponder)
        #expect(obsState.focusedKeyboardTarget?.stableID == "hint:close")

        let ret = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil,
            characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
        ))
        let q = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil,
            characters: "q", charactersIgnoringModifiers: "q", isARepeat: false, keyCode: 12
        ))

        responder.keyDown(with: ret)
        responder.keyDown(with: q)
        #expect(received == [
            .trigger(surface: .observatory, offer: 50, actionID: "close", rowID: 0),
            .trigger(surface: .observatory, offer: 50, actionID: "close", rowID: 0),
        ])
    }

    @Test("Overflowing sidebar and Edit Timeline scroll focused row into view and activate it")
    @MainActor func overflowingSidebarAndTimelineScrollFocusedRowIntoView() throws {
        var received: [StructuredListView.Action] = []
        let sendAction: ViewActionHandler<StructuredListView.Action> = { action in received.append(action) }

        let sbState = StructuredListState(surface: .extensionSidebar)
        let sbRows = (1...25).map { Wire.StructuredListRow(id: UInt64($0), flags: [.actionable], title: "Item \($0)") }
        sbState.update(Wire.StructuredList(
            surface: .extensionSidebar,
            instanceID: 11,
            placement: Wire.StructuredListPlacement.sidebar.rawValue,
            offer: 60,
            focused: true,
            flags: [],
            status: .ready,
            selectedID: 0,
            currentID: 0,
            title: "Long List",
            hints: [],
            controls: [],
            empty: nil,
            rows: sbRows
        ))

        let tlState = StructuredListState(surface: .editTimeline)
        let tlRows = (1...10).map { Wire.StructuredListRow(id: UInt64($0), tone: .muted, flags: [.actionable], title: "src/file_\($0).ex", subtitle: "Review") }
        tlState.update(Wire.StructuredList(
            surface: .editTimeline,
            placement: Wire.StructuredListPlacement.strip.rawValue,
            offer: 61,
            focused: false,
            flags: [],
            status: .ready,
            selectedID: 0,
            currentID: 1,
            title: "Edit Timeline",
            hints: [],
            controls: [],
            empty: nil,
            rows: tlRows
        ))

        let guiState = GUIState()
        let editor = NSView(frame: NSRect(x: 0, y: 164, width: 300, height: 16))
        let policy = EditorFocusPolicy(editorView: editor, focusOwnerState: guiState.focusOwnerState)
        let sbHost = NSHostingView(rootView: StructuredListView(state: sbState, sendAction: sendAction, availableHeight: 140).environment(\.themeColors, ThemeColors()).environment(\.editorFocusPolicy, policy))
        let tlHost = NSHostingView(rootView: StructuredListView(state: tlState, sendAction: sendAction, availableHeight: 24).environment(\.themeColors, ThemeColors()).environment(\.editorFocusPolicy, policy))
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 180))
        sbHost.frame = NSRect(x: 0, y: 24, width: 300, height: 140)
        tlHost.frame = NSRect(x: 0, y: 0, width: 300, height: 24)
        container.addSubview(sbHost)
        container.addSubview(tlHost)
        container.addSubview(editor)
        let window = NSWindow(contentRect: container.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = container
        window.layoutIfNeeded()
        policy.attach(to: window)
        policy.focusOwnerDidChange(.init(responder: 0, surface: 0, windowID: 1, generation: 1))

        let ret = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil,
            characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
        ))

        // Shift+F6 enters Edit Timeline at its last (offscreen) card; Return activates row 10.
        #expect(policy.cycleNativePanelFocus(reverse: true))
        let tlResponder = try #require(window.firstResponder as? StructuredListKeyboardResponder)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        #expect(tlState.focusedKeyboardTarget?.rowID == 10)
        #expect(tlState.lastScrolledRowID == 10)
        tlResponder.keyDown(with: ret)

        // Shift+F6 moves to Sidebar at its last (offscreen) row; Return activates row 25.
        #expect(policy.cycleNativePanelFocus(reverse: true))
        let sbResponder = try #require(window.firstResponder as? StructuredListKeyboardResponder)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        #expect(sbState.focusedKeyboardTarget?.rowID == 25)
        #expect(sbState.lastScrolledRowID == 25)
        sbResponder.keyDown(with: ret)

        #expect(received == [
            .trigger(surface: .editTimeline, offer: 61, actionID: "review_file", rowID: 10),
            .trigger(surface: .extensionSidebar, offer: 60, actionID: "visit", rowID: 25),
        ])
    }

    @Test("Overflowing sidebar scrolls committed keyboard selection into view")
    @MainActor func overflowingSidebarScrollsCommittedSelectionIntoView() throws {
        let sendAction: ViewActionHandler<StructuredListView.Action> = { _ in }
        let sbState = StructuredListState(surface: .extensionSidebar)
        let sbRows = (1...25).map { Wire.StructuredListRow(id: UInt64($0), flags: [.actionable], title: "Item \($0)") }

        sbState.update(Wire.StructuredList(
            surface: .extensionSidebar,
            instanceID: 12,
            placement: Wire.StructuredListPlacement.sidebar.rawValue,
            offer: 70,
            focused: true,
            flags: [],
            status: .ready,
            selectedID: 1,
            currentID: 0,
            title: "Sessions",
            hints: [],
            controls: [],
            empty: nil,
            rows: sbRows
        ))

        let host = NSHostingView(
            rootView: StructuredListView(state: sbState, sendAction: sendAction, availableHeight: 140)
                .environment(\.themeColors, ThemeColors())
        )
        host.frame = NSRect(x: 0, y: 0, width: 300, height: 140)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        sbState.update(Wire.StructuredList(
            surface: .extensionSidebar,
            instanceID: 12,
            placement: Wire.StructuredListPlacement.sidebar.rawValue,
            offer: 71,
            focused: true,
            flags: [],
            status: .ready,
            selectedID: 25,
            currentID: 0,
            title: "Sessions",
            hints: [],
            controls: [],
            empty: nil,
            rows: sbRows
        ))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        #expect(sbState.focusedKeyboardTarget == nil)
        #expect(sbState.lastScrolledRowID == 25)

        sbState.update(Wire.StructuredList(
            surface: .extensionSidebar,
            instanceID: 12,
            placement: Wire.StructuredListPlacement.sidebar.rawValue,
            offer: 72,
            focused: true,
            flags: [],
            status: .ready,
            selectedID: 2,
            currentID: 0,
            title: "Sessions",
            hints: [],
            controls: [],
            empty: nil,
            rows: sbRows
        ))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        #expect(sbState.lastScrolledRowID == 2)
    }

    @Test("Switching to an extension sidebar replaces the file tree body")
    @MainActor func extensionSidebarReplacesFileTreeBody() throws {
        let guiState = GUIState()
        let extState = StructuredListState(surface: .extensionSidebar)
        extState.update(Wire.StructuredList(
            surface: .extensionSidebar,
            instanceID: 77,
            placement: Wire.StructuredListPlacement.sidebar.rawValue,
            offer: 5,
            focused: true,
            flags: [],
            status: .ready,
            selectedID: 0,
            currentID: 0,
            title: "Custom Tools",
            hints: [],
            empty: nil
        ))

        let supported = NativeSidebarBody(input: guiState.shellInput, slot: .fileTree, sendAction: nil, frameProbe: nil)
        #expect(try supported.inspect().findAll(FileTreeView.self).count == 1)

        let extBody = NativeSidebarBody(input: guiState.shellInput, slot: .structuredList(extState), sendAction: nil, frameProbe: nil)
            .environment(\.themeColors, ThemeColors())
        let inspected = try extBody.inspect()

        #expect(inspected.findAll(FileTreeView.self).isEmpty)
        #expect(try inspected.findAll(StructuredListView.self).count == 1)
    }
}

// MARK: - SidebarHeaderButton

@Suite("SidebarHeaderButton View Structure")
struct SidebarHeaderButtonTests {

    @Test("Renders with provided SF Symbol")
    @MainActor func rendersIcon() throws {
        let sut = SidebarHeaderButton(
            systemName: "doc.badge.plus",
            barFg: .white,
            tooltip: "New File…",
            action: {}
        )
        let body = try sut.inspect()
        let images = body.findAll(ViewType.Image.self)
        #expect(!images.isEmpty)
    }

    @Test("Tap triggers the action closure")
    @MainActor func tapTriggersAction() throws {
        var tapped = false
        let sut = SidebarHeaderButton(
            systemName: "plus",
            barFg: .white,
            tooltip: "Add",
            action: { tapped = true }
        )
        let body = try sut.inspect()
        let button = try body.find(ViewType.Button.self)
        try button.tap()
        #expect(tapped)
    }

    @Test("Tooltip also backs the accessibility label")
    @MainActor func tooltipBacksAccessibilityLabel() throws {
        let sut = SidebarHeaderButton(
            systemName: "plus",
            barFg: .white,
            tooltip: "New File…",
            action: {}
        )
        let button = try sut.inspect().find(ViewType.Button.self)
        #expect(try button.accessibilityLabel().string() == "New File…")
    }
}

// MARK: - FileTreeView

@Suite("FileTreeView View Structure")
struct FileTreeViewTests {

    @Test("Project header shows project and branch from projectRoot path")
    @MainActor func showsProjectName() throws {
        let state = FileTreeState()
        state.visible = true
        state.projectRoot = "/Users/test/code/minga"

        let sut = FileTreeHeaderView(fileTreeState: state, sendAction: nil, branchName: "main", leadingPadding: 10)
            .environment(\.themeColors, ThemeColors())
        let body = try sut.inspect()
        let strings = body.findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }

        #expect(strings.contains("minga"))
        #expect(strings.contains("main"))
    }

    @Test("Empty projectRoot falls back to 'Project' name")
    @MainActor func fallbackProjectName() throws {
        let state = FileTreeState()
        state.visible = true
        state.projectRoot = ""

        let sut = FileTreeHeaderView(fileTreeState: state, sendAction: nil, branchName: "", leadingPadding: 10)
            .environment(\.themeColors, ThemeColors())
        let body = try sut.inspect()
        let strings = body.findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }

        #expect(strings.contains("Project"))
    }

    @Test("Header action buttons reserve layout space at rest")
    @MainActor func headerActionButtonsReserveLayoutSpaceAtRest() throws {
        let state = FileTreeState()
        state.visible = true

        let sut = FileTreeHeaderView(fileTreeState: state, sendAction: nil, branchName: "", leadingPadding: 10)
            .environment(\.themeColors, ThemeColors())
        let body = try sut.inspect()
        let buttons = body.findAll(ViewType.Button.self)
        // The full, compact and narrowest header layouts (#3933) each keep New File, New Folder, Refresh and Collapse All.
        let headerLayouts = 3
        #expect(buttons.count == 4 * headerLayouts)
    }

    @Test("Header action buttons send file-tree actions")
    @MainActor func headerActionButtonsSendFileTreeActions() throws {
        let state = FileTreeState()
        state.visible = true
        state.selectedIndex = 7
        state.generation = 41
        let spy = SpyEncoder()

        let sut = FileTreeHeaderView(fileTreeState: state, sendAction: { action in _ = spy.send(FrontendActionComposition.outbound(action)) }, branchName: "main", leadingPadding: 10)
            .environment(\.themeColors, ThemeColors())
        let buttons = try sut.inspect().findAll(ViewType.Button.self)

        try buttons[0].tap()
        try buttons[1].tap()
        try buttons[2].tap()
        try buttons[3].tap()

        #expect(spy.actions == [
            .semanticItemActivate(surface: .fileTree, intent: 7, generation: 41, itemID: Data()),
            .semanticItemActivate(surface: .fileTree, intent: 8, generation: 41, itemID: Data()),
            .fileTreeRefresh,
            .fileTreeCollapseAll,
        ])
    }

    @Test("Empty file tree header renders the offered key and sends the offered close command")
    @MainActor func emptyHeaderCloseUsesPresentedGeneration() throws {
        let state = FileTreeState()
        state.treeState = .empty
        state.generation = 41
        state.closeHint = .init(id: "tree_close:41", key: "x", label: "leave")
        let spy = SpyEncoder()
        let sut = FileTreeHeaderView(fileTreeState: state, sendAction: { action in
            _ = spy.send(FrontendActionComposition.outbound(action))
        }, branchName: "", leadingPadding: SidebarSizing.headerLeadingInset)
            .environment(\.themeColors, ThemeColors())
        let buttons = try sut.inspect().findAll(ViewType.Button.self)
        let close = try #require(buttons.last { button in
            (try? button.labelView().text().string()) == "x leave"
        })
        try close.tap()
        #expect(spy.actions == [.executeCommand(name: "tree_close:41")])
    }

    @Test("Header accessibility summarizes project and branch context")
    @MainActor func headerAccessibilitySummarizesProjectAndBranchContext() throws {
        let state = FileTreeState()
        state.visible = true
        state.projectRoot = "/Users/test/code/minga"

        let sut = FileTreeHeaderView(fileTreeState: state, sendAction: nil, branchName: "main", leadingPadding: 10)

        #expect(sut.accessibilityLabelText == "File tree for minga, branch main")
    }

    @Test("File tree accessibility retains the status when it does not fit")
    @MainActor func headerAccessibilityRetainsStatus() {
        let state = FileTreeState()
        state.projectRoot = "/tmp/notes"
        state.treeState = .empty
        let header = FileTreeHeaderView(
            fileTreeState: state, sendAction: nil, branchName: "",
            leadingPadding: SidebarSizing.headerLeadingInset
        )

        #expect(header.accessibilityLabelText == "File tree for notes, Empty")
    }

    @Test("File entries render their names")
    @MainActor func fileEntriesRenderNames() throws {
        let state = FileTreeState()
        state.visible = true
        state.entries = [
            sidebarFileTreeEntry(id: 1, index: 0, isDir: true, isExpanded: true,
                                 icon: "\u{F0256}", name: "lib", relPath: "lib"),
            sidebarFileTreeEntry(id: 2, index: 1, isSelected: true, depth: 1,
                                 icon: "\u{E62D}", name: "editor.ex", relPath: "lib/editor.ex"),
        ]

        let sut = FileTreeView(fileTreeState: state, sendAction: nil)
            .environment(\.themeColors, ThemeColors())
        let body = try sut.inspect()
        let strings = body.findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }

        #expect(strings.contains("lib"))
        #expect(strings.contains("editor.ex"))
    }

    @Test("Dirty marker renders independently from selected and git state")
    @MainActor func dirtyMarkerRendersWithSelectedAndGitState() throws {
        let state = FileTreeState()
        state.visible = true
        state.entries = [
            sidebarFileTreeEntry(id: 1, index: 0, isSelected: true, isFocused: false, isDirty: true, gitStatus: 1,
                                 icon: "\u{E62D}", name: "editor.ex", relPath: "lib/editor.ex"),
        ]

        let sut = FileTreeView(fileTreeState: state, sendAction: nil)
            .environment(\.themeColors, ThemeColors())
        let body = try sut.inspect()
        let strings = body.findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }

        #expect(strings.contains("editor.ex"))
        #expect(strings.contains("●"))
    }

    @Test("Drop sends BEAM-owned intent instead of performing filesystem work")
    @MainActor func dropSendsBeamOwnedIntent() throws {
        let state = FileTreeState()
        state.visible = true
        state.projectRoot = "/project"
        let entry = sidebarFileTreeEntry(id: 0xABCD, index: 4, isDir: false, icon: "\u{E62D}", name: "file.ex", relPath: "lib/file.ex", path: "/project/lib/file.ex")
        state.entries = [entry]
        let spy = SpyEncoder()

        let sut = FileTreeView(fileTreeState: state, sendAction: { action in _ = spy.send(FrontendActionComposition.outbound(action)) })
        let expectedModifiers = currentModifierBitsForTest()
        let handled = sut.handleDrop(urls: [URL(fileURLWithPath: "/tmp/from.txt")], onto: entry, generation: 23)

        #expect(handled)
        #expect(spy.actions == [
            .fileTreeDrop(sourcePaths: ["/tmp/from.txt"], targetIndex: 4, targetID: "lib/file.ex", targetPathHash: 0xABCD, targetPath: "/project/lib/file.ex", targetIsDirectory: false, modifiers: expectedModifiers, generation: 23)
        ])
    }

    @Test("Drop is not handled when encoder is unavailable")
    @MainActor func dropWithoutEncoderIsRejected() throws {
        let state = FileTreeState()
        state.visible = true
        state.projectRoot = "/project"
        let entry = sidebarFileTreeEntry(id: 0xABCD, index: 4, isDir: false, icon: "\u{E62D}", name: "file.ex", relPath: "lib/file.ex", path: "/project/lib/file.ex")
        state.entries = [entry]

        let sut = FileTreeView(fileTreeState: state, sendAction: nil)
        let handled = sut.handleDrop(urls: [URL(fileURLWithPath: "/tmp/from.txt")], onto: entry, generation: 23)

        #expect(!handled)
    }

    @Test("Editing row renders inline edit field")
    @MainActor func editingRowRendersInlineEditField() throws {
        let state = FileTreeState()
        state.visible = true
        state.entries = [
            sidebarFileTreeEntry(id: 1, index: 0, isEditing: true, editingType: 2, editingText: "renamed.ex",
                                 icon: "\u{E62D}", name: "editor.ex", relPath: "lib/editor.ex"),
        ]

        let sut = FileTreeView(fileTreeState: state, sendAction: nil)
            .environment(\.themeColors, ThemeColors())
        let body = try sut.inspect()
        let fields = body.findAll(InlineEditField.self)

        #expect(fields.count == 1)
    }

    @Test("Empty loading and error states render friendly messages")
    @MainActor func fileTreeEmptyLoadingErrorStatesRenderMessages() throws {
        let state = FileTreeState()
        state.visible = true
        state.treeState = .empty
        state.entries = []

        var strings = try FileTreeView(fileTreeState: state, sendAction: nil)
            .environment(\.themeColors, ThemeColors()).inspect().findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }
        #expect(strings.contains("No files yet"))
        #expect(strings.contains("Create a file or refresh after adding project files."))

        state.treeState = .loading
        strings = try FileTreeView(fileTreeState: state, sendAction: nil)
            .environment(\.themeColors, ThemeColors()).inspect().findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }
        #expect(strings.contains("Loading files…"))

        state.treeState = .error
        state.errorReason = "permission denied"
        strings = try FileTreeView(fileTreeState: state, sendAction: nil)
            .environment(\.themeColors, ThemeColors()).inspect().findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }
        #expect(strings.contains("Couldn’t load file tree"))
        #expect(strings.contains("permission denied"))
    }
}

// MARK: - FileTreeRowView

@Suite("FileTreeRowView View Structure")
struct FileTreeRowViewTests {

    @Test("Accessibility labels and hints describe row state")
    @MainActor func accessibilityLabelsAndHintsDescribeRowState() throws {
        let file = fileTreeRowView(entry: sidebarFileTreeEntry(id: 1, index: 0, icon: "\u{E62D}", name: "editor.ex", relPath: "lib/editor.ex"))
        #expect(file.accessibilityLabelText == "File: editor.ex")
        #expect(file.accessibilityHintText == "Press Return to open.")

        let collapsedDir = fileTreeRowView(entry: sidebarFileTreeEntry(id: 2, index: 1, isDir: true, icon: "\u{F0256}", name: "lib", relPath: "lib"))
        #expect(collapsedDir.accessibilityLabelText == "Folder: lib")
        #expect(collapsedDir.accessibilityHintText == "Collapsed folder. Press Return to expand.")

        let expandedDir = fileTreeRowView(entry: sidebarFileTreeEntry(id: 3, index: 2, isDir: true, isExpanded: true, icon: "\u{F0256}", name: "test", relPath: "test"))
        #expect(expandedDir.accessibilityHintText == "Expanded folder. Press Return to collapse.")

        let editing = fileTreeRowView(entry: sidebarFileTreeEntry(id: 4, index: 3, isEditing: true, editingType: 2, editingText: "renamed.ex", icon: "\u{E62D}", name: "editor.ex", relPath: "lib/editor.ex"))
        #expect(editing.accessibilityLabelText == "Editing: editor.ex")
        #expect(editing.accessibilityHintText == "Type a new name, then press Return to confirm or Escape to cancel.")
    }

    @Test("Files directories and expanded folders have distinct row affordances")
    @MainActor func filesDirectoriesAndExpandedFoldersHaveDistinctAffordances() throws {
        let file = fileTreeRowView(entry: sidebarFileTreeEntry(id: 1, index: 0, icon: "\u{E62D}", name: "editor.ex", relPath: "lib/editor.ex"))
        let collapsedDir = fileTreeRowView(entry: sidebarFileTreeEntry(id: 2, index: 1, isDir: true, icon: "\u{F0256}", name: "lib", relPath: "lib"))
        let expandedDir = fileTreeRowView(entry: sidebarFileTreeEntry(id: 3, index: 2, isDir: true, isExpanded: true, icon: "\u{F0256}", name: "test", relPath: "test"))

        #expect(try file.environment(\.themeColors, ThemeColors()).inspect().findAll(ViewType.Image.self).isEmpty)
        #expect(try collapsedDir.environment(\.themeColors, ThemeColors()).inspect().findAll(ViewType.Image.self).count == 1)
        #expect(try expandedDir.environment(\.themeColors, ThemeColors()).inspect().findAll(ViewType.Image.self).count == 1)
        #expect(try collapsedDir.environment(\.themeColors, ThemeColors()).inspect().find(ViewType.Image.self).rotation().angle.degrees == 0)
        #expect(try expandedDir.environment(\.themeColors, ThemeColors()).inspect().find(ViewType.Image.self).rotation().angle.degrees == 90)
    }

    @Test("Status markers remain separate from name text")
    @MainActor func statusMarkersRemainSeparateFromNameText() throws {
        let row = fileTreeRowView(entry: sidebarFileTreeEntry(id: 1, index: 0, isSelected: true, isFocused: true, isActive: true, isDirty: true, gitStatus: 1, diagnosticErrorCount: 2, icon: "\u{E62D}", name: "editor.ex", relPath: "lib/editor.ex"))
        let strings = try row.environment(\.themeColors, ThemeColors()).inspect().findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }

        #expect(strings.contains("editor.ex"))
        #expect(strings.contains("✖2"))
        #expect(strings.contains("●"))
        #expect(try row.environment(\.themeColors, ThemeColors()).inspect().findAll(ViewType.Shape.self).count >= 1)
    }

    @Test("Accessibility labels include independent status summaries")
    @MainActor func accessibilityLabelsIncludeStatusSummaries() throws {
        let row = fileTreeRowView(entry: sidebarFileTreeEntry(id: 1, index: 0, isDirty: true, gitStatus: 4, diagnosticWarningCount: 1, icon: "\u{E62D}", name: "editor.ex", relPath: "lib/editor.ex"))

        #expect(row.accessibilityLabelText == "File: editor.ex, 1 warning, unsaved changes, git conflict")
    }

    @Test("Accessibility values expose selected current expanded and focused state")
    @MainActor func accessibilityValuesExposeSelectionAndTreeState() throws {
        let currentFile = fileTreeRowView(entry: sidebarFileTreeEntry(id: 1, index: 0, isSelected: true, isFocused: true, isActive: true, icon: "\u{E62D}", name: "editor.ex", relPath: "lib/editor.ex"))
        #expect(currentFile.accessibilityValueText == "selected, current file, keyboard focus")
        #expect(currentFile.accessibilityTraits.contains(.isSelected))
        #expect(currentFile.accessibilityTraits.contains(.isButton))

        let folder = fileTreeRowView(entry: sidebarFileTreeEntry(id: 2, index: 1, isDir: true, isExpanded: true, icon: "\u{F0256}", name: "lib", relPath: "lib"))
        #expect(folder.accessibilityValueText == "expanded")

        let editing = fileTreeRowView(entry: sidebarFileTreeEntry(id: 3, index: 2, isEditing: true, editingType: 2, editingText: "renamed.ex", icon: "\u{E62D}", name: "editor.ex", relPath: "lib/editor.ex"))
        #expect(editing.accessibilityLabelText == "Editing: editor.ex")
        #expect(editing.accessibilityValueText == "editing name")
        #expect(editing.accessibilityTraits.contains(.isButton) == false)
    }

    @Test("Stable row ids resolve the current entry even after the row list changes")
    @MainActor func stableRowIdsResolveTheCurrentEntry() throws {
        let state = FileTreeState()
        state.entries = [
            sidebarFileTreeEntry(id: 1, index: 8, icon: "\u{E62D}", name: "alpha.ex", relPath: "/project/alpha.ex", path: "/project/alpha.ex"),
            sidebarFileTreeEntry(id: 2, index: 3, icon: "\u{E62D}", name: "beta.ex", relPath: "/project/beta.ex", path: "/project/beta.ex"),
        ]

        #expect(state.entry(withID: "/project/alpha.ex")?.index == 8)
        #expect(state.entry(withID: "/project/beta.ex")?.index == 3)
        #expect(state.entry(withID: "/project/missing.ex") == nil)

        state.entries = [
            sidebarFileTreeEntry(id: 2, index: 1, icon: "\u{E62D}", name: "beta.ex", relPath: "/project/beta.ex", path: "/project/beta.ex"),
            sidebarFileTreeEntry(id: 1, index: 0, icon: "\u{E62D}", name: "alpha.ex", relPath: "/project/alpha.ex", path: "/project/alpha.ex"),
        ]

        #expect(state.entry(withID: "/project/alpha.ex")?.index == 0)
        #expect(state.entry(withID: "/project/beta.ex")?.index == 1)
    }

    @Test("Diagnostic info and hint severities render distinct markers")
    @MainActor func diagnosticInfoAndHintSeveritiesRenderDistinctMarkers() throws {
        let info = fileTreeRowView(entry: sidebarFileTreeEntry(id: 1, index: 0, diagnosticInfoCount: 1, icon: "\u{E62D}", name: "info.ex", relPath: "info.ex"))
        let hint = fileTreeRowView(entry: sidebarFileTreeEntry(id: 2, index: 1, diagnosticHintCount: 3, icon: "\u{E62D}", name: "hint.ex", relPath: "hint.ex"))
        let noisy = fileTreeRowView(entry: sidebarFileTreeEntry(id: 3, index: 2, diagnosticErrorCount: 120, icon: "\u{E62D}", name: "noisy.ex", relPath: "noisy.ex"))

        let infoStrings = try info.environment(\.themeColors, ThemeColors()).inspect().findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }
        let hintStrings = try hint.environment(\.themeColors, ThemeColors()).inspect().findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }
        let noisyStrings = try noisy.environment(\.themeColors, ThemeColors()).inspect().findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }

        #expect(infoStrings.contains("ℹ"))
        #expect(hintStrings.contains("·3"))
        #expect(noisyStrings.contains("✖9+"))
    }

    @Test("Deep rows compress indentation before it overwhelms names")
    @MainActor func deepRowsCompressIndentationBeforeItOverwhelmsNames() throws {
        let shallow = fileTreeRowView(entry: sidebarFileTreeEntry(id: 1, index: 0, depth: 2, icon: "\u{E62D}", name: "editor.ex", relPath: "lib/editor.ex"))
        let deep = fileTreeRowView(entry: sidebarFileTreeEntry(id: 2, index: 1, depth: 8, icon: "\u{E62D}", name: "very_long_component_view.ex", relPath: "lib/minga_editor/shell/traditional/very_long_component_view.ex"))

        #expect(deep.leadingPadding > shallow.leadingPadding)
        #expect(deep.leadingPadding < 8 + CGFloat(8) * 14)
    }

    @Test("Selected rows quiet indent guides")
    @MainActor func selectedRowsQuietIndentGuides() throws {
        let normal = fileTreeRowView(entry: sidebarFileTreeEntry(id: 1, index: 0, depth: 4, guides: [true, true, false, true], icon: "\u{E62D}", name: "normal.ex", relPath: "lib/normal.ex"))
        let selected = fileTreeRowView(entry: sidebarFileTreeEntry(id: 2, index: 1, isSelected: true, depth: 4, guides: [true, true, false, true], icon: "\u{E62D}", name: "selected.ex", relPath: "lib/selected.ex"))

        #expect(selected.indentGuideOpacity < normal.indentGuideOpacity)
    }

    @Test("Nested rows keep names and status badges as independent views")
    @MainActor func nestedRowsKeepNamesAndStatusBadgesAsIndependentViews() throws {
        let row = fileTreeRowView(entry: sidebarFileTreeEntry(id: 1, index: 0, isDirty: true, gitStatus: 1, diagnosticWarningCount: 1, depth: 8, guides: [true, true, false, true, false, true, true, false], icon: "\u{E62D}", name: "非常に長い_component_view.ex", relPath: "lib/minga_editor/shell/traditional/非常に長い_component_view.ex"))
        let strings = try row.environment(\.themeColors, ThemeColors()).inspect().findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }

        #expect(strings.contains("非常に長い_component_view.ex"))
        #expect(strings.contains("⚠"))
        #expect(strings.contains("●"))
        #expect(try row.environment(\.themeColors, ThemeColors()).inspect().findAll(ViewType.Shape.self).count >= 1)
    }

    @Test("Selected active and hovered rows keep status markers readable")
    @MainActor func selectedActiveAndHoveredRowsKeepStatusMarkersReadable() throws {
        let selected = fileTreeRowView(entry: sidebarFileTreeEntry(id: 1, index: 0, isSelected: true, isFocused: false, isDirty: true, gitStatus: 1, diagnosticWarningCount: 1, icon: "\u{E62D}", name: "selected.ex", relPath: "selected.ex"))
        let active = fileTreeRowView(entry: sidebarFileTreeEntry(id: 2, index: 1, isSelected: true, isFocused: true, isActive: true, isDirty: true, gitStatus: 4, diagnosticErrorCount: 1, icon: "\u{E62D}", name: "active.ex", relPath: "active.ex"))
        let hovered = fileTreeRowView(entry: sidebarFileTreeEntry(id: 3, index: 2, isDirty: true, gitStatus: 2, diagnosticInfoCount: 1, icon: "\u{E62D}", name: "hovered.ex", relPath: "hovered.ex"), isHovered: true)

        for row in [selected, active, hovered] {
            let strings = try row.environment(\.themeColors, ThemeColors()).inspect().findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }
            #expect(strings.contains("●"))
            #expect(row.accessibilityLabelText.contains("unsaved changes"))
            #expect(row.accessibilityLabelText.contains("git"))
        }
    }
}

// MARK: - ObservatoryView

@Suite("ObservatoryView Structure")
struct ObservatoryViewTests {

    @Test("Header and process rows render readable labels and metrics")
    @MainActor func headerAndRowsRenderMetrics() throws {
        let state = StructuredListState(surface: .observatory)
        let inspectAction = Wire.StructuredListControl(kind: .rowAction, label: "info.circle", actionID: "inspect", accessibilityLabel: "Inspect")
        state.update(Wire.StructuredList(
            surface: .observatory,
            placement: Wire.StructuredListPlacement.sidebar.rawValue,
            offer: 1,
            focused: true,
            flags: [],
            status: .ready,
            statusLabel: "2",
            selectedID: 0,
            currentID: 0,
            title: "BEAM Observatory",
            subtitle: "389.0 KB",
            hints: [],
            empty: nil,
            rows: [
                Wire.StructuredListRow(id: 1, parentID: 0, depth: 0, glyph: .supervisor, tone: .success, flags: [.actionable, .expandable, .expanded], title: "Minga.Application", subtitle: "Supervisor · <0.100.0>", badge: "180.0 KB", samples: [0.1, 0.2], actions: [inspectAction]),
                Wire.StructuredListRow(id: 2, parentID: 1, depth: 1, glyph: .worker, tone: .warning, flags: [.actionable], title: "MingaEditor", subtitle: "Worker · <0.101.0>", badge: "209.0 KB", samples: [0.2, 0.4], actions: [inspectAction]),
            ]
        ))

        let sut = StructuredListView(state: state, sendAction: nil, availableHeight: 600)
            .environment(\.themeColors, ThemeColors())
        let strings = try sut.inspect().findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }

        #expect(strings.contains("2"))
        #expect(strings.contains("389.0 KB"))
        #expect(strings.contains("Minga.Application"))
        #expect(strings.contains("Supervisor · <0.100.0>"))
        #expect(strings.contains("180.0 KB"))

        let buttons = try sut.inspect().findAll(ViewType.Button.self)
        let labels = buttons.compactMap { try? $0.accessibilityLabel().string() }
        #expect(labels.contains("Minga.Application, Supervisor · <0.100.0>, 180.0 KB"))
        #expect(labels.contains("MingaEditor, Worker · <0.101.0>, 209.0 KB"))
    }

    @Test("Section header rows render as headings without wrapping in a Button")
    @MainActor func sectionHeaderUsesHeadingSemanticsWithoutButton() throws {
        let state = StructuredListState(surface: .extensionSidebar)
        state.update(Wire.StructuredList(
            surface: .extensionSidebar,
            instanceID: 9,
            placement: Wire.StructuredListPlacement.sidebar.rawValue,
            offer: 1,
            focused: true,
            flags: [],
            status: .ready,
            selectedID: 0,
            currentID: 0,
            title: "Outline",
            hints: [],
            empty: nil,
            rows: [
                Wire.StructuredListRow(id: 1, flags: [.sectionHeader], title: "Functions"),
                Wire.StructuredListRow(id: 2, flags: [.actionable], title: "render/1", subtitle: "public", badge: "line 42"),
            ]
        ))

        let sut = StructuredListView(state: state, sendAction: nil, availableHeight: 600)
            .environment(\.themeColors, ThemeColors())
        let inspected = try sut.inspect()
        let buttons = inspected.findAll(ViewType.Button.self)
        let buttonLabels = buttons.compactMap { try? $0.accessibilityLabel().string() }
        #expect(!buttonLabels.contains(where: { $0.contains("Functions") }))
        #expect(buttonLabels.contains("render/1, public, line 42"))
        let texts = inspected.findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }
        #expect(texts.contains("Functions"))
    }

    @Test("Extension sidebar renders filter, toolbar, and footer controls and traverses them by keyboard")
    @MainActor func extensionSidebarFilterToolbarFooterControlsAndKeyboard() throws {
        let state = StructuredListState(surface: .extensionSidebar)
        let filter = Wire.StructuredListControl(
            kind: .filter, label: "Scope", value: "Public", actionID: "set_scope",
            accessibilityLabel: "Filter scope", flags: [.active]
        )
        let disabledFilter = Wire.StructuredListControl(
            kind: .filter, label: "Locked", value: "None", actionID: "locked_filter",
            accessibilityLabel: "Locked filter", flags: [.disabled]
        )
        let toolbar = Wire.StructuredListControl(
            kind: .toolbar, label: "Refresh", actionID: "refresh",
            accessibilityLabel: "Refresh list"
        )
        let footer = Wire.StructuredListControl(
            kind: .footer, label: "Clear", actionID: "clear",
            accessibilityLabel: "Clear items"
        )
        let disabledFooter = Wire.StructuredListControl(
            kind: .footer, label: "Export", actionID: "export",
            accessibilityLabel: "Export items", flags: [.disabled]
        )
        state.update(Wire.StructuredList(
            surface: .extensionSidebar,
            instanceID: 55,
            placement: Wire.StructuredListPlacement.sidebar.rawValue,
            offer: 77,
            focused: true,
            flags: [],
            status: .ready,
            selectedID: 0,
            currentID: 0,
            title: "Symbols",
            footerCaption: "1 item",
            hints: [],
            controls: [filter, disabledFilter, toolbar, footer, disabledFooter],
            empty: nil,
            rows: [
                Wire.StructuredListRow(id: 1, flags: [.actionable], title: "render/1")
            ]
        ))

        var received: [StructuredListView.Action] = []
        let sendAction: ViewActionHandler<StructuredListView.Action> = { action in
            received.append(action)
        }
        let guiState = GUIState()
        guiState.extensionSidebarsState.update([(list: state.list, rows: state.rows)])
        let slot = try #require(guiState.shellInput.activeSidebarSlot)
        let sut = SidebarContainer(input: guiState.shellInput, activeSlot: slot, sendAction: { action in
            if case .structuredList(let listAction) = action {
                sendAction(listAction)
            }
        }, sidebarWidth: .constant(288))
            .environment(\.themeColors, ThemeColors())
        let buttons = try sut.inspect().findAll(ViewType.Button.self)

        let filterBtn = try #require(buttons.first { (try? $0.accessibilityLabel().string()) == "Filter scope" })
        let lockedFilterBtn = try #require(buttons.first { (try? $0.accessibilityLabel().string()) == "Locked filter" })
        let toolbarBtn = try #require(buttons.first { (try? $0.accessibilityLabel().string()) == "Refresh list" })
        let footerBtn = try #require(buttons.first { (try? $0.accessibilityLabel().string()) == "Clear items" })
        let disabledFooterBtn = try #require(buttons.first { (try? $0.accessibilityLabel().string()) == "Export items" })

        #expect(try lockedFilterBtn.isDisabled())
        #expect(try disabledFooterBtn.isDisabled())
        try filterBtn.tap()
        try toolbarBtn.tap()
        try footerBtn.tap()
        #expect(received == [
            .trigger(surface: .extensionSidebar, offer: 77, actionID: "set_scope", rowID: 0),
            .trigger(surface: .extensionSidebar, offer: 77, actionID: "refresh", rowID: 0),
            .trigger(surface: .extensionSidebar, offer: 77, actionID: "clear", rowID: 0),
        ])

        received.removeAll()
        let responder = StructuredListKeyboardResponder()
        responder.configure(state: state, kind: .sidebar, focusPolicy: nil, sendAction: sendAction)
        func key(_ keyCode: UInt16, chars: String = "") throws -> NSEvent {
            try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil,
                characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: keyCode
            ))
        }
        responder.enterPanelFocus(fromEnd: false)
        responder.keyDown(with: try key(36, chars: "\r"))
        responder.keyDown(with: try key(48, chars: "\t"))
        responder.keyDown(with: try key(36, chars: "\r"))
        responder.keyDown(with: try key(48, chars: "\t"))
        responder.keyDown(with: try key(36, chars: "\r"))
        responder.keyDown(with: try key(48, chars: "\t"))
        responder.keyDown(with: try key(36, chars: "\r"))

        #expect(received == [
            .trigger(surface: .extensionSidebar, offer: 77, actionID: "set_scope", rowID: 0),
            .trigger(surface: .extensionSidebar, offer: 77, actionID: "refresh", rowID: 0),
            .trigger(surface: .extensionSidebar, offer: 77, actionID: "visit", rowID: 1),
            .trigger(surface: .extensionSidebar, offer: 77, actionID: "clear", rowID: 0),
        ])
    }

    @Test("Narrow sidebar scrolls overflowing keyboard-focused filter controls into view")
    @MainActor func narrowSidebarScrollsFocusedFilterControlIntoView() throws {
        var received: [StructuredListView.Action] = []
        let sendAction: ViewActionHandler<StructuredListView.Action> = { action in
            received.append(action)
        }
        let filters = (1...6).map { i in
            Wire.StructuredListControl(
                kind: .filter, label: "Filter \(i)", value: "Option \(i)",
                actionID: "filter_\(i)", accessibilityLabel: "Filter \(i)"
            )
        }
        let state = StructuredListState(surface: .extensionSidebar)
        state.update(Wire.StructuredList(
            surface: .extensionSidebar,
            instanceID: 56,
            placement: Wire.StructuredListPlacement.sidebar.rawValue,
            offer: 88,
            focused: true,
            flags: [],
            status: .ready,
            selectedID: 0,
            currentID: 0,
            title: "Symbols",
            hints: [],
            controls: filters,
            empty: nil,
            rows: []
        ))

        let guiState = GUIState()
        let editor = NSView(frame: NSRect(x: 180, y: 0, width: 420, height: 300))
        let policy = EditorFocusPolicy(editorView: editor, focusOwnerState: guiState.focusOwnerState)
        let host = NSHostingView(
            rootView: StructuredListView(state: state, sendAction: sendAction, availableHeight: 300)
                .environment(\.themeColors, ThemeColors())
                .environment(\.editorFocusPolicy, policy)
        )
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 300))
        host.frame = NSRect(x: 0, y: 0, width: 180, height: 300)
        container.addSubview(host)
        container.addSubview(editor)
        let window = NSWindow(contentRect: container.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = container
        window.layoutIfNeeded()
        policy.attach(to: window)
        policy.focusOwnerDidChange(.init(responder: 0, surface: 0, windowID: 1, generation: 1))

        #expect(policy.cycleNativePanelFocus(reverse: true))
        let responder = try #require(window.firstResponder as? StructuredListKeyboardResponder)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        #expect(state.focusedKeyboardTarget?.stableID == "filter:filter_6")
        #expect(state.lastScrolledControlID == "filter:filter_6")

        let ret = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil,
            characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
        ))
        responder.keyDown(with: ret)
        #expect(received == [
            .trigger(surface: .extensionSidebar, offer: 88, actionID: "filter_6", rowID: 0),
        ])
    }

    @Test("Extension sidebar distinguishes currentID from selectedID visually and accessibly")
    @MainActor func extensionSidebarDistinguishesCurrentFromSelected() throws {
        let row1 = Wire.StructuredListRow(id: 1, flags: [.actionable], title: "Alpha")
        let row2 = Wire.StructuredListRow(id: 2, flags: [.actionable], title: "Beta")
        #expect(StructuredListView.rowAccessibleLabel(row1, isCurrent: false) == "Alpha")
        #expect(StructuredListView.rowAccessibleLabel(row2, isCurrent: true) == "Beta, current")

        let state = StructuredListState(surface: .extensionSidebar)
        state.update(Wire.StructuredList(
            surface: .extensionSidebar,
            instanceID: 77,
            placement: Wire.StructuredListPlacement.sidebar.rawValue,
            offer: 95,
            focused: true,
            flags: [],
            status: .ready,
            selectedID: 1,
            currentID: 2,
            title: "Outline",
            hints: [],
            controls: [],
            empty: nil,
            rows: [row1, row2]
        ))

        let sut = StructuredListView(state: state, sendAction: { _ in }, availableHeight: 320)
            .environment(\.themeColors, ThemeColors())
        let buttons = try sut.inspect().findAll(ViewType.Button.self)
        let alphaButton = try #require(buttons.first { (try? $0.accessibilityLabel().string()) == "Alpha" })
        let betaButton = try #require(buttons.first { (try? $0.accessibilityLabel().string()) == "Beta, current" })

        let alphaText = try alphaButton.find(ViewInspectorQuery.text)
        let betaText = try betaButton.find(ViewInspectorQuery.text)
        #expect(try alphaText.attributes().font() == Typography.font(.body, weight: .regular))
        #expect(try betaText.attributes().font() == Typography.font(.body, weight: .regular))
        // Current row (Beta) renders a leading focus edge bar on its card while selected row (Alpha) renders a card border.
        let allShapes = try sut.inspect().findAll(ViewType.Shape.self)
        #expect(allShapes.count >= 2)
    }

    @Test("Extension sidebar renders diff stats, remote host icon, and expandable Earlier section header")
    @MainActor func extensionSidebarDenseMetadataAndExpandableTimeBucket() throws {
        let state = StructuredListState(surface: .extensionSidebar)
        let earlierHeader = Wire.StructuredListRow(
            id: 10,
            flags: [.sectionHeader, .expandable],
            title: "Earlier",
            meta: "6"
        )
        let remoteRow = Wire.StructuredListRow(
            id: 11,
            glyph: .agentSession,
            tone: .info,
            flags: [.actionable],
            icon: "server.rack",
            title: "Benchmark parse",
            subtitle: "on basement · +84 −12",
            meta: "18m"
        )
        state.update(Wire.StructuredList(
            surface: .extensionSidebar,
            instanceID: 88,
            placement: Wire.StructuredListPlacement.sidebar.rawValue,
            offer: 99,
            focused: true,
            flags: [],
            status: .ready,
            selectedID: 0,
            currentID: 0,
            title: "Sessions",
            hints: [],
            controls: [],
            empty: nil,
            rows: [remoteRow, earlierHeader]
        ))

        var received: [StructuredListView.Action] = []
        let sut = StructuredListView(state: state, sendAction: { received.append($0) }, availableHeight: 400)
            .environment(\.themeColors, ThemeColors())
        let inspected = try sut.inspect()
        let texts = inspected.findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }
        #expect(texts.contains("on basement"))
        #expect(texts.contains("+84"))
        #expect(texts.contains("−12"))
        #expect(texts.contains("6"))

        let buttons = inspected.findAll(ViewType.Button.self)
        let toggleEarlier = try #require(buttons.first { (try? $0.accessibilityLabel().string()) == "Expand Earlier" })
        try toggleEarlier.tap()
        #expect(received == [
            .trigger(surface: .extensionSidebar, offer: 99, actionID: "toggle", rowID: 10),
        ])
    }

    @Test("Extension sidebar renders non-empty row meta and includes it in the accessible label")
    @MainActor func extensionSidebarRendersRowMetaAndIncludesAccessibleLabel() throws {
        let withMeta = Wire.StructuredListRow(
            id: 1,
            flags: [.actionable],
            title: "file.ex",
            subtitle: "lib/",
            badge: "M",
            meta: "+2 -1"
        )
        let withoutMeta = Wire.StructuredListRow(
            id: 2,
            flags: [.actionable],
            title: "clean.ex",
            subtitle: "lib/",
            meta: ""
        )

        #expect(StructuredListView.rowAccessibleLabel(withMeta) == "file.ex, lib/, M, +2 -1")
        #expect(StructuredListView.rowAccessibleLabel(withMeta, isCurrent: true) == "file.ex, lib/, M, +2 -1, current")
        #expect(StructuredListView.rowAccessibleLabel(withoutMeta) == "clean.ex, lib/")

        let state = StructuredListState(surface: .extensionSidebar)
        state.update(Wire.StructuredList(
            surface: .extensionSidebar,
            instanceID: 78,
            placement: Wire.StructuredListPlacement.sidebar.rawValue,
            offer: 96,
            focused: true,
            flags: [],
            status: .ready,
            selectedID: 0,
            currentID: 0,
            title: "Changes",
            hints: [],
            controls: [],
            empty: nil,
            rows: [withMeta, withoutMeta]
        ))

        let sut = StructuredListView(state: state, sendAction: { _ in }, availableHeight: 320)
            .environment(\.themeColors, ThemeColors())
        let texts = try sut.inspect().findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }
        #expect(texts.contains("+2 -1"))
    }

    @Test("extension approval actions split on one row when wide and wrap inside bounds when narrow")
    @MainActor func extensionApprovalActionsWrapWhenNarrow() throws {
        func renderFrames(sidebarWidth: CGFloat) -> [String: CGRect] {
            let contentWidth = max(0, sidebarWidth - 8 - 24 - 26)
            let layout = ExtensionApprovalActionsLayout(
                horizontalSpacing: Spacing.sm,
                verticalSpacing: Spacing.xs,
                leadingCount: 2
            ) {
                Text("Allow once y")
                    .font(Typography.font(.body, weight: .medium))
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, Spacing.md)
                    .frame(height: 24)
                Text("Diff =")
                    .font(Typography.font(.body, weight: .medium))
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, Spacing.md)
                    .frame(height: 24)
                Text("Deny n")
                    .font(Typography.font(.body, weight: .medium))
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, Spacing.md)
                    .frame(height: 24)
            }
            .frame(width: contentWidth, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)

            let host = NSHostingView(rootView: layout)
            let size = host.fittingSize
            host.frame = CGRect(origin: .zero, size: size)
            host.layoutSubtreeIfNeeded()

            return ["host": CGRect(origin: .zero, size: size), "limit": CGRect(x: 0, y: 0, width: contentWidth, height: 0)]
        }

        let wide = renderFrames(sidebarWidth: 288)
        let medium = renderFrames(sidebarWidth: 240)
        let narrow = renderFrames(sidebarWidth: 180)

        let wideHost = try #require(wide["host"])
        let mediumHost = try #require(medium["host"])
        let narrowHost = try #require(narrow["host"])
        let mediumLimit = try #require(medium["limit"]).width
        let narrowLimit = try #require(narrow["limit"]).width

        #expect(wideHost.height <= 26)
        #expect(mediumHost.width <= mediumLimit + 0.5)
        #expect(mediumHost.height > wideHost.height)
        #expect(narrowHost.width <= narrowLimit + 0.5)
        #expect(narrowHost.height > wideHost.height)
    }

    @Test("extension sidebar header offers keyless Close without turning a passive hint into a control")
    @MainActor func extensionSidebarHeaderKeepsCloseHintWithToolbar() throws {
        var emitted: [StructuredListView.Action] = []
        let state = StructuredListState(surface: .extensionSidebar)
        state.update(Wire.StructuredList(
            surface: .extensionSidebar,
            instanceID: 42,
            placement: Wire.StructuredListPlacement.sidebar.rawValue,
            offer: 7,
            focused: true,
            flags: [],
            status: .ready,
            selectedID: 0,
            currentID: 0,
            title: "Custom",
            hints: [
                Wire.StructuredListHint(key: "", label: "Close", actionID: "close", accessibilityLabel: "Close sidebar"),
                Wire.StructuredListHint(key: "r", label: "Refresh", actionID: "refresh", accessibilityLabel: "Refresh list"),
                Wire.StructuredListHint(key: "", label: "Passive hint", actionID: "", accessibilityLabel: "Passive hint"),
            ],
            controls: [
                Wire.StructuredListControl(kind: .toolbar, key: "r", label: "Refresh", value: "", actionID: "refresh", accessibilityLabel: "Refresh list", tone: .none, flags: []),
            ],
            empty: nil,
            rows: []
        ))

        let targets = StructuredListView.keyboardTargets(for: state.list, rows: state.rows)
        #expect(targets.filter { $0.actionID == "refresh" }.count == 1)
        #expect(targets.filter { $0.actionID == "close" }.count == 1)
        #expect(!targets.contains { $0.actionID.isEmpty })

        let header = StructuredListSidebarHeader(state: state, leadingPadding: Spacing.md, sendAction: { emitted.append($0) })
            .environment(\.themeColors, ThemeColors())
        let buttons = try header.inspect().findAll(ViewType.Button.self)
        let labels = buttons.compactMap { try? $0.accessibilityLabel().string() }
        #expect(labels == ["Refresh list", "Close sidebar"])
        let close = try #require(buttons.first { (try? $0.accessibilityLabel().string()) == "Close sidebar" })
        let images = try close.labelView().findAll(ViewType.Image.self)
        #expect(images.contains { (try? $0.actualImage().name()) == "xmark" })
        try close.tap()
        #expect(emitted == [.trigger(surface: .extensionSidebar, offer: 7, actionID: "close", rowID: 0)])
    }

    @Test("extension Source Control sidebar preserves custom toolbar labels, actions, total count, and section counts")
    @MainActor func extensionSidebarSourceControlKeepsLabelsAndCounts() throws {
        var emitted: [StructuredListView.Action] = []
        let state = StructuredListState(surface: .extensionSidebar)
        state.update(Wire.StructuredList(
            surface: .extensionSidebar,
            instanceID: 77,
            placement: Wire.StructuredListPlacement.sidebar.rawValue,
            offer: 12,
            focused: true,
            flags: [],
            status: .ready,
            statusLabel: "5",
            selectedID: 0,
            currentID: 0,
            title: "Source Control",
            subtitle: "Changes",
            hints: [
                Wire.StructuredListHint(key: "q", label: "Close", actionID: "close", accessibilityLabel: "Close Source Control"),
            ],
            controls: [
                Wire.StructuredListControl(kind: .toolbar, key: "", label: "Stage All", value: "", actionID: "stage_all", accessibilityLabel: "Stage All", tone: .none, flags: []),
                Wire.StructuredListControl(kind: .toolbar, key: "", label: "Unstage All", value: "", actionID: "unstage_all", accessibilityLabel: "Unstage All", tone: .none, flags: []),
                Wire.StructuredListControl(kind: .toolbar, key: "r", label: "Refresh", value: "", actionID: "refresh", accessibilityLabel: "Refresh", tone: .none, flags: []),
            ],
            empty: nil,
            rows: [
                Wire.StructuredListRow(id: 1, parentID: 0, depth: 0, flags: [.sectionHeader], title: "Staged Changes", badge: "2"),
                Wire.StructuredListRow(id: 2, parentID: 1, depth: 1, flags: [.actionable], title: "staged.ex"),
                Wire.StructuredListRow(id: 3, parentID: 0, depth: 0, flags: [.sectionHeader], title: "Changes", badge: "3"),
                Wire.StructuredListRow(id: 4, parentID: 3, depth: 1, flags: [.actionable], title: "dirty.ex"),
            ]
        ))

        let header = StructuredListSidebarHeader(state: state, leadingPadding: Spacing.md, sendAction: { emitted.append($0) })
            .environment(\.themeColors, ThemeColors())
        let headerButtons = try header.inspect().findAll(ViewType.Button.self)
        let headerLabels = headerButtons.compactMap { try? $0.accessibilityLabel().string() }
        #expect(headerLabels == ["Refresh", "Close Source Control"])
        let headerImages = try header.inspect().findAll(ViewType.Image.self).compactMap { try? $0.actualImage().name() }
        #expect(!headerImages.contains("ellipsis"))

        let body = StructuredListView(state: state, sendAction: { emitted.append($0) }, availableHeight: 400)
            .environment(\.themeColors, ThemeColors())
        let texts = try body.inspect().findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }
        #expect(texts.contains("Stage All"))
        #expect(texts.contains("Unstage All"))
        #expect(texts.contains("5"))
        #expect(texts.contains("2"))
        #expect(texts.contains("3"))

        let buttons = try body.inspect().findAll(ViewType.Button.self)
        let stageAll = try #require(buttons.first { (try? $0.accessibilityLabel().string()) == "Stage All" })
        let unstageAll = try #require(buttons.first { (try? $0.accessibilityLabel().string()) == "Unstage All" })
        try stageAll.tap()
        try unstageAll.tap()
        #expect(emitted == [
            .trigger(surface: .extensionSidebar, offer: 12, actionID: "stage_all", rowID: 0),
            .trigger(surface: .extensionSidebar, offer: 12, actionID: "unstage_all", rowID: 0),
        ])
    }
}

@MainActor
private func fileTreeRowView(entry: FileTreeEntry, isHovered: Bool = false, isDropTarget: Bool = false) -> FileTreeRowView {
    FileTreeRowView(
        entry: entry,
        rowHeight: FileTreeView.rowHeight,
        indentWidth: 14,
        chevronWidth: 14,
        isHovered: isHovered,
        isDropTarget: isDropTarget,
        animDuration: 0,
        onActivate: {},
        onEditCommit: { _ in },
        onEditCancel: {}
    )
}

@MainActor
private func sidebarFileTreeEntry(
    id: UInt32,
    index: Int,
    isDir: Bool = false,
    isExpanded: Bool = false,
    isSelected: Bool = false,
    isFocused: Bool = false,
    isActive: Bool = false,
    isDirty: Bool = false,
    gitStatus: UInt8 = 0,
    diagnosticErrorCount: UInt16 = 0,
    diagnosticWarningCount: UInt16 = 0,
    diagnosticInfoCount: UInt16 = 0,
    diagnosticHintCount: UInt16 = 0,
    isEditing: Bool = false,
    editingType: UInt8 = 0xFF,
    editingText: String = "",
    depth: Int = 0,
    guides: [Bool] = [],
    icon: String,
    name: String,
    relPath: String,
    path: String? = nil
) -> FileTreeEntry {
    FileTreeEntry(id: relPath, pathHash: id, index: index, isDir: isDir, isExpanded: isExpanded, isSelected: isSelected,
                  isFocused: isFocused, isActive: isActive, isDirty: isDirty, isEditing: isEditing,
                  isLastChild: false, depth: depth, gitStatus: gitStatus, diagnosticErrorCount: diagnosticErrorCount,
                  diagnosticWarningCount: diagnosticWarningCount, diagnosticInfoCount: diagnosticInfoCount, diagnosticHintCount: diagnosticHintCount,
                  guides: guides, icon: icon,
                  iconColor: Color(red: 0x6D / 255, green: 0x80 / 255, blue: 0x86 / 255),
                  name: name, relPath: relPath, path: path ?? relPath,
                  editingType: editingType, editingText: editingText)
}

