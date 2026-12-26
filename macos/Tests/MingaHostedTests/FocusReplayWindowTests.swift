import AppKit
import ApplicationServices
import Foundation
import SwiftUI
import Testing
import MingaCore
import MingaProtocol
@testable import MingaUI

/// Uses production ContentView, EditorNSView and all three registered native
/// fields. No accessibility permission, signed release app or synthetic fields.
@Suite("Focus corpus in a production window", .serialized)
@MainActor
struct FocusReplayWindowTests {
    @Test("focus scenarios are enumerated for both consumers")
    func corpusIsEnumerated() {
        let entries = ConformanceCorpus.loadIndex().filter { $0.category == "focus" && $0.go }
        #expect(Set(entries.map(\.name)) == [
            "picker_open_close", "search_open_close", "rename_confirm", "rename_cancel",
            "agent_toggle", "reattach_keyframe", "hover_and_empty"
        ])
        #expect(entries.allSatisfy { $0.swift && $0.go })
    }

    @Test("same shared frames establish responder and AX identity", arguments: conformanceSwiftEntries.filter { $0.category == "focus" && $0.go })
    func replay(_ entry: ConformanceIndexEntry) async throws {
        let application = try await FocusTestApplicationScope(entry.name)
        defer { application.close() }
        var context = try FocusReplayWindowContext()
        defer { context.close() }
        try await context.waitUntilAttached()

        for (index, step) in try ConformanceCorpus.loadSteps(entry.file).enumerated() {
            if step["reset_frontend"] as? Bool == true {
                context.close()
                context = try FocusReplayWindowContext()
                #expect(context.gui.focusOwnerState.decodedOwner == nil)
                #expect(context.editor.focusPolicy.decodedOwner == nil)
                try await context.waitUntilAttached()
            }
            let gui = context.gui
            let dispatcher = context.dispatcher
            let editor = context.editor
            let host = context.host
            let window = context.window
            let encoded = try #require(step["payload_base64"] as? String)
            let payload = try #require(Data(base64Encoded: encoded))
            context.dispatchRecorded(payload)
            let snapshot = try #require(dispatcher.committedEditorSnapshot)
            dispatcher.promoteVisibleEditorSnapshot(snapshot)
            if !context.firstFrameRendered {
                context.firstFrameRendered = true
                editor.focusPolicy.firstFrameDidRender()
                // MingaApp requests presentation focus after dismissing its first-frame overlay.
                // Reproduce that startup event once after attachment, rather than repairing focus while polling.
                let requested = editor.focusPolicy.requestPresentationFocus()
                print("[Focus \(entry.name) step \(index)] presentationRequested=\(requested) \(application.diagnostics)")
            }
            let expect = try #require(step["expect"] as? [String: Any])
            let target = try #require(expect["focus_target"] as? [String: Any])
            ConformanceCorpus.assertFocusTarget(expect, gui: gui, index: index, name: entry.name)
            let kind = try #require(target["responder"] as? String)
            let observation = "\(entry.name) step \(index)"
            let responder = try await settle(kind: kind, editor: editor, host: host, window: window, application: application, observation: "\(observation) committed")
            try assertIdentity(responder, kind: kind, editor: editor, window: window, observation: "\(observation) committed")

            // Explicit lifecycle replay is separate from observing the frame's
            // production registration/update hooks establish focus above.
            editor.focusPolicy.beginNativeModal()
            editor.focusPolicy.beginNativeModal()
            window.endEditing(for: responder)
            try #require(window.makeFirstResponder(nil))
            editor.focusPolicy.pointerReturnedToEditor()
            #expect(!hasFocus(responder, in: window))
            editor.focusPolicy.endNativeModalAndRestore()
            #expect(!hasFocus(responder, in: window), "Nested modal must still suspend application")
            editor.focusPolicy.endNativeModalAndRestore()
            editor.focusPolicy.windowDidBecomeKey()
            editor.focusPolicy.pointerReturnedToEditor()
            editor.focusPolicy.fileDropDidComplete()
            _ = try await settle(kind: kind, editor: editor, host: host, window: window, application: application, observation: "\(observation) restored")
            try assertIdentity(responder, kind: kind, editor: editor, window: window, observation: "\(observation) restored")
        }
    }

    @Test("A picker field attached after the registration reclaim still acquires committed focus")
    func latePickerAttachment() async throws {
        let application = try await FocusTestApplicationScope("late_picker_attachment")
        defer { application.close() }
        let context = try FocusReplayWindowContext()
        defer { context.close() }
        try await context.waitUntilAttached()

        let editor = context.editor
        let policy = editor.focusPolicy
        let steps = try ConformanceCorpus.loadSteps("focus/picker_open_close.json")
        let initial = try #require(steps.first?["payload_base64"] as? String)
        context.dispatchRecorded(try #require(Data(base64Encoded: initial)))
        context.dispatcher.promoteVisibleEditorSnapshot(try #require(context.dispatcher.committedEditorSnapshot))
        policy.firstFrameDidRender()
        _ = policy.requestPresentationFocus()
        _ = try await settle(kind: "editor_view", editor: editor, host: context.host, window: context.window,
                             application: application, observation: "before delayed field")

        // Production picker field and coordinator, registered while still
        // outside the window just as NSViewRepresentable.makeNSView does.
        let style = InlineEditFieldStyle(textColor: .primary, selectionBackgroundColor: .accentColor,
                                         selectionForegroundColor: .primary, insertionPointColor: .accentColor)
        let coordinator = PickerQueryField.Coordinator(sendAction: { _ in }, style: style)
        let field = PickerNSTextField(frame: CGRect(x: 20, y: 20, width: 240, height: 24))
        field.isEditable = true
        field.isSelectable = true
        field.delegate = coordinator
        defer {
            policy.unregister(field, as: .pickerQuery)
            field.removeFromSuperview()
        }
        coordinator.reconcileFocusPolicy(policy, field: field)
        policy.focusOwnerDidChange(.init(responder: 1, surface: 8, windowID: 1, generation: 3))
        await policy.deferredReclaimSettled()
        try #require(field.window == nil)
        try #require(policy.pendingOwnerApply)
        try #require(hasFocus(editor, in: context.window))

        // No new BEAM commit, window resize, or test-driven policy retry:
        // attaching the registered native field itself must settle focus.
        context.host.addSubview(field)
        await policy.deferredReclaimSettled()
        try #require(field.window === context.window)
        #expect(hasFocus(field, in: context.window))
        #expect(!policy.pendingOwnerApply)
    }

    enum CoveredDrawer: CaseIterable, Sendable {
        case tasks, diagnostics, quickfix
    }

    @Test("A switcher commit mounts one query above the modeline and restores the covered reading position",
          arguments: CoveredDrawer.allCases)
    func switcherDrawerFocusAndPlacement(_ covered: CoveredDrawer) async throws {
        let application = try await FocusTestApplicationScope("switcher_drawer_\(covered)")
        defer { application.close() }
        let recorder = AnatomyPartRecorder()
        let context = try FocusReplayWindowContext(anatomyPartRecorder: recorder)
        defer { context.close() }
        try await context.waitUntilAttached()
        let dispatcher = context.dispatcher
        let editor = context.editor
        let window = context.window
        let host = context.host

        // Start with the same real editor keyframe the shared focus corpus uses.
        let steps = try ConformanceCorpus.loadSteps("focus/picker_open_close.json")
        let initial = try #require(steps.first?["payload_base64"] as? String)
        context.dispatchRecorded(try #require(Data(base64Encoded: initial)))
        dispatcher.promoteVisibleEditorSnapshot(try #require(dispatcher.committedEditorSnapshot))
        editor.focusPolicy.firstFrameDidRender()
        _ = editor.focusPolicy.requestPresentationFocus()

        let title: String
        // The shared Rust core owns the tasks drawer, so its frames reach the core as bytes; the other drawers are Swift commands.
        struct DrawerFrame {
            var commands: [FrameCommand] = []
            var chrome = Data()
        }
        let hidden: DrawerFrame
        switch covered {
        case .tasks:
            title = "Minga Tasks"
            hidden = DrawerFrame(chrome: CoreFrameHarness.tasksDrawer(.hidden))
            context.gui.tasksDrawerState.resizePresentation(to: 0.6)
        case .diagnostics:
            title = "Diagnostics"
            hidden = DrawerFrame(chrome: CoreFrameHarness.structuredList(.hidden(surface: .diagnostics)))
        case .quickfix:
            title = "Quickfix"
            hidden = DrawerFrame(chrome: CoreFrameHarness.structuredList(.hidden(surface: .quickfix)))
        }
        func drawerCommand(selected: Int) -> DrawerFrame {
            switch covered {
            case .tasks:
                let taskRows: [Wire.TasksDrawer.Row] = (1...80).map { (index: Int) -> Wire.TasksDrawer.Row in
                    Wire.TasksDrawer.Row(
                        id: "task-\(index)", depth: 0, isLastChild: false, isSelected: index == selected,
                        state: .working, title: "Task \(index)", words: "Working",
                        age: "1m", detail: [], actions: []
                    )
                }
                return DrawerFrame(chrome: CoreFrameHarness.tasksDrawer(.init(
                    visible: true, focused: true, name: "*minga-tasks*", title: title, note: "",
                    counts: [(.working, 80)], hints: [],
                    rows: taskRows
                )))
            case .diagnostics:
                let diagRows: [Wire.StructuredListRow] = (1...80).map { (index: Int) -> Wire.StructuredListRow in
                    Wire.StructuredListRow(
                        id: UInt64(index), glyph: .error, tone: .error, flags: [.tinted, .edgeMark],
                        title: "Diagnostic \(index)", badge: "test", meta: "\(index):1"
                    )
                }
                return DrawerFrame(chrome: CoreFrameHarness.structuredList(.init(
                    surface: .diagnostics, offer: 41, focused: true, flags: [.requiresFocusForHitTesting],
                    selectedID: UInt64(selected), currentID: 0, title: title,
                    hints: [], empty: nil, rows: diagRows
                )))
            case .quickfix:
                let qfRows: [Wire.StructuredListRow] = (1...80).map { (index: Int) -> Wire.StructuredListRow in
                    Wire.StructuredListRow(
                        id: UInt64(index), glyph: .none, tone: .accent, flags: [.titleAccent, .titleTruncateHead],
                        title: "file.txt:\(index)", subtitle: "Match \(index)"
                    )
                }
                return DrawerFrame(chrome: CoreFrameHarness.structuredList(.init(
                    surface: .quickfix, offer: 42, focused: true, flags: [.selectionOnlyWhenFocused, .showCurrentArrow],
                    selectedID: UInt64(selected), currentID: 1, title: title,
                    hints: [], empty: nil, rows: qfRows
                )))
            }
        }
        func selectedID() -> Int? {
            switch covered {
            case .tasks:
                return context.gui.tasksDrawerState.drawer.rows.firstIndex(where: \.isSelected).map { $0 + 1 }
            case .diagnostics: return Int(context.gui.diagnosticsDrawerState.list.selectedID)
            case .quickfix: return Int(context.gui.quickfixDrawerState.list.selectedID)
            }
        }
        let editorOwner = Wire.FocusOwner(responder: 0, surface: 0, windowID: 1, generation: 0)
        let pickerOwner = Wire.FocusOwner(responder: 1, surface: 8, windowID: 1, generation: 3)
        func commit(_ sequence: UInt32, _ drawer: DrawerFrame, focus: Wire.FocusOwner, chrome: Data = Data()) throws {
            context.commit(frameSeq: sequence, drawer.commands, focus: focus, chrome: drawer.chrome + chrome)
            dispatcher.promoteVisibleEditorSnapshot(try #require(dispatcher.committedEditorSnapshot))
        }
        func settlePart(_ name: String, text: String? = nil) async throws -> AnatomyPartFrame {
            for _ in 0..<100 {
                if let part = recorder.frames.first(where: { $0.name == name && (text == nil || $0.text == text) }) {
                    return part
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            return try #require(recorder.frames.first { $0.name == name && (text == nil || $0.text == text) })
        }
        func scrollView(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView, let document = scroll.documentView,
               document.bounds.height > scroll.contentView.bounds.height { return scroll }
            return view.subviews.lazy.compactMap { scrollView(in: $0) }.first
        }
        func distance(_ scroll: NSScrollView) -> CGFloat {
            scroll.contentView.bounds.origin.y + scroll.contentInsets.top
        }
        func settleScroll(where predicate: (NSScrollView) -> Bool) async throws -> NSScrollView {
            for _ in 0..<100 {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                if let scroll = scrollView(in: host), predicate(scroll) { return scroll }
                try await Task.sleep(for: .milliseconds(10))
            }
            let scroll = try #require(scrollView(in: host), "The mounted drawer must have a native scroll view")
            try #require(predicate(scroll), "Drawer scroll did not settle: offset=\(distance(scroll))")
            return scroll
        }
        // A mounted scroll view can first expose the selected row before the
        // programmatic reveal and its native layout finish. Wait for the actual
        // clip and document geometry to agree across presented layout turns.
        func settledAt(_ predicate: (NSScrollView) -> Bool) async throws -> NSScrollView {
            var previous: (CGRect, CGSize)?
            var stable = 0
            return try await settleScroll { scroll in
                let clip = scroll.contentView.bounds
                let document = scroll.documentView?.bounds.size ?? .zero
                if predicate(scroll), previous?.0 == clip, previous?.1 == document {
                    stable += 1
                } else {
                    stable = 0
                }
                previous = (clip, document)
                return stable >= 2
            }
        }
        func wheelTo(_ offset: CGFloat, from scroll: NSScrollView) async throws {
            let delta = Int32((offset - distance(scroll)).rounded())
            try #require(delta != 0)
            let wheel = try #require(CGEvent(
                scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -delta, wheel2: 0, wheel3: 0
            ))
            scroll.scrollWheel(with: try #require(NSEvent(cgEvent: wheel)))
            _ = try await settleScroll { abs(distance($0) - offset) <= 0.5 }
        }

        func rowTitle(_ index: Int) -> String {
            switch covered {
            case .tasks: "Task \(index)"
            case .diagnostics: "Diagnostic \(index)"
            case .quickfix: "file.txt:\(index)"
            }
        }
        func waitForVisibleRow(_ index: Int, in drawer: AnatomyPartFrame) async throws {
            let rowTitle = rowTitle(index)
            func isVisible() -> Bool {
                recorder.frames.contains {
                    $0.name == "listRow.title" && $0.text == rowTitle && drawer.frame.contains($0.frame)
                }
            }
            for _ in 0..<100 {
                if isVisible() { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(isVisible(), "\(rowTitle) did not appear inside the drawer")
        }

        let scrolledRow = 30
        let selectedAfterWheelRow = 31

        try commit(2, drawerCommand(selected: 25), focus: editorOwner)
        _ = try await settlePart("drawer.title", text: title)
        let originalDrawer = try await settlePart("drawer")
        _ = try await settlePart("listRow.selection", text: rowTitle(25))
        let originalScroll = try await settledAt { distance($0) > 0 }
        try await waitForVisibleRow(25, in: originalDrawer)
        // Move the real clip view by wheel, not by selecting another task or result.
        // A non-row-aligned offset detects restorations that remember only the first row.
        let readingOffset: CGFloat = 917
        try await wheelTo(readingOffset, from: originalScroll)
        #expect(selectedID() == 25)
        // Let the scrolled row layout and geometry observation complete before the cover commit.
        try await waitForVisibleRow(scrolledRow, in: originalDrawer)

        let items: [Wire.PickerItem] = [
            .init(iconColor: 0, flags: 0, label: "settings.txt", description: "apps/api/config", annotation: "unsaved",
                  matchPositions: [], activationID: 17, group: "Changed"),
            .init(iconColor: 0, flags: 0, label: "settings.txt", description: "apps/web/config", annotation: "2 min",
                  matchPositions: [], activationID: 82, group: "Recent")
        ]
        func switcher(query: String, selected: UInt16) -> Data {
            CoreFrameHarness.picker(.init(
                selectedIndex: selected, filteredCount: 2, totalCount: 2, title: "Find file", query: query, items: items,
                queryGeneration: 3, activationGeneration: 7, hints: [.init(keys: "⌃T", word: "pin")], presentation: .switcher
            ))
        }
        try commit(3, hidden, focus: pickerOwner, chrome: switcher(query: "", selected: 1))
        let field = try await settle(kind: "picker_query", editor: editor, host: host, window: window,
                                     application: application, observation: "switcher opened")
        let switcherTitle = try await settlePart("drawer.title", text: "Find file ›")
        let drawer = try await settlePart("drawer")
        let modeline = try await settlePart("modeline")
        let web = try await settlePart("listRow.meta", text: "apps/web/config")
        #expect(abs(drawer.frame.maxY - modeline.frame.minY) <= 2)
        #expect(drawer.frame.contains(switcherTitle.frame))
        #expect(drawer.frame.contains(web.frame))
        #expect(editor.convert(editor.bounds, to: nil).minY >= drawer.frame.height + modeline.frame.height - 2)
        if covered == .tasks {
            #expect(drawer.frame.height < originalDrawer.frame.height)
        }
        #expect(recorder.frames.filter { $0.name == "drawer.title" }.compactMap(\.text) == ["Find file ›"])
        #expect(nativeFields(in: host).filter { $0.accessibilityIdentifier() == "minga.picker.query" }.count == 1)

        // A new query commit changes rows in place, rather than remounting a second field or taking editor focus.
        try commit(4, DrawerFrame(), focus: pickerOwner, chrome: switcher(query: "settings", selected: 1))
        let updated = try await settle(kind: "picker_query", editor: editor, host: host, window: window,
                                       application: application, observation: "switcher query changed")
        #expect(updated === field)
        #expect(context.gui.pickerState.items[1].activation.activationID == 82)

        // Escape's commit uncovers the identical list, selection, local reading position and height.
        try commit(5, drawerCommand(selected: 25), focus: editorOwner, chrome: CoreFrameHarness.picker(nil))
        _ = try await settle(kind: "editor_view", editor: editor, host: host, window: window,
                             application: application, observation: "switcher dismissed")
        _ = try await settlePart("drawer.title", text: title)
        let restoredScroll = try await settledAt { abs(distance($0) - readingOffset) <= 0.5 }
        let restoredDrawer = try await settlePart("drawer")
        #expect(abs(restoredDrawer.frame.height - originalDrawer.frame.height) <= 2)
        #expect(selectedID() == 25)
        try await waitForVisibleRow(scrolledRow, in: restoredDrawer)
        #expect(nativeFields(in: host).allSatisfy { $0.accessibilityIdentifier() != "minga.picker.query" })

        // Reproduce the actual wheel-then-selection path. The BEAM changes its
        // selection to a fully visible row, so the native geometry need not change.
        let selectionReadingOffset: CGFloat = 941
        try await wheelTo(selectionReadingOffset, from: restoredScroll)
        try await waitForVisibleRow(selectedAfterWheelRow, in: restoredDrawer)
        try commit(6, drawerCommand(selected: selectedAfterWheelRow), focus: editorOwner)
        _ = try await settlePart("listRow.selection", text: rowTitle(selectedAfterWheelRow))
        _ = try await settleScroll { abs(distance($0) - selectionReadingOffset) <= 0.5 }
        #expect(selectedID() == selectedAfterWheelRow)
        try commit(7, hidden, focus: pickerOwner, chrome: switcher(query: "", selected: 1))
        _ = try await settle(kind: "picker_query", editor: editor, host: host, window: window,
                             application: application, observation: "switcher covers visible selection")
        try commit(8, drawerCommand(selected: selectedAfterWheelRow), focus: editorOwner, chrome: CoreFrameHarness.picker(nil))
        _ = try await settle(kind: "editor_view", editor: editor, host: host, window: window,
                             application: application, observation: "switcher restores visible selection")
        _ = try await settlePart("listRow.selection", text: rowTitle(selectedAfterWheelRow))
        _ = try await settleScroll { abs(distance($0) - selectionReadingOffset) <= 0.5 }
        #expect(selectedID() == selectedAfterWheelRow)

        // A subsequent committed selection still takes precedence over the local reading position.
        try commit(9, drawerCommand(selected: 80), focus: editorOwner)
        _ = try await settleScroll { distance($0) > selectionReadingOffset + 300 }
        #expect(selectedID() == 80)
    }

    @Test("Onboarding Appearance supports Tab traversal, native font-field handoff, reopen font reporting, and accessibility scoping")
    func onboardingAppearanceKeyboardReopenAndAccessibility() async throws {
        let application = try await FocusTestApplicationScope("onboarding_appearance_a11y_keyboard")
        defer { application.close() }
        // SwiftUI builds AccessibilityNode trees only once the process asks for accessibility.
        _ = AXUIElementSetAttributeValue(
            AXUIElementCreateApplication(getpid()),
            "AXManualAccessibility" as CFString,
            kCFBooleanTrue
        )
        let actions = RecordedOutboundActions()
        let context = try FocusReplayWindowContext(onOutboundAction: { action in
            actions.append(action)
        })
        defer { context.close() }
        try await context.waitUntilAttached()

        let editor = context.editor
        let host = context.host
        let window = context.window
        let gui = context.gui

        let steps = try ConformanceCorpus.loadSteps("focus/picker_open_close.json")
        let initial = try #require(steps.first?["payload_base64"] as? String)
        context.dispatchRecorded(try #require(Data(base64Encoded: initial)))
        context.dispatcher.promoteVisibleEditorSnapshot(try #require(context.dispatcher.committedEditorSnapshot))
        editor.focusPolicy.firstFrameDidRender()
        _ = editor.focusPolicy.requestPresentationFocus()
        _ = try await settle(kind: "editor_view", editor: editor, host: host, window: window,
                             application: application, observation: "initial editor focus")

        func fontReportCount() -> Int {
            actions.snapshot().filter {
                if case .surfaceActionPayload(surface: .singleton(.onboarding), offer: Wire.SurfaceID.singletonOffer, actionID: "set_available_fonts", rowID: 0, auxID: 0, payload: _) = $0 { return true }
                return false
            }.count
        }

        func sendKey(keyCode: UInt16, chars: String, shift: Bool = false) {
            let flags: NSEvent.ModifierFlags = shift ? [.shift] : []
            if let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: window.windowNumber, context: nil,
                characters: chars, charactersIgnoringModifiers: chars,
                isARepeat: false, keyCode: keyCode
            ) {
                if let fieldEditor = window.firstResponder as? NSTextView {
                    fieldEditor.keyDown(with: event)
                } else {
                    editor.keyDown(with: event)
                }
            }
        }

        func allAXNodes(in root: NSView) -> [AnyObject] {
            var visited: [AnyObject] = []
            var seen: Set<ObjectIdentifier> = []
            func walk(_ element: AnyObject, depth: Int) {
                guard depth < 64 else { return }
                let id = ObjectIdentifier(element)
                guard seen.insert(id).inserted else { return }
                visited.append(element)
                let children = (element.accessibilityChildren?() ?? nil) ?? []
                for child in children {
                    walk(child as AnyObject, depth: depth + 1)
                }
                if let view = element as? NSView, !view.isHidden, !view.isAccessibilityHidden() {
                    for subview in view.subviews where !subview.isHidden && !subview.isAccessibilityHidden() {
                        walk(subview, depth: depth + 1)
                    }
                }
            }
            walk(root, depth: 0)
            return visited
        }

        func axLabels(in root: NSView) -> [String] {
            var labels: [String] = []
            for node in allAXNodes(in: root) {
                if let label = (node.accessibilityLabel?() ?? nil), !label.isEmpty {
                    labels.append(label)
                }
                if let title = (node.accessibilityTitle?() ?? nil), !title.isEmpty {
                    labels.append(title)
                }
            }
            return labels
        }

        func axValue(labeled target: String, in root: NSView) -> String? {
            let valueSelector = #selector(NSAccessibilityProtocol.accessibilityValue)
            for node in allAXNodes(in: root) {
                let label = (node.accessibilityLabel?() ?? nil) ?? ""
                let title = (node.accessibilityTitle?() ?? nil) ?? ""
                guard label == target || title == target else { continue }
                if let obj = node as? NSObject, obj.responds(to: valueSelector),
                   let value = obj.perform(valueSelector)?.takeUnretainedValue() as? String {
                    return value
                }
            }
            return nil
        }

        func waitUntil(timeoutIterations: Int = 100, _ message: String = "", sourceLocation: SourceLocation = #_sourceLocation, _ predicate: () -> Bool) async throws {
            for _ in 0..<timeoutIterations {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                if predicate() { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(predicate(), "\(message)", sourceLocation: sourceLocation)
        }

        func axElementLabel(_ element: Any?) -> String? {
            guard let object = element as AnyObject? else { return nil }
            return (object.accessibilityLabel?() ?? nil) ?? (object.accessibilityTitle?() ?? nil)
        }

        // Before onboarding opens, direct focused-element query points at the active editor pane.
        try await waitUntil("editor AX focus before onboarding; focused=\(String(describing: axElementLabel(editor.accessibilityFocusedUIElement)))") {
            axElementLabel(editor.accessibilityFocusedUIElement) == "Editor pane 1"
        }

        // Open onboarding on Appearance with custom font selected so all controls are mounted.
        gui.onboardingState.update(snapshot: PreviewFixtures.onboardingSnapshot(
            stepIndex: 1,
            theme: "catppuccin_frappe",
            customFontSelected: true,
            customFontText: "Menlo",
            customFontFocused: false,
            customFontStatus: 1,
            customFontStatusText: "Found on this machine"
        ))
        try await waitUntil("initial font report") { fontReportCount() == 1 }

        // Direct focused-element query moves into Setup while onboarding is open.
        try await waitUntil("wizard AX focus while open; focused=\(String(describing: axElementLabel(editor.accessibilityFocusedUIElement)))") {
            axElementLabel(editor.accessibilityFocusedUIElement) == "Servus. setup"
        }

        // A state update while visible must not resend available fonts.
        gui.onboardingState.update(snapshot: PreviewFixtures.onboardingSnapshot(
            stepIndex: 1,
            theme: "catppuccin_latte",
            customFontSelected: true,
            customFontText: "Menlo",
            customFontFocused: false,
            customFontStatus: 1,
            customFontStatusText: "Found on this machine"
        ))
        try await Task.sleep(for: .milliseconds(30))
        #expect(fontReportCount() == 1)

        // Accessibility: font controls are named (with value on font dropdown), and the covered editor pane is unreachable.
        try await waitUntil("ax labels: \(axLabels(in: host))") {
            let labels = axLabels(in: host)
            return labels.contains("Editor font")
                && labels.contains("Font size")
                && labels.contains("Custom font family")
                && labels.contains("Ligatures")
                && labels.contains("Copy config.exs")
                && !labels.contains("Editor pane 1")
        }
        #expect(axValue(labeled: "Editor font", in: host) == "Custom font…")

        // Tab from the production window's initial editor focus traverses through Appearance controls.
        // Order: theme(0..2) -> ligatures -> fontPicker -> fontSizeDecrease -> fontSizeField -> fontSizeIncrease -> customFontField -> copy -> back -> next -> steps -> skip
        sendKey(keyCode: 48, chars: "\t") // theme 0 (catppuccin_frappe)
        sendKey(keyCode: 49, chars: " ") // activates theme 0
        try await waitUntil("theme 0 activation; actions=\(actions.snapshot())") {
            actions.snapshot().contains(.surfaceActionPayload(surface: .singleton(.onboarding), offer: Wire.SurfaceID.singletonOffer, actionID: "set_theme", rowID: 0, auxID: 0, payload: "catppuccin_frappe"))
        }

        sendKey(keyCode: 48, chars: "\t") // theme 1
        sendKey(keyCode: 48, chars: "\t") // theme 2
        sendKey(keyCode: 48, chars: "\t") // ligatures
        sendKey(keyCode: 49, chars: " ") // toggles ligatures
        try await waitUntil("ligatures toggle; actions=\(actions.snapshot())") {
            actions.snapshot().contains(.surfaceAction(surface: .singleton(.onboarding), offer: Wire.SurfaceID.singletonOffer, actionID: "set_font_ligatures", rowID: 0))
        }

        sendKey(keyCode: 48, chars: "\t") // fontPicker
        sendKey(keyCode: 125, chars: "") // Down arrow cycles font
        try await waitUntil("font cycle; actions=\(actions.snapshot())") {
            actions.snapshot().contains {
                if case .surfaceActionPayload(surface: .singleton(.onboarding), offer: Wire.SurfaceID.singletonOffer, actionID: "set_font_family", rowID: 0, auxID: 0, payload: _) = $0 { return true }
                return false
            }
        }

        sendKey(keyCode: 48, chars: "\t") // fontSizeDecrease
        sendKey(keyCode: 48, chars: "\t") // fontSizeField
        try await waitUntil("fontSizeField focus") {
            let field = nativeFields(in: host).first { $0.accessibilityIdentifier() == "onboarding.fontSize" }
            guard let field else { return false }
            return window.firstResponder === field || window.firstResponder === field.currentEditor()
        }

        // Tab leaves fontSizeField -> fontSizeIncrease -> customFontField.
        sendKey(keyCode: 48, chars: "\t") // leaves fontSizeField -> fontSizeIncrease
        try await waitUntil("tab out of fontSizeField") {
            let field = nativeFields(in: host).first { $0.accessibilityIdentifier() == "onboarding.fontSize" }
            guard let field else { return true }
            return window.firstResponder !== field && window.firstResponder !== field.currentEditor()
        }
        sendKey(keyCode: 48, chars: "\t") // customFontField
        try await waitUntil("customFontField focus; actions=\(actions.snapshot())") {
            actions.snapshot().contains(.surfaceAction(surface: .singleton(.onboarding), offer: Wire.SurfaceID.singletonOffer, actionID: "custom_font_focus", rowID: 1))
        }

        // Dismissing and reopening :setup in the SAME ContentView must report fonts again (count == 2)
        // and restore accessibility focus to the covered editor pane.
        gui.onboardingState.hide()
        try await waitUntil("onboarding hidden and editor accessible; labels=\(axLabels(in: host)); focused=\(String(describing: axElementLabel(editor.accessibilityFocusedUIElement)))") {
            !gui.onboardingState.visible
                && axLabels(in: host).contains("Editor pane 1")
                && axElementLabel(editor.accessibilityFocusedUIElement) == "Editor pane 1"
        }

        gui.onboardingState.update(snapshot: PreviewFixtures.onboardingSnapshot(stepIndex: 0))
        try await waitUntil("reopen font report") { fontReportCount() == 2 }
    }

    @Test("Onboarding scrolls newly focused controls into view on forward and backward traversal in a short narrow window")
    func onboardingScrollsFocusedControlIntoView() async throws {
        let application = try await FocusTestApplicationScope("onboarding_narrow_scroll")
        defer { application.close() }
        let context = try FocusReplayWindowContext()
        defer { context.close() }
        let window = context.window
        let host = context.host
        let editor = context.editor
        let gui = context.gui

        window.setContentSize(NSSize(width: 480, height: 360))
        host.frame = NSRect(origin: .zero, size: NSSize(width: 480, height: 360))
        try await context.waitUntilAttached()

        let steps = try ConformanceCorpus.loadSteps("focus/picker_open_close.json")
        let initial = try #require(steps.first?["payload_base64"] as? String)
        context.dispatchRecorded(try #require(Data(base64Encoded: initial)))
        context.dispatcher.promoteVisibleEditorSnapshot(try #require(context.dispatcher.committedEditorSnapshot))
        editor.focusPolicy.firstFrameDidRender()
        _ = editor.focusPolicy.requestPresentationFocus()
        _ = try await settle(kind: "editor_view", editor: editor, host: host, window: window,
                             application: application, observation: "initial editor focus")

        gui.onboardingState.update(snapshot: PreviewFixtures.onboardingSnapshot(
            stepIndex: 1,
            theme: "catppuccin_frappe",
            customFontSelected: true,
            customFontText: "Menlo",
            customFontFocused: false,
            customFontStatus: 1,
            customFontStatusText: "Found on this machine"
        ))

        func findBodyScrollView(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView,
               let doc = scroll.documentView,
               doc.bounds.height > scroll.contentView.bounds.height + 100 {
                return scroll
            }
            for subview in view.subviews {
                if let found = findBodyScrollView(in: subview) { return found }
            }
            return nil
        }

        func sendKey(keyCode: UInt16, chars: String, shift: Bool = false) {
            let flags: NSEvent.ModifierFlags = shift ? [.shift] : []
            if let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: window.windowNumber, context: nil,
                characters: chars, charactersIgnoringModifiers: chars,
                isARepeat: false, keyCode: keyCode
            ) {
                if let fieldEditor = window.firstResponder as? NSTextView {
                    fieldEditor.keyDown(with: event)
                } else {
                    editor.keyDown(with: event)
                }
            }
        }

        func waitUntil(timeoutIterations: Int = 100, _ message: String = "", sourceLocation: SourceLocation = #_sourceLocation, _ predicate: () -> Bool) async throws {
            for _ in 0..<timeoutIterations {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                if predicate() { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(predicate(), "\(message)", sourceLocation: sourceLocation)
        }

        var bodyScroll: NSScrollView?
        try await waitUntil("body scroll view mounted") {
            bodyScroll = findBodyScrollView(in: host)
            return bodyScroll != nil
        }
        let scroll = try #require(bodyScroll)
        let startY = scroll.contentView.bounds.origin.y + scroll.contentInsets.top

        // Forward Tab traversal through: theme(0,1,2) -> ligatures -> fontPicker -> fontSizeDecrease -> fontSizeField -> fontSizeIncrease -> customFontField -> copyConfigPreview
        for _ in 0..<10 {
            sendKey(keyCode: 48, chars: "\t")
            try await Task.sleep(for: .milliseconds(20))
            host.layoutSubtreeIfNeeded()
        }
        try await waitUntil("body scrolled down to Copy; startY=\(startY), current=\(scroll.contentView.bounds.origin.y + scroll.contentInsets.top)") {
            scroll.contentView.bounds.origin.y + scroll.contentInsets.top > startY + 50
        }
        let downY = scroll.contentView.bounds.origin.y + scroll.contentInsets.top

        // Backward Shift+Tab back up to theme 0 scrolls back up.
        for _ in 0..<9 {
            sendKey(keyCode: 48, chars: "\t", shift: true)
            try await Task.sleep(for: .milliseconds(20))
            host.layoutSubtreeIfNeeded()
        }
        try await waitUntil("body scrolled back up to theme 0; downY=\(downY), current=\(scroll.contentView.bounds.origin.y + scroll.contentInsets.top)") {
            scroll.contentView.bounds.origin.y + scroll.contentInsets.top < downY - 50
        }
    }

    @Test("Onboarding reveals the Custom font field after the BEAM mounts it in response to keyboard selection")
    func onboardingScrollsNewlyMountedCustomFontFieldIntoView() async throws {
        let application = try await FocusTestApplicationScope("onboarding_custom_font_mount_scroll")
        defer { application.close() }
        let actions = RecordedOutboundActions()
        let context = try FocusReplayWindowContext(onOutboundAction: { action in
            actions.append(action)
        })
        defer { context.close() }
        let window = context.window
        let host = context.host
        let editor = context.editor
        let gui = context.gui

        window.setContentSize(NSSize(width: 480, height: 360))
        host.frame = NSRect(origin: .zero, size: NSSize(width: 480, height: 360))
        try await context.waitUntilAttached()

        let steps = try ConformanceCorpus.loadSteps("focus/picker_open_close.json")
        let initial = try #require(steps.first?["payload_base64"] as? String)
        context.dispatchRecorded(try #require(Data(base64Encoded: initial)))
        context.dispatcher.promoteVisibleEditorSnapshot(try #require(context.dispatcher.committedEditorSnapshot))
        editor.focusPolicy.firstFrameDidRender()
        _ = editor.focusPolicy.requestPresentationFocus()
        _ = try await settle(kind: "editor_view", editor: editor, host: host, window: window,
                             application: application, observation: "initial editor focus")

        gui.onboardingState.update(snapshot: PreviewFixtures.onboardingSnapshot(
            stepIndex: 1,
            theme: "catppuccin_frappe",
            fontFamily: "JetBrains Mono",
            customFontSelected: false,
            customFontFocused: false,
            fontSize: 13
        ))

        func findBodyScrollView(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView,
               let doc = scroll.documentView,
               doc.bounds.height > scroll.contentView.bounds.height + 100 {
                return scroll
            }
            for subview in view.subviews {
                if let found = findBodyScrollView(in: subview) { return found }
            }
            return nil
        }

        func findView(identifier: String, in view: NSView) -> NSView? {
            if view.accessibilityIdentifier() == identifier {
                return view
            }
            for subview in view.subviews {
                if let found = findView(identifier: identifier, in: subview) { return found }
            }
            return nil
        }

        func sendKey(keyCode: UInt16, chars: String, shift: Bool = false) {
            let flags: NSEvent.ModifierFlags = shift ? [.shift] : []
            if let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: window.windowNumber, context: nil,
                characters: chars, charactersIgnoringModifiers: chars,
                isARepeat: false, keyCode: keyCode
            ) {
                if let fieldEditor = window.firstResponder as? NSTextView {
                    fieldEditor.keyDown(with: event)
                } else {
                    editor.keyDown(with: event)
                }
            }
        }

        func waitUntil(timeoutIterations: Int = 100, _ message: String = "", sourceLocation: SourceLocation = #_sourceLocation, _ predicate: () -> Bool) async throws {
            for _ in 0..<timeoutIterations {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                if predicate() { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(predicate(), "\(message)", sourceLocation: sourceLocation)
        }

        var bodyScroll: NSScrollView?
        try await waitUntil("body scroll view mounted") {
            bodyScroll = findBodyScrollView(in: host)
            return bodyScroll != nil
        }
        let scroll = try #require(bodyScroll)

        // Tab to fontPicker: theme(0,1,2) -> ligatures -> fontPicker.
        for _ in 0..<5 {
            sendKey(keyCode: 48, chars: "\t")
            try await Task.sleep(for: .milliseconds(20))
            host.layoutSubtreeIfNeeded()
        }
        // Up arrow wraps from JetBrains Mono (index 0) to Custom font… while customFontSelected is still false.
        sendKey(keyCode: 126, chars: "\u{F700}")
        try await waitUntil("custom font actions sent; actions=\(actions.snapshot())") {
            let snap = actions.snapshot()
            return snap.contains(.surfaceActionPayload(surface: .singleton(.onboarding), offer: Wire.SurfaceID.singletonOffer, actionID: "set_font_family", rowID: 0, auxID: 0, payload: ""))
                && snap.contains(.surfaceAction(surface: .singleton(.onboarding), offer: Wire.SurfaceID.singletonOffer, actionID: "custom_font_focus", rowID: 1))
        }
        #expect(findView(identifier: "onboarding.customFont", in: host) == nil)
        // Wait for Tab 5's scroll-to-center of fontPicker to settle before capturing the baseline offset.
        try await Task.sleep(for: .milliseconds(50))
        host.layoutSubtreeIfNeeded()
        let beforeReplyY = scroll.contentView.bounds.origin.y + scroll.contentInsets.top

        // Simulate delayed BEAM reply mounting the Custom font field.
        gui.onboardingState.update(snapshot: PreviewFixtures.onboardingSnapshot(
            stepIndex: 1,
            theme: "catppuccin_frappe",
            customFontSelected: true,
            customFontText: "",
            customFontFocused: true,
            fontSize: 13
        ))

        try await waitUntil("custom font field scrolled into view after mount; beforeReplyY=\(beforeReplyY), currentY=\(scroll.contentView.bounds.origin.y + scroll.contentInsets.top)") {
            guard let field = findView(identifier: "onboarding.customFont", in: scroll) else {
                return false
            }
            let currentY = scroll.contentView.bounds.origin.y + scroll.contentInsets.top
            let rectInClip = field.convert(field.bounds, to: scroll.contentView)
            let clipBounds = scroll.contentView.bounds
            return currentY > beforeReplyY + 20
                && clipBounds.intersects(rectInClip)
                && rectInClip.midY >= clipBounds.minY
                && rectInClip.midY <= clipBounds.maxY
        }
    }

    @Test("Onboarding code sample scrolls horizontally at the 840 pt two-column breakpoint with 13 pt Menlo")
    func onboardingCodeSampleScrollsHorizontallyAtTwoColumnBreakpoint() async throws {
        let application = try await FocusTestApplicationScope("onboarding_sample_horizontal_scroll")
        defer { application.close() }
        let context = try FocusReplayWindowContext()
        defer { context.close() }
        let window = context.window
        let host = context.host
        let editor = context.editor
        let gui = context.gui

        window.setContentSize(NSSize(width: 840, height: 760))
        host.frame = NSRect(origin: .zero, size: NSSize(width: 840, height: 760))
        try await context.waitUntilAttached()

        let steps = try ConformanceCorpus.loadSteps("focus/picker_open_close.json")
        let initial = try #require(steps.first?["payload_base64"] as? String)
        context.dispatchRecorded(try #require(Data(base64Encoded: initial)))
        context.dispatcher.promoteVisibleEditorSnapshot(try #require(context.dispatcher.committedEditorSnapshot))
        editor.focusPolicy.firstFrameDidRender()
        _ = editor.focusPolicy.requestPresentationFocus()
        _ = try await settle(kind: "editor_view", editor: editor, host: host, window: window,
                             application: application, observation: "initial editor focus")

        gui.onboardingState.update(snapshot: PreviewFixtures.onboardingSnapshot(
            stepIndex: 1,
            theme: "catppuccin_frappe",
            fontFamily: "Menlo",
            customFontSelected: false,
            fontSize: 13
        ))

        func findHorizontalScrollView(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView,
               let doc = scroll.documentView,
               doc.bounds.width > scroll.contentView.bounds.width + 10,
               doc.bounds.height <= scroll.contentView.bounds.height + 10 {
                return scroll
            }
            for subview in view.subviews {
                if let found = findHorizontalScrollView(in: subview) { return found }
            }
            return nil
        }

        func waitUntil(timeoutIterations: Int = 100, _ message: String = "", sourceLocation: SourceLocation = #_sourceLocation, _ predicate: () -> Bool) async throws {
            for _ in 0..<timeoutIterations {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                if predicate() { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(predicate(), "\(message)", sourceLocation: sourceLocation)
        }

        var hScroll: NSScrollView?
        try await waitUntil("horizontal code sample scroll view mounted at 840 pt") {
            hScroll = findHorizontalScrollView(in: host)
            return hScroll != nil
        }
        let scroll = try #require(hScroll)
        let doc = try #require(scroll.documentView)
        #expect(doc.bounds.width > scroll.contentView.bounds.width)

        let maxX = max(0, doc.bounds.width - scroll.contentView.bounds.width)
        doc.scroll(NSPoint(x: maxX, y: scroll.contentView.bounds.origin.y))
        host.layoutSubtreeIfNeeded()
        #expect(scroll.contentView.bounds.origin.x >= maxX - 1)
    }

    @Test("Onboarding Appearance keeps Return routed to Finish after j/k theme cycling")
    func onboardingAppearanceMoveThenReturnFinishes() async throws {
        let application = try await FocusTestApplicationScope("onboarding_move_return_finish")
        defer { application.close() }
        let actions = RecordedOutboundActions()
        let context = try FocusReplayWindowContext(onOutboundAction: { action in
            actions.append(action)
        })
        defer { context.close() }
        let window = context.window
        let host = context.host
        let editor = context.editor
        let gui = context.gui

        try await context.waitUntilAttached()

        let steps = try ConformanceCorpus.loadSteps("focus/picker_open_close.json")
        let initial = try #require(steps.first?["payload_base64"] as? String)
        context.dispatchRecorded(try #require(Data(base64Encoded: initial)))
        context.dispatcher.promoteVisibleEditorSnapshot(try #require(context.dispatcher.committedEditorSnapshot))
        editor.focusPolicy.firstFrameDidRender()
        _ = editor.focusPolicy.requestPresentationFocus()
        _ = try await settle(kind: "editor_view", editor: editor, host: host, window: window,
                             application: application, observation: "initial editor focus")

        gui.onboardingState.update(snapshot: PreviewFixtures.onboardingSnapshot(
            stepIndex: 1,
            theme: "catppuccin_frappe",
            customFontSelected: false,
            fontSize: 13
        ))

        func sendKey(keyCode: UInt16, chars: String) {
            if let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil,
                characters: chars, charactersIgnoringModifiers: chars,
                isARepeat: false, keyCode: keyCode
            ) {
                editor.keyDown(with: event)
            }
        }

        func countReturnKeyPresses() -> Int {
            actions.snapshot().filter {
                if case .keyPress(let codepoint, let modifiers, _, _) = $0 {
                    return codepoint == 13 && modifiers == 0
                }
                return false
            }.count
        }

        func countThemeActions() -> Int {
            actions.snapshot().filter {
                if case .surfaceActionPayload(surface: .singleton(.onboarding), offer: Wire.SurfaceID.singletonOffer, actionID: "set_theme", rowID: 0, auxID: 0, payload: _) = $0 { return true }
                return false
            }.count
        }

        func waitUntil(timeoutIterations: Int = 100, _ message: String = "", sourceLocation: SourceLocation = #_sourceLocation, _ predicate: () -> Bool) async throws {
            for _ in 0..<timeoutIterations {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                if predicate() { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(predicate(), "\(message)", sourceLocation: sourceLocation)
        }

        // Wait for OnboardingView to mount and register its modal key handler (signaled by initial font report).
        try await waitUntil("onboarding mounted; actions=\(actions.snapshot())") {
            actions.snapshot().contains {
                if case .surfaceActionPayload(surface: .singleton(.onboarding), offer: Wire.SurfaceID.singletonOffer, actionID: "set_available_fonts", rowID: 0, auxID: 0, payload: _) = $0 { return true }
                return false
            }
        }

        // Case 1: global `j` from no focused control cycles theme, then Return immediately passes through (no echo needed).
        sendKey(keyCode: 38, chars: "j")
        try await waitUntil("global j cycled theme; actions=\(actions.snapshot())") {
            actions.snapshot().contains(.surfaceActionPayload(surface: .singleton(.onboarding), offer: Wire.SurfaceID.singletonOffer, actionID: "set_theme", rowID: 0, auxID: 0, payload: "catppuccin_latte"))
        }
        let themesAfterGlobalMove = countThemeActions()
        sendKey(keyCode: 36, chars: "\r")
        try await waitUntil("Return after global j (no echo) forwarded to BEAM; actions=\(actions.snapshot())") {
            countReturnKeyPresses() == 1
        }
        #expect(countThemeActions() == themesAfterGlobalMove)

        // Case 2: Tab onto a theme card, press `j`, then Return immediately passes through (no echo needed).
        sendKey(keyCode: 48, chars: "\t") // theme 0
        sendKey(keyCode: 38, chars: "j")
        try await waitUntil("focused j cycled theme; actions=\(actions.snapshot())") {
            countThemeActions() == themesAfterGlobalMove + 1
        }
        let themesAfterFocusedMove = countThemeActions()
        sendKey(keyCode: 36, chars: "\r")
        try await waitUntil("Return after focused j (no echo) forwarded to BEAM; actions=\(actions.snapshot())") {
            countReturnKeyPresses() == 2
        }
        #expect(countThemeActions() == themesAfterFocusedMove)

        // Case 3: Keys step — Tab onto selected Vim, press `j`, BEAM switches to CUA while focus stays on Vim (0),
        // then Return must still advance (Next) without reverting to Vim.
        gui.onboardingState.update(snapshot: PreviewFixtures.onboardingSnapshot(
            stepIndex: 0,
            editingModel: 0
        ))
        try await Task.sleep(for: .milliseconds(30))
        host.layoutSubtreeIfNeeded()
        sendKey(keyCode: 48, chars: "\t") // editingModel 0 (Vim)
        sendKey(keyCode: 38, chars: "j") // forwarded to BEAM to switch to CUA
        try await waitUntil("Keys j forwarded to BEAM; actions=\(actions.snapshot())") {
            actions.snapshot().contains {
                if case .keyPress(let codepoint, let modifiers, _, _) = $0 {
                    return codepoint == 106 && modifiers == 0
                }
                return false
            }
        }
        // Apply BEAM echo switching editingModel to CUA (1) while keyboard focus remains on .editingModel(0).
        gui.onboardingState.update(snapshot: PreviewFixtures.onboardingSnapshot(
            stepIndex: 0,
            editingModel: 1
        ))
        try await Task.sleep(for: .milliseconds(20))
        host.layoutSubtreeIfNeeded()
        sendKey(keyCode: 36, chars: "\r")
        try await waitUntil("Return on Keys (CUA echoed, focus on Vim) forwarded to BEAM; actions=\(actions.snapshot())") {
            countReturnKeyPresses() == 3
        }
        let revertedToVim = actions.snapshot().contains(.surfaceAction(surface: .singleton(.onboarding), offer: Wire.SurfaceID.singletonOffer, actionID: "set_editing_model", rowID: 0))
        #expect(!revertedToVim)
    }

    @Test("Onboarding font size draft and field identity survive resizing across the 840 pt breakpoint")
    func onboardingFontSizeDraftSurvivesResizeAcrossBreakpoint() async throws {
        let application = try await FocusTestApplicationScope("onboarding_resize_draft")
        defer { application.close() }
        let actions = RecordedOutboundActions()
        let context = try FocusReplayWindowContext(onOutboundAction: { action in
            actions.append(action)
        })
        defer { context.close() }
        let window = context.window
        let host = context.host
        let editor = context.editor
        let gui = context.gui

        window.setContentSize(NSSize(width: 900, height: 700))
        host.frame = NSRect(origin: .zero, size: NSSize(width: 900, height: 700))
        try await context.waitUntilAttached()

        let steps = try ConformanceCorpus.loadSteps("focus/picker_open_close.json")
        let initial = try #require(steps.first?["payload_base64"] as? String)
        context.dispatchRecorded(try #require(Data(base64Encoded: initial)))
        context.dispatcher.promoteVisibleEditorSnapshot(try #require(context.dispatcher.committedEditorSnapshot))
        editor.focusPolicy.firstFrameDidRender()
        _ = editor.focusPolicy.requestPresentationFocus()
        _ = try await settle(kind: "editor_view", editor: editor, host: host, window: window,
                             application: application, observation: "initial editor focus")

        gui.onboardingState.update(snapshot: PreviewFixtures.onboardingSnapshot(
            stepIndex: 1,
            theme: "catppuccin_frappe",
            customFontSelected: false,
            fontSize: 13
        ))

        func findField(in view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.accessibilityIdentifier() == "onboarding.fontSize" {
                return field
            }
            for subview in view.subviews {
                if let found = findField(in: subview) { return found }
            }
            return nil
        }

        func sendKey(keyCode: UInt16, chars: String) {
            if let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil,
                characters: chars, charactersIgnoringModifiers: chars,
                isARepeat: false, keyCode: keyCode
            ) {
                if let fieldEditor = window.firstResponder as? NSTextView {
                    fieldEditor.keyDown(with: event)
                } else {
                    editor.keyDown(with: event)
                }
            }
        }

        func waitUntil(timeoutIterations: Int = 100, _ message: String = "", sourceLocation: SourceLocation = #_sourceLocation, _ predicate: () -> Bool) async throws {
            for _ in 0..<timeoutIterations {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                if predicate() { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(predicate(), "\(message)", sourceLocation: sourceLocation)
        }

        try await waitUntil("onboarding mounted") {
            actions.snapshot().contains {
                if case .surfaceActionPayload(surface: .singleton(.onboarding), offer: Wire.SurfaceID.singletonOffer, actionID: "set_available_fonts", rowID: 0, auxID: 0, payload: _) = $0 { return true }
                return false
            }
        }

        // Tab to fontSizeField: theme(0,1,2) -> ligatures -> fontPicker -> fontSizeDecrease -> fontSizeField.
        for _ in 0..<7 {
            sendKey(keyCode: 48, chars: "\t")
            try await Task.sleep(for: .milliseconds(15))
            host.layoutSubtreeIfNeeded()
        }
        var initialField: NSTextField?
        try await waitUntil("fontSizeField focused") {
            guard let field = findField(in: host),
                  window.firstResponder === field || window.firstResponder === field.currentEditor()
            else { return false }
            initialField = field
            return true
        }
        let field = try #require(initialField)
        if let editorView = field.currentEditor() {
            editorView.selectAll(nil)
            editorView.insertText("18")
        } else {
            field.stringValue = "18"
        }

        // Shrink across the 840 pt breakpoint while editing.
        window.setContentSize(NSSize(width: 700, height: 700))
        host.frame = NSRect(origin: .zero, size: NSSize(width: 700, height: 700))
        try await Task.sleep(for: .milliseconds(40))
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()

        let fieldAfterShrink = try #require(findField(in: host))
        #expect(fieldAfterShrink === field)
        let textAfterShrink = fieldAfterShrink.currentEditor()?.string ?? fieldAfterShrink.stringValue
        #expect(textAfterShrink == "18")

        sendKey(keyCode: 36, chars: "\r")
        try await waitUntil("submitted 18 after shrinking across 840 pt; actions=\(actions.snapshot())") {
            actions.snapshot().contains(.surfaceAction(surface: .singleton(.onboarding), offer: Wire.SurfaceID.singletonOffer, actionID: "set_font_size", rowID: 18))
        }

        // Re-focus, edit to 20, grow back across 840 pt, and submit.
        gui.onboardingState.update(snapshot: PreviewFixtures.onboardingSnapshot(
            stepIndex: 1,
            theme: "catppuccin_frappe",
            customFontSelected: false,
            fontSize: 18
        ))
        _ = window.makeFirstResponder(fieldAfterShrink)
        try await waitUntil("fontSizeField refocused") {
            window.firstResponder === fieldAfterShrink || window.firstResponder === fieldAfterShrink.currentEditor()
        }
        if let editorView = fieldAfterShrink.currentEditor() {
            editorView.selectAll(nil)
            editorView.insertText("20")
        } else {
            fieldAfterShrink.stringValue = "20"
        }
        window.setContentSize(NSSize(width: 900, height: 700))
        host.frame = NSRect(origin: .zero, size: NSSize(width: 900, height: 700))
        try await Task.sleep(for: .milliseconds(40))
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()

        let fieldAfterGrow = try #require(findField(in: host))
        #expect(fieldAfterGrow === field)
        sendKey(keyCode: 36, chars: "\r")
        try await waitUntil("submitted 20 after growing across 840 pt; actions=\(actions.snapshot())") {
            actions.snapshot().contains(.surfaceAction(surface: .singleton(.onboarding), offer: Wire.SurfaceID.singletonOffer, actionID: "set_font_size", rowID: 20))
        }
    }

    @Test("Onboarding font picker skips uninstalled fonts when cycling")
    func onboardingFontPickerSkipsUninstalledFonts() async throws {
        let application = try await FocusTestApplicationScope("onboarding_skip_uninstalled_fonts")
        defer { application.close() }
        let actions = RecordedOutboundActions()
        let context = try FocusReplayWindowContext(onOutboundAction: { action in
            actions.append(action)
        })
        defer { context.close() }
        let window = context.window
        let host = context.host
        let editor = context.editor
        let gui = context.gui

        try await context.waitUntilAttached()

        let steps = try ConformanceCorpus.loadSteps("focus/picker_open_close.json")
        let initial = try #require(steps.first?["payload_base64"] as? String)
        context.dispatchRecorded(try #require(Data(base64Encoded: initial)))
        context.dispatcher.promoteVisibleEditorSnapshot(try #require(context.dispatcher.committedEditorSnapshot))
        editor.focusPolicy.firstFrameDidRender()
        _ = editor.focusPolicy.requestPresentationFocus()
        _ = try await settle(kind: "editor_view", editor: editor, host: host, window: window,
                             application: application, observation: "initial editor focus")

        let unavailableOptions = [
            OnboardingFontOption(name: "JetBrains Mono", bundled: true, installed: false, selected: false),
            OnboardingFontOption(name: "Menlo", bundled: false, installed: true, selected: true),
        ]
        gui.onboardingState.update(snapshot: PreviewFixtures.onboardingSnapshot(
            stepIndex: 1,
            fontFamily: "Menlo",
            customFontSelected: false,
            fontOptions: unavailableOptions
        ))

        func sendKey(keyCode: UInt16, chars: String) {
            if let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil,
                characters: chars, charactersIgnoringModifiers: chars,
                isARepeat: false, keyCode: keyCode
            ) {
                if let fieldEditor = window.firstResponder as? NSTextView {
                    fieldEditor.keyDown(with: event)
                } else {
                    editor.keyDown(with: event)
                }
            }
        }

        func waitUntil(timeoutIterations: Int = 100, _ message: String = "", sourceLocation: SourceLocation = #_sourceLocation, _ predicate: () -> Bool) async throws {
            for _ in 0..<timeoutIterations {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                if predicate() { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(predicate(), "\(message)", sourceLocation: sourceLocation)
        }

        try await waitUntil("onboarding mounted") {
            actions.snapshot().contains {
                if case .surfaceActionPayload(surface: .singleton(.onboarding), offer: Wire.SurfaceID.singletonOffer, actionID: "set_available_fonts", rowID: 0, auxID: 0, payload: _) = $0 { return true }
                return false
            }
        }

        // Tab to fontPicker: theme(0,1,2) -> ligatures -> fontPicker.
        for _ in 0..<5 {
            sendKey(keyCode: 48, chars: "\t")
            try await Task.sleep(for: .milliseconds(15))
            host.layoutSubtreeIfNeeded()
        }

        // Down arrow from Menlo skips uninstalled JetBrains Mono and selects Custom font….
        sendKey(keyCode: 125, chars: "\u{F701}")
        try await waitUntil("wrapped to Custom font…; actions=\(actions.snapshot())") {
            actions.snapshot().contains(.surfaceActionPayload(surface: .singleton(.onboarding), offer: Wire.SurfaceID.singletonOffer, actionID: "set_font_family", rowID: 0, auxID: 0, payload: ""))
        }
        #expect(!actions.snapshot().contains(.surfaceActionPayload(surface: .singleton(.onboarding), offer: Wire.SurfaceID.singletonOffer, actionID: "set_font_family", rowID: 0, auxID: 0, payload: "JetBrains Mono")))

        // Simulate custom font active, Shift+Tab back to fontPicker, and Up arrow returns to Menlo.
        gui.onboardingState.update(snapshot: PreviewFixtures.onboardingSnapshot(
            stepIndex: 1,
            fontFamily: "Menlo",
            customFontSelected: true,
            fontOptions: [
                OnboardingFontOption(name: "JetBrains Mono", bundled: true, installed: false, selected: false),
                OnboardingFontOption(name: "Menlo", bundled: false, installed: true, selected: false),
            ]
        ))
        try await Task.sleep(for: .milliseconds(30))
        host.layoutSubtreeIfNeeded()
        // customFontField -> fontSizeIncrease -> fontSizeField -> fontSizeDecrease -> fontPicker
        for _ in 0..<4 {
            // AppKit delivers Shift+Tab to NSTextView as U+0019 (backtab); using "\t" triggers insertTab.
            if let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [.shift], timestamp: 0,
                windowNumber: window.windowNumber, context: nil,
                characters: "\u{19}", charactersIgnoringModifiers: "\u{19}",
                isARepeat: false, keyCode: 48
            ) {
                if let fieldEditor = window.firstResponder as? NSTextView {
                    fieldEditor.keyDown(with: event)
                } else {
                    editor.keyDown(with: event)
                }
            }
            try await Task.sleep(for: .milliseconds(15))
            host.layoutSubtreeIfNeeded()
        }
        sendKey(keyCode: 126, chars: "\u{F700}")
        try await waitUntil("returned to Menlo; actions=\(actions.snapshot())") {
            actions.snapshot().contains(.surfaceActionPayload(surface: .singleton(.onboarding), offer: Wire.SurfaceID.singletonOffer, actionID: "set_font_family", rowID: 0, auxID: 0, payload: "Menlo"))
        }
        #expect(!actions.snapshot().contains(.surfaceActionPayload(surface: .singleton(.onboarding), offer: Wire.SurfaceID.singletonOffer, actionID: "set_font_family", rowID: 0, auxID: 0, payload: "JetBrains Mono")))
    }

    @Test("Onboarding Keys preview omits unbound Vim chords while keeping bound commands visible")
    func onboardingKeysPreviewOmitsUnboundVimChords() async throws {
        let application = try await FocusTestApplicationScope("onboarding_keys_unbound")
        defer { application.close() }
        AXUIElementSetAttributeValue(
            AXUIElementCreateApplication(getpid()),
            "AXManualAccessibility" as CFString,
            kCFBooleanTrue
        )
        let context = try FocusReplayWindowContext()
        defer { context.close() }
        let window = context.window
        let host = context.host
        let editor = context.editor
        let gui = context.gui

        try await context.waitUntilAttached()

        let steps = try ConformanceCorpus.loadSteps("focus/picker_open_close.json")
        let initial = try #require(steps.first?["payload_base64"] as? String)
        context.dispatchRecorded(try #require(Data(base64Encoded: initial)))
        context.dispatcher.promoteVisibleEditorSnapshot(try #require(context.dispatcher.committedEditorSnapshot))
        editor.focusPolicy.firstFrameDidRender()
        _ = editor.focusPolicy.requestPresentationFocus()
        _ = try await settle(kind: "editor_view", editor: editor, host: host, window: window,
                             application: application, observation: "initial editor focus")

        gui.onboardingState.update(snapshot: PreviewFixtures.onboardingSnapshot(
            stepIndex: 0,
            editingModel: 0,
            newProjectVimKey: "",
            reviewVimKey: "SPC a r"
        ))

        func allAXStrings(in root: NSView) -> Set<String> {
            var strings: Set<String> = []
            var seen: Set<ObjectIdentifier> = []
            let valueSelector = #selector(NSAccessibilityProtocol.accessibilityValue)
            func walk(_ element: AnyObject, depth: Int) {
                guard depth < 32 else { return }
                let id = ObjectIdentifier(element)
                guard seen.insert(id).inserted else { return }
                if let label = element.accessibilityLabel?() ?? nil, !label.isEmpty {
                    strings.insert(label)
                }
                if let title = element.accessibilityTitle?() ?? nil, !title.isEmpty {
                    strings.insert(title)
                }
                if let obj = element as? NSObject, obj.responds(to: valueSelector),
                   let value = obj.perform(valueSelector)?.takeUnretainedValue() as? String,
                   !value.isEmpty {
                    strings.insert(value)
                }
                if let children = element.accessibilityChildren?() ?? nil {
                    for child in children { walk(child as AnyObject, depth: depth + 1) }
                }
                if let view = element as? NSView {
                    for subview in view.subviews where !subview.isHidden && subview.alphaValue > 0.01 {
                        walk(subview, depth: depth + 1)
                    }
                }
            }
            walk(root, depth: 0)
            return strings
        }

        func waitUntil(timeoutIterations: Int = 100, _ message: String = "", sourceLocation: SourceLocation = #_sourceLocation, _ predicate: () -> Bool) async throws {
            for _ in 0..<timeoutIterations {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                if predicate() { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(predicate(), "\(message)", sourceLocation: sourceLocation)
        }

        try await waitUntil("Keys preview renders bound commands, y/n, and omits unbound chords; strings=\(allAXStrings(in: host))") {
            let strings = allAXStrings(in: host)
            return strings.contains("Create a new project with git init")
                && strings.contains("New project")
                && strings.contains("Keep or reject Minga's edit at cursor")
                && strings.contains("y / n")
                && strings.contains("SPC a r")
                && strings.contains("a r")
                && !strings.contains("SPC p n")
                && !strings.contains("p n")
        }

        // Switching to CUA replaces y / n with macOS modifier chords ⌘↩ / ⌘⌫.
        gui.onboardingState.update(snapshot: PreviewFixtures.onboardingSnapshot(
            stepIndex: 0,
            editingModel: 1
        ))
        try await waitUntil("CUA Keys preview renders ⌘↩ / ⌘⌫; strings=\(allAXStrings(in: host))") {
            let strings = allAXStrings(in: host)
            return strings.contains("Keep or reject Minga's edit at cursor")
                && strings.contains("⌘↩ / ⌘⌫")
                && !strings.contains("y / n")
        }
    }

    @Test("Onboarding queues rapid relative moves without echo and keeps Return routed to Finish on non-radio controls")
    func onboardingRapidMovesAndReturnOnNonRadioControls() async throws {
        let application = try await FocusTestApplicationScope("onboarding_rapid_moves_and_return")
        defer { application.close() }
        let actions = RecordedOutboundActions()
        let context = try FocusReplayWindowContext(onOutboundAction: { action in
            actions.append(action)
        })
        defer { context.close() }
        let window = context.window
        let host = context.host
        let editor = context.editor
        let gui = context.gui

        try await context.waitUntilAttached()

        let steps = try ConformanceCorpus.loadSteps("focus/picker_open_close.json")
        let initial = try #require(steps.first?["payload_base64"] as? String)
        context.dispatchRecorded(try #require(Data(base64Encoded: initial)))
        context.dispatcher.promoteVisibleEditorSnapshot(try #require(context.dispatcher.committedEditorSnapshot))
        editor.focusPolicy.firstFrameDidRender()
        _ = editor.focusPolicy.requestPresentationFocus()
        _ = try await settle(kind: "editor_view", editor: editor, host: host, window: window,
                             application: application, observation: "initial editor focus")

        let installedFonts = [
            OnboardingFontOption(name: "Fira Code", bundled: false, installed: true, selected: true),
            OnboardingFontOption(name: "Menlo", bundled: false, installed: true, selected: false),
        ]
        gui.onboardingState.update(snapshot: PreviewFixtures.onboardingSnapshot(
            stepIndex: 1,
            theme: "catppuccin_frappe",
            fontFamily: "Fira Code",
            fontSize: 13,
            fontOptions: installedFonts
        ))

        func sendKey(keyCode: UInt16, chars: String) {
            if let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil,
                characters: chars, charactersIgnoringModifiers: chars,
                isARepeat: false, keyCode: keyCode
            ) {
                editor.keyDown(with: event)
            }
        }

        func returnCount() -> Int {
            actions.snapshot().filter {
                if case .keyPress(let codepoint, let modifiers, _, _) = $0 {
                    return codepoint == 13 && modifiers == 0
                }
                return false
            }.count
        }

        func themeActions() -> [String] {
            actions.snapshot().compactMap {
                if case .surfaceActionPayload(surface: .singleton(.onboarding), offer: Wire.SurfaceID.singletonOffer, actionID: "set_theme", rowID: 0, auxID: 0, payload: let id) = $0 { return id }
                return nil
            }
        }

        func fontActions() -> [String] {
            actions.snapshot().compactMap {
                if case .surfaceActionPayload(surface: .singleton(.onboarding), offer: Wire.SurfaceID.singletonOffer, actionID: "set_font_family", rowID: 0, auxID: 0, payload: let family) = $0 { return family }
                return nil
            }
        }

        func fontSizeAdjustActions() -> [UInt8] {
            actions.snapshot().compactMap {
                if case .fontSizeAdjust(let direction) = $0 { return direction }
                return nil
            }
        }

        func absoluteFontSizeActions() -> [UInt8] {
            actions.snapshot().compactMap {
                if case .surfaceAction(surface: .singleton(.onboarding), offer: Wire.SurfaceID.singletonOffer, actionID: "set_font_size", rowID: let size) = $0 { return UInt8(size) }
                return nil
            }
        }

        func waitUntil(timeoutIterations: Int = 100, _ message: String = "", sourceLocation: SourceLocation = #_sourceLocation, _ predicate: () -> Bool) async throws {
            for _ in 0..<timeoutIterations {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                if predicate() { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(predicate(), "\(message)", sourceLocation: sourceLocation)
        }

        try await waitUntil("onboarding mounted") {
            actions.snapshot().contains {
                if case .surfaceActionPayload(surface: .singleton(.onboarding), offer: Wire.SurfaceID.singletonOffer, actionID: "set_available_fonts", rowID: 0, auxID: 0, payload: _) = $0 { return true }
                return false
            }
        }

        // 1. Rapid theme j then k with NO intermediate echo cancels out: Latte then Frappé, then Return finishes.
        sendKey(keyCode: 38, chars: "j")
        sendKey(keyCode: 40, chars: "k")
        sendKey(keyCode: 36, chars: "\r")
        try await waitUntil("rapid theme j/k + Return; themes=\(themeActions()), returns=\(returnCount())") {
            themeActions() == ["catppuccin_latte", "catppuccin_frappe"] && returnCount() == 1
        }

        // 2. Tab to Ligatures: Return forwards to BEAM (Finish) without toggling; Space still toggles.
        for _ in 0..<4 {
            sendKey(keyCode: 48, chars: "\t") // theme(0,1,2) -> ligatures
        }
        sendKey(keyCode: 36, chars: "\r")
        try await waitUntil("Return on Ligatures forwarded; returns=\(returnCount())") {
            returnCount() == 2
        }
        #expect(!actions.snapshot().contains(.surfaceAction(surface: .singleton(.onboarding), offer: Wire.SurfaceID.singletonOffer, actionID: "set_font_ligatures", rowID: 0)))
        sendKey(keyCode: 49, chars: " ")
        try await waitUntil("Space on Ligatures toggled") {
            actions.snapshot().contains(.surfaceAction(surface: .singleton(.onboarding), offer: Wire.SurfaceID.singletonOffer, actionID: "set_font_ligatures", rowID: 0))
        }

        // 3. Rapid font Down then Up with NO intermediate echo: Menlo then Fira Code.
        sendKey(keyCode: 48, chars: "\t") // fontPicker
        sendKey(keyCode: 125, chars: "\u{F701}")
        sendKey(keyCode: 126, chars: "\u{F700}")
        try await waitUntil("rapid font Down/Up; fonts=\(fontActions())") {
            fontActions() == ["Menlo", "Fira Code"]
        }

        // 4. Rapid font size Up then Up on fontSizeDecrease with NO intermediate echo: two relative increases.
        sendKey(keyCode: 48, chars: "\t") // fontSizeDecrease
        sendKey(keyCode: 126, chars: "\u{F700}")
        sendKey(keyCode: 126, chars: "\u{F700}")
        try await waitUntil("rapid font size Up/Up; adjusts=\(fontSizeAdjustActions())") {
            fontSizeAdjustActions() == [0x01, 0x01] && absoluteFontSizeActions().isEmpty
        }

        // 5. Tab to Skip: Return forwards to BEAM (Finish) instead of cancelling/skipping.
        // fontSizeDecrease -> fontSizeField(1) -> fontSizeIncrease(2) -> copy(3) -> back(4) -> next(5) -> step(keys)(6) -> step(appearance)(7) -> skip(8)
        for tabIndex in 0..<8 {
            if tabIndex == 1 {
                try await waitUntil("fontSizeField became first responder before tabbing out") {
                    window.firstResponder is NSTextView
                }
            }
            if let fieldEditor = window.firstResponder as? NSTextView,
               let event = NSEvent.keyEvent(
                   with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                   windowNumber: window.windowNumber, context: nil,
                   characters: "\t", charactersIgnoringModifiers: "\t",
                   isARepeat: false, keyCode: 48
               ) {
                fieldEditor.keyDown(with: event)
            } else {
                sendKey(keyCode: 48, chars: "\t")
            }
            try await Task.sleep(for: .milliseconds(15))
            host.layoutSubtreeIfNeeded()
        }
        sendKey(keyCode: 36, chars: "\r")
        try await waitUntil("Return on Skip forwarded; returns=\(returnCount())") {
            returnCount() == 3
        }
        // Tabbing through untouched fontSizeField must NOT emit an absolute size override.
        #expect(fontSizeAdjustActions() == [0x01, 0x01])
        #expect(absoluteFontSizeActions().isEmpty)
        #expect(!actions.snapshot().contains(.surfaceAction(surface: .singleton(.onboarding), offer: Wire.SurfaceID.singletonOffer, actionID: "skip", rowID: 0)))
        #expect(!actions.snapshot().contains(.surfaceAction(surface: .singleton(.onboarding), offer: Wire.SurfaceID.singletonOffer, actionID: "cancel", rowID: 0)))

        // Space on Skip confirms focus actually landed on Skip.
        sendKey(keyCode: 49, chars: " ")
        try await waitUntil("Space on Skip triggered skip/cancel; actions=\(actions.snapshot())") {
            actions.snapshot().contains(.surfaceAction(surface: .singleton(.onboarding), offer: Wire.SurfaceID.singletonOffer, actionID: "skip", rowID: 0))
                || actions.snapshot().contains(.surfaceAction(surface: .singleton(.onboarding), offer: Wire.SurfaceID.singletonOffer, actionID: "cancel", rowID: 0))
        }
    }

    @Test("Onboarding orders mixed direct and relative theme/size selections without BEAM echo")
    func onboardingMixedDirectAndRelativeMovesWithoutEcho() async throws {
        let application = try await FocusTestApplicationScope("onboarding_mixed_direct_relative")
        defer { application.close() }
        let actions = RecordedOutboundActions()
        let context = try FocusReplayWindowContext(onOutboundAction: { action in
            actions.append(action)
        })
        defer { context.close() }
        let window = context.window
        let host = context.host
        let editor = context.editor
        let gui = context.gui

        try await context.waitUntilAttached()

        let steps = try ConformanceCorpus.loadSteps("focus/picker_open_close.json")
        let initial = try #require(steps.first?["payload_base64"] as? String)
        context.dispatchRecorded(try #require(Data(base64Encoded: initial)))
        context.dispatcher.promoteVisibleEditorSnapshot(try #require(context.dispatcher.committedEditorSnapshot))
        editor.focusPolicy.firstFrameDidRender()
        _ = editor.focusPolicy.requestPresentationFocus()
        _ = try await settle(kind: "editor_view", editor: editor, host: host, window: window,
                             application: application, observation: "initial editor focus")

        gui.onboardingState.update(snapshot: PreviewFixtures.onboardingSnapshot(
            stepIndex: 1,
            theme: "catppuccin_frappe",
            fontSize: 13
        ))

        func sendKey(keyCode: UInt16, chars: String) {
            if let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil,
                characters: chars, charactersIgnoringModifiers: chars,
                isARepeat: false, keyCode: keyCode
            ) {
                if let fieldEditor = window.firstResponder as? NSTextView {
                    fieldEditor.keyDown(with: event)
                } else {
                    editor.keyDown(with: event)
                }
            }
        }

        func themeActions() -> [String] {
            actions.snapshot().compactMap {
                if case .surfaceActionPayload(surface: .singleton(.onboarding), offer: Wire.SurfaceID.singletonOffer, actionID: "set_theme", rowID: 0, auxID: 0, payload: let id) = $0 { return id }
                return nil
            }
        }

        func fontSizeAdjustActions() -> [UInt8] {
            actions.snapshot().compactMap {
                if case .fontSizeAdjust(let direction) = $0 { return direction }
                return nil
            }
        }

        func absoluteFontSizeActions() -> [UInt8] {
            actions.snapshot().compactMap {
                if case .surfaceAction(surface: .singleton(.onboarding), offer: Wire.SurfaceID.singletonOffer, actionID: "set_font_size", rowID: let size) = $0 { return UInt8(size) }
                return nil
            }
        }

        func findField(in view: NSView, identifier: String) -> NSTextField? {
            if let field = view as? NSTextField, field.accessibilityIdentifier() == identifier {
                return field
            }
            for subview in view.subviews {
                if let found = findField(in: subview, identifier: identifier) { return found }
            }
            return nil
        }

        func waitUntil(timeoutIterations: Int = 100, _ message: String = "", sourceLocation: SourceLocation = #_sourceLocation, _ predicate: () -> Bool) async throws {
            for _ in 0..<timeoutIterations {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                if predicate() { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(predicate(), "\(message)", sourceLocation: sourceLocation)
        }

        try await waitUntil("onboarding mounted") {
            actions.snapshot().contains {
                if case .surfaceActionPayload(surface: .singleton(.onboarding), offer: Wire.SurfaceID.singletonOffer, actionID: "set_available_fonts", rowID: 0, auxID: 0, payload: _) = $0 { return true }
                return false
            }
        }

        // 1. Frappé -> j (Latte) -> Tab to Frappé -> Space (Frappé) -> j (Latte, NOT AstroDark).
        sendKey(keyCode: 38, chars: "j")
        sendKey(keyCode: 48, chars: "\t") // theme 0 (Frappé)
        sendKey(keyCode: 49, chars: " ")  // direct select Frappé
        sendKey(keyCode: 38, chars: "j")  // relative move from Frappé -> Latte
        try await waitUntil("mixed theme direct+relative; themes=\(themeActions())") {
            themeActions() == ["catppuccin_latte", "catppuccin_frappe", "catppuccin_latte"]
        }

        // 2. Consecutive Space activations on `+` stepper button without echo emit relative increases; field shows committed BEAM size until echo arrives.
        // theme 1 (Latte) -> theme 2(1) -> ligatures(2) -> fontPicker(3) -> fontSizeDecrease(4) -> fontSizeField(5) -> fontSizeIncrease(6)
        for _ in 0..<6 {
            sendKey(keyCode: 48, chars: "\t")
            try await Task.sleep(for: .milliseconds(15))
            host.layoutSubtreeIfNeeded()
        }
        sendKey(keyCode: 49, chars: " ")
        sendKey(keyCode: 49, chars: " ")
        try await waitUntil("consecutive + stepper increments without echo; adjusts=\(fontSizeAdjustActions())") {
            guard fontSizeAdjustActions() == [0x01, 0x01],
                  absoluteFontSizeActions().isEmpty,
                  let field = findField(in: host, identifier: "onboarding.fontSize") else { return false }
            return field.stringValue == "13"
        }

        // Applying the BEAM echo updates the displayed stepper field to 15.
        gui.onboardingState.update(snapshot: PreviewFixtures.onboardingSnapshot(
            stepIndex: 1,
            theme: "catppuccin_latte",
            fontSize: 15
        ))
        try await waitUntil("committed BEAM echo updated field to 15") {
            findField(in: host, identifier: "onboarding.fontSize")?.stringValue == "15"
        }
    }

    @Test("Opposite font adjustments coalesced at 71 pt keep stepper displaying 71 and + enabled")
    func onboardingOppositeFontAdjustmentsCoalescedAtBoundaryKeepStepperSynced() async throws {
        let application = try await FocusTestApplicationScope("onboarding_boundary_coalesce")
        defer { application.close() }
        let actions = RecordedOutboundActions()
        let context = try FocusReplayWindowContext(onOutboundAction: { action in
            actions.append(action)
        })
        defer { context.close() }
        let window = context.window
        let host = context.host
        let editor = context.editor
        let gui = context.gui

        try await context.waitUntilAttached()

        let steps = try ConformanceCorpus.loadSteps("focus/picker_open_close.json")
        let initial = try #require(steps.first?["payload_base64"] as? String)
        context.dispatchRecorded(try #require(Data(base64Encoded: initial)))
        context.dispatcher.promoteVisibleEditorSnapshot(try #require(context.dispatcher.committedEditorSnapshot))
        editor.focusPolicy.firstFrameDidRender()
        _ = editor.focusPolicy.requestPresentationFocus()
        _ = try await settle(kind: "editor_view", editor: editor, host: host, window: window,
                             application: application, observation: "initial editor focus")

        gui.onboardingState.update(snapshot: PreviewFixtures.onboardingSnapshot(
            stepIndex: 1,
            fontFamily: "Menlo",
            fontSize: 71
        ))

        func findField(in view: NSView, identifier: String) -> NSTextField? {
            if let field = view as? NSTextField, field.accessibilityIdentifier() == identifier {
                return field
            }
            for subview in view.subviews {
                if let found = findField(in: subview, identifier: identifier) { return found }
            }
            return nil
        }

        func sendKey(keyCode: UInt16, chars: String) {
            if let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil,
                characters: chars, charactersIgnoringModifiers: chars,
                isARepeat: false, keyCode: keyCode
            ) {
                if let fieldEditor = window.firstResponder as? NSTextView {
                    fieldEditor.keyDown(with: event)
                } else {
                    editor.keyDown(with: event)
                }
            }
        }

        func adjustActions() -> [UInt8] {
            actions.snapshot().compactMap {
                if case .fontSizeAdjust(let dir) = $0 { return dir }
                return nil
            }
        }

        func waitUntil(timeoutIterations: Int = 100, _ message: String = "", sourceLocation: SourceLocation = #_sourceLocation, _ predicate: () -> Bool) async throws {
            for _ in 0..<timeoutIterations {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                if predicate() { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(predicate(), "\(message)", sourceLocation: sourceLocation)
        }

        try await waitUntil("onboarding mounted at 71 pt") {
            findField(in: host, identifier: "onboarding.fontSize")?.stringValue == "71"
        }

        // Focus `+` stepper: theme(0,1,2) -> ligatures -> fontPicker -> fontSizeDecrease -> fontSizeField -> fontSizeIncrease
        for tabIndex in 0..<8 {
            if tabIndex == 7 {
                try await waitUntil("fontSizeField became first responder") {
                    window.firstResponder is NSTextView
                }
            }
            sendKey(keyCode: 48, chars: "\t")
            try await Task.sleep(for: .milliseconds(15))
            host.layoutSubtreeIfNeeded()
        }

        final class MenuZoomOutTarget: NSObject {
            let onAdjust: (UInt8) -> Void
            init(_ onAdjust: @escaping (UInt8) -> Void) { self.onAdjust = onAdjust }
            @objc func zoomOut(_ sender: Any?) { onAdjust(0x00) }
        }
        let target = MenuZoomOutTarget { direction in
            actions.append(.fontSizeAdjust(direction: direction))
        }
        let menu = NSMenu(title: "View")
        let decItem = NSMenuItem(title: "Decrease Font Size", action: #selector(MenuZoomOutTarget.zoomOut(_:)), keyEquivalent: "-")
        decItem.keyEquivalentModifierMask = .command
        decItem.target = target
        menu.addItem(decItem)

        let cmdMinus = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0,
            windowNumber: window.windowNumber, context: nil,
            characters: "-", charactersIgnoringModifiers: "-", isARepeat: false, keyCode: 27
        ))

        // Press Space on `+` (71 -> 72), then ⌘- (72 -> 71) with NO intermediate 72 pt frame.
        sendKey(keyCode: 49, chars: " ")
        #expect(menu.performKeyEquivalent(with: cmdMinus))

        // Present only the final coalesced 71 pt snapshot.
        gui.onboardingState.update(snapshot: PreviewFixtures.onboardingSnapshot(
            stepIndex: 1,
            fontFamily: "Menlo",
            fontSize: 71
        ))
        try await waitUntil("stepper stayed at 71 with [0x01, 0x00]; adjusts=\(adjustActions())") {
            adjustActions() == [0x01, 0x00]
                && findField(in: host, identifier: "onboarding.fontSize")?.stringValue == "71"
        }

        // Shift+Tab into fontSizeField and Tab back to confirm `+` stayed in orderedControls(),
        // then Space emits a third relative increase.
        if let backtab = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.shift], timestamp: 0,
            windowNumber: window.windowNumber, context: nil,
            characters: "\u{19}", charactersIgnoringModifiers: "\u{19}",
            isARepeat: false, keyCode: 48
        ) {
            editor.keyDown(with: backtab)
        }
        try await waitUntil("Shift+Tab reached fontSizeField") {
            window.firstResponder is NSTextView
        }
        sendKey(keyCode: 48, chars: "\t")
        try await waitUntil("Tab returned from fontSizeField to +") {
            !(window.firstResponder is NSTextView)
        }
        sendKey(keyCode: 49, chars: " ")
        try await waitUntil("subsequent + Space emitted third adjust; adjusts=\(adjustActions())") {
            adjustActions() == [0x01, 0x00, 0x01]
        }

        // Case 2: At 13 pt, type 14 + Return, then ⌘- before any 14 pt frame; only coalesced 13 pt arrives.
        // Idle field must display committed 13 (not the submitted 14).
        gui.onboardingState.update(snapshot: PreviewFixtures.onboardingSnapshot(
            stepIndex: 1,
            fontFamily: "Menlo",
            fontSize: 13
        ))
        try await waitUntil("reset to 13 pt") {
            findField(in: host, identifier: "onboarding.fontSize")?.stringValue == "13"
        }
        if let backtab = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.shift], timestamp: 0,
            windowNumber: window.windowNumber, context: nil,
            characters: "\u{19}", charactersIgnoringModifiers: "\u{19}",
            isARepeat: false, keyCode: 48
        ) {
            editor.keyDown(with: backtab)
        }
        var sizeField: NSTextField?
        try await waitUntil("fontSizeField focused for typed 14") {
            guard let field = findField(in: host, identifier: "onboarding.fontSize"),
                  window.firstResponder === field || window.firstResponder === field.currentEditor()
            else { return false }
            sizeField = field
            return true
        }
        let field = try #require(sizeField)
        if let fieldEditor = field.currentEditor() {
            fieldEditor.selectAll(nil)
            fieldEditor.insertText("1")
            fieldEditor.insertText("4")
        }
        sendKey(keyCode: 36, chars: "\r")
        #expect(menu.performKeyEquivalent(with: cmdMinus))

        try await waitUntil("typed 14 and ⌘- sent; actions=\(actions.snapshot())") {
            let relevant = actions.snapshot().filter {
                switch $0 {
                case .surfaceAction(surface: .singleton(.onboarding), offer: Wire.SurfaceID.singletonOffer, actionID: "set_font_size", rowID: 14): return true
                case .fontSizeAdjust(let d) where d == 0x00: return true
                default: return false
                }
            }
            return relevant.contains(.surfaceAction(surface: .singleton(.onboarding), offer: Wire.SurfaceID.singletonOffer, actionID: "set_font_size", rowID: 14))
                && relevant.filter { $0 == .fontSizeAdjust(direction: 0x00) }.count >= 2
        }

        // Present only the final coalesced 13 pt snapshot.
        gui.onboardingState.update(snapshot: PreviewFixtures.onboardingSnapshot(
            stepIndex: 1,
            fontFamily: "Menlo",
            fontSize: 13
        ))
        try await waitUntil("idle field stayed synced to committed 13 after coalesced 14 + ⌘-; value=\(String(describing: findField(in: host, identifier: "onboarding.fontSize")?.stringValue))") {
            findField(in: host, identifier: "onboarding.fontSize")?.stringValue == "13"
        }
    }

    @Test("Mixing ⌘+ menu zoom and Setup + stepper without echo applies both relative increments to 15 pt")
    func onboardingMixedMenuZoomAndStepperSavesBothIncrements() async throws {
        let application = try await FocusTestApplicationScope("onboarding_mixed_zoom_stepper")
        defer { application.close() }
        let actions = RecordedOutboundActions()
        let context = try FocusReplayWindowContext(onOutboundAction: { action in
            actions.append(action)
        })
        defer { context.close() }
        let window = context.window
        let host = context.host
        let editor = context.editor
        let gui = context.gui

        try await context.waitUntilAttached()

        let steps = try ConformanceCorpus.loadSteps("focus/picker_open_close.json")
        let initial = try #require(steps.first?["payload_base64"] as? String)
        context.dispatchRecorded(try #require(Data(base64Encoded: initial)))
        context.dispatcher.promoteVisibleEditorSnapshot(try #require(context.dispatcher.committedEditorSnapshot))
        editor.focusPolicy.firstFrameDidRender()
        _ = editor.focusPolicy.requestPresentationFocus()
        _ = try await settle(kind: "editor_view", editor: editor, host: host, window: window,
                             application: application, observation: "initial editor focus")

        let initialSize: UInt8 = 13
        gui.onboardingState.update(snapshot: PreviewFixtures.onboardingSnapshot(
            stepIndex: 1,
            fontFamily: "Menlo",
            fontSize: initialSize
        ))

        func sendKey(keyCode: UInt16, chars: String) {
            if let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil,
                characters: chars, charactersIgnoringModifiers: chars,
                isARepeat: false, keyCode: keyCode
            ) {
                if let fieldEditor = window.firstResponder as? NSTextView {
                    fieldEditor.keyDown(with: event)
                } else {
                    editor.keyDown(with: event)
                }
            }
        }

        func waitUntil(timeoutIterations: Int = 100, _ message: String = "", sourceLocation: SourceLocation = #_sourceLocation, _ predicate: () -> Bool) async throws {
            for _ in 0..<timeoutIterations {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                if predicate() { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(predicate(), "\(message)", sourceLocation: sourceLocation)
        }

        try await waitUntil("onboarding mounted") {
            actions.snapshot().contains {
                if case .surfaceActionPayload(surface: .singleton(.onboarding), offer: Wire.SurfaceID.singletonOffer, actionID: "set_available_fonts", rowID: 0, auxID: 0, payload: _) = $0 { return true }
                return false
            }
        }

        // Focus `+` stepper: theme(0,1,2) -> ligatures -> fontPicker -> fontSizeDecrease -> fontSizeField -> fontSizeIncrease
        for tabIndex in 0..<8 {
            if tabIndex == 7 {
                try await waitUntil("fontSizeField became first responder") {
                    window.firstResponder is NSTextView
                }
            }
            sendKey(keyCode: 48, chars: "\t")
            try await Task.sleep(for: .milliseconds(15))
            host.layoutSubtreeIfNeeded()
        }

        // Wire menu ⌘+ to emit .fontSizeAdjust(direction: 0x01) with NO snapshot echo before clicking `+` and Return.
        final class MenuZoomTarget: NSObject {
            let onAdjust: (UInt8) -> Void
            init(_ onAdjust: @escaping (UInt8) -> Void) { self.onAdjust = onAdjust }
            @objc func zoomIn(_ sender: Any?) { onAdjust(0x01) }
        }
        let target = MenuZoomTarget { direction in
            actions.append(.fontSizeAdjust(direction: direction))
        }
        let menu = NSMenu(title: "View")
        let incItem = NSMenuItem(title: "Increase Font Size", action: #selector(MenuZoomTarget.zoomIn(_:)), keyEquivalent: "+")
        incItem.keyEquivalentModifierMask = .command
        incItem.target = target
        menu.addItem(incItem)

        let cmdPlus = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0,
            windowNumber: window.windowNumber, context: nil,
            characters: "+", charactersIgnoringModifiers: "+", isARepeat: false, keyCode: 24
        ))

        // ⌘+ then Space on `+` then Return (Finish) with zero intermediate BEAM snapshot.
        #expect(menu.performKeyEquivalent(with: cmdPlus))
        sendKey(keyCode: 49, chars: " ")
        sendKey(keyCode: 36, chars: "\r")

        try await waitUntil("two relative increments and Return sent; actions=\(actions.snapshot())") {
            let snap = actions.snapshot()
            let adjusts = snap.compactMap { action -> UInt8? in
                if case .fontSizeAdjust(let dir) = action { return dir }
                return nil
            }
            let returns = snap.filter {
                if case .keyPress(let cp, let mods, _, _) = $0 { return cp == 13 && mods == 0 }
                return false
            }.count
            return adjusts == [0x01, 0x01] && returns == 1
        }

        // Replay the exact outbound stream through BEAM semantics and verify Finish saves 15 pt.
        var replayedSize = Int(initialSize)
        for action in actions.snapshot() {
            switch action {
            case .fontSizeAdjust(let dir):
                if dir == 0x01 {
                    replayedSize = min(OnboardingView.maxFontSize, replayedSize + 1)
                } else if dir == 0x00 {
                    replayedSize = max(OnboardingView.minFontSize, replayedSize - 1)
                }
            case .surfaceAction(surface: .singleton(.onboarding), offer: Wire.SurfaceID.singletonOffer, actionID: "set_font_size", rowID: let absolute):
                replayedSize = min(OnboardingView.maxFontSize, max(OnboardingView.minFontSize, Int(absolute)))
            default:
                break
            }
        }
        #expect(replayedSize == 15)
    }

    @Test("Explicitly submitting the displayed font size after ⌘+ sends an absolute override")
    func onboardingMenuZoomFollowedByExplicitSameSizeSubmission() async throws {
        let application = try await FocusTestApplicationScope("onboarding_zoom_then_same_size")
        defer { application.close() }
        let actions = RecordedOutboundActions()
        let context = try FocusReplayWindowContext(onOutboundAction: { action in
            actions.append(action)
        })
        defer { context.close() }
        let window = context.window
        let host = context.host
        let editor = context.editor
        let gui = context.gui

        try await context.waitUntilAttached()

        let steps = try ConformanceCorpus.loadSteps("focus/picker_open_close.json")
        let initial = try #require(steps.first?["payload_base64"] as? String)
        context.dispatchRecorded(try #require(Data(base64Encoded: initial)))
        context.dispatcher.promoteVisibleEditorSnapshot(try #require(context.dispatcher.committedEditorSnapshot))
        editor.focusPolicy.firstFrameDidRender()
        _ = editor.focusPolicy.requestPresentationFocus()
        _ = try await settle(kind: "editor_view", editor: editor, host: host, window: window,
                             application: application, observation: "initial editor focus")

        let initialSize: UInt8 = 13
        gui.onboardingState.update(snapshot: PreviewFixtures.onboardingSnapshot(
            stepIndex: 1,
            fontFamily: "Menlo",
            fontSize: initialSize
        ))

        func findField(in view: NSView, identifier: String) -> NSTextField? {
            if let field = view as? NSTextField, field.accessibilityIdentifier() == identifier {
                return field
            }
            for subview in view.subviews {
                if let found = findField(in: subview, identifier: identifier) { return found }
            }
            return nil
        }

        func sendKey(keyCode: UInt16, chars: String) {
            if let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil,
                characters: chars, charactersIgnoringModifiers: chars,
                isARepeat: false, keyCode: keyCode
            ) {
                if let fieldEditor = window.firstResponder as? NSTextView {
                    fieldEditor.keyDown(with: event)
                } else {
                    editor.keyDown(with: event)
                }
            }
        }

        func waitUntil(timeoutIterations: Int = 100, _ message: String = "", sourceLocation: SourceLocation = #_sourceLocation, _ predicate: () -> Bool) async throws {
            for _ in 0..<timeoutIterations {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                if predicate() { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(predicate(), "\(message)", sourceLocation: sourceLocation)
        }

        try await waitUntil("onboarding mounted") {
            actions.snapshot().contains {
                if case .surfaceActionPayload(surface: .singleton(.onboarding), offer: Wire.SurfaceID.singletonOffer, actionID: "set_available_fonts", rowID: 0, auxID: 0, payload: _) = $0 { return true }
                return false
            }
        }

        // Invoke ⌘+ via View menu with NO intermediate snapshot.
        final class MenuZoomTarget: NSObject {
            let onAdjust: (UInt8) -> Void
            init(_ onAdjust: @escaping (UInt8) -> Void) { self.onAdjust = onAdjust }
            @objc func zoomIn(_ sender: Any?) { onAdjust(0x01) }
        }
        let target = MenuZoomTarget { direction in
            actions.append(.fontSizeAdjust(direction: direction))
        }
        let menu = NSMenu(title: "View")
        let incItem = NSMenuItem(title: "Increase Font Size", action: #selector(MenuZoomTarget.zoomIn(_:)), keyEquivalent: "+")
        incItem.keyEquivalentModifierMask = .command
        incItem.target = target
        menu.addItem(incItem)

        let cmdPlus = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0,
            windowNumber: window.windowNumber, context: nil,
            characters: "+", charactersIgnoringModifiers: "+", isARepeat: false, keyCode: 24
        ))
        #expect(menu.performKeyEquivalent(with: cmdPlus))

        // Tab to fontSizeField: theme(0,1,2) -> ligatures -> fontPicker -> fontSizeDecrease -> fontSizeField.
        for _ in 0..<7 {
            sendKey(keyCode: 48, chars: "\t")
            try await Task.sleep(for: .milliseconds(15))
            host.layoutSubtreeIfNeeded()
        }
        var sizeField: NSTextField?
        try await waitUntil("fontSizeField focused") {
            guard let field = findField(in: host, identifier: "onboarding.fontSize"),
                  window.firstResponder === field || window.firstResponder === field.currentEditor()
            else { return false }
            sizeField = field
            return true
        }
        let field = try #require(sizeField)
        if let fieldEditor = field.currentEditor() {
            fieldEditor.selectAll(nil)
            fieldEditor.insertText("1")
            fieldEditor.insertText("3")
        } else {
            field.stringValue = "13"
        }
        sendKey(keyCode: 36, chars: "\r")

        try await waitUntil("explicit 13 submitted after ⌘+; actions=\(actions.snapshot())") {
            let relevant = actions.snapshot().filter {
                switch $0 {
                case .fontSizeAdjust: return true
                case .surfaceAction(surface: .singleton(.onboarding), offer: Wire.SurfaceID.singletonOffer, actionID: "set_font_size", rowID: _): return true
                default: return false
                }
            }
            return relevant == [.fontSizeAdjust(direction: 0x01), .surfaceAction(surface: .singleton(.onboarding), offer: Wire.SurfaceID.singletonOffer, actionID: "set_font_size", rowID: 13)]
        }

        // Replay outbound actions: final saved size must be 13, not 14.
        var replayedSize = Int(initialSize)
        for action in actions.snapshot() {
            switch action {
            case .fontSizeAdjust(let dir):
                if dir == 0x01 {
                    replayedSize = min(OnboardingView.maxFontSize, replayedSize + 1)
                } else if dir == 0x00 {
                    replayedSize = max(OnboardingView.minFontSize, replayedSize - 1)
                }
            case .surfaceAction(surface: .singleton(.onboarding), offer: Wire.SurfaceID.singletonOffer, actionID: "set_font_size", rowID: let absolute):
                replayedSize = min(OnboardingView.maxFontSize, max(OnboardingView.minFontSize, Int(absolute)))
            default:
                break
            }
        }
        #expect(replayedSize == 13)
    }

    @Test("Onboarding ⌘+ and ⌘- view menu zoom updates the stepper and code sample")
    func onboardingCommandZoomUpdatesStepperAndCodeSample() async throws {
        let application = try await FocusTestApplicationScope("onboarding_cmd_zoom")
        defer { application.close() }
        let actions = RecordedOutboundActions()
        let context = try FocusReplayWindowContext(onOutboundAction: { action in
            actions.append(action)
        })
        defer { context.close() }
        let window = context.window
        let host = context.host
        let editor = context.editor
        let gui = context.gui

        window.setContentSize(NSSize(width: 1160, height: 800))
        host.frame = NSRect(origin: .zero, size: NSSize(width: 1160, height: 800))
        try await context.waitUntilAttached()

        let steps = try ConformanceCorpus.loadSteps("focus/picker_open_close.json")
        let initial = try #require(steps.first?["payload_base64"] as? String)
        context.dispatchRecorded(try #require(Data(base64Encoded: initial)))
        context.dispatcher.promoteVisibleEditorSnapshot(try #require(context.dispatcher.committedEditorSnapshot))
        editor.focusPolicy.firstFrameDidRender()
        _ = editor.focusPolicy.requestPresentationFocus()
        _ = try await settle(kind: "editor_view", editor: editor, host: host, window: window,
                             application: application, observation: "initial editor focus")

        var currentSize: UInt8 = 16
        gui.onboardingState.update(snapshot: PreviewFixtures.onboardingSnapshot(
            stepIndex: 1,
            fontFamily: "Menlo",
            fontSize: currentSize
        ))

        func findField(in view: NSView, identifier: String) -> NSTextField? {
            if let field = view as? NSTextField, field.accessibilityIdentifier() == identifier {
                return field
            }
            for subview in view.subviews {
                if let found = findField(in: subview, identifier: identifier) { return found }
            }
            return nil
        }

        func findCodeSampleDocumentHeight(in view: NSView) -> CGFloat? {
            if let scroll = view as? NSScrollView,
               let doc = scroll.documentView,
               scroll.bounds.height <= OnboardingMetrics.codeSampleMaxHeight + 2,
               doc.bounds.height > 40,
               doc.bounds.height <= OnboardingMetrics.codeSampleMaxHeight + 2 {
                return doc.bounds.height
            }
            for subview in view.subviews {
                if let found = findCodeSampleDocumentHeight(in: subview) { return found }
            }
            return nil
        }

        func waitUntil(timeoutIterations: Int = 100, _ message: String = "", sourceLocation: SourceLocation = #_sourceLocation, _ predicate: () -> Bool) async throws {
            for _ in 0..<timeoutIterations {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                if predicate() { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(predicate(), "\(message)", sourceLocation: sourceLocation)
        }

        var initialSampleHeight: CGFloat?
        try await waitUntil("onboarding mounted at 16 pt") {
            initialSampleHeight = findCodeSampleDocumentHeight(in: host)
            return findField(in: host, identifier: "onboarding.fontSize")?.stringValue == "16"
                && initialSampleHeight != nil
        }
        let baselineHeight = try #require(initialSampleHeight)

        // Editor must yield ⌘+ and ⌘- to the View menu while Setup is open.
        let cmdPlus = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0,
            windowNumber: window.windowNumber, context: nil,
            characters: "+", charactersIgnoringModifiers: "+", isARepeat: false, keyCode: 24
        ))
        let cmdMinus = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0,
            windowNumber: window.windowNumber, context: nil,
            characters: "-", charactersIgnoringModifiers: "-", isARepeat: false, keyCode: 27
        ))
        #expect(!editor.performKeyEquivalent(with: cmdPlus))
        #expect(!editor.performKeyEquivalent(with: cmdMinus))

        // Mirror MingaApp's View menu shortcuts and simulate BEAM's GuiActionHandler echo on .fontSizeAdjust.
        final class MenuZoomTarget: NSObject {
            let onAdjust: (UInt8) -> Void
            init(_ onAdjust: @escaping (UInt8) -> Void) { self.onAdjust = onAdjust }
            @objc func zoomIn(_ sender: Any?) { onAdjust(0x01) }
            @objc func zoomOut(_ sender: Any?) { onAdjust(0x00) }
        }
        let target = MenuZoomTarget { direction in
            let action: OutboundAction = .fontSizeAdjust(direction: direction)
            actions.append(action)
            if direction == 0x01 {
                currentSize = min(UInt8(OnboardingView.maxFontSize), currentSize + 1)
            } else if direction == 0x00 {
                currentSize = max(UInt8(OnboardingView.minFontSize), currentSize - 1)
            }
            gui.onboardingState.update(snapshot: PreviewFixtures.onboardingSnapshot(
                stepIndex: 1,
                fontFamily: "Menlo",
                fontSize: currentSize
            ))
        }
        let menu = NSMenu(title: "View")
        let incItem = NSMenuItem(title: "Increase Font Size", action: #selector(MenuZoomTarget.zoomIn(_:)), keyEquivalent: "+")
        incItem.keyEquivalentModifierMask = .command
        incItem.target = target
        let decItem = NSMenuItem(title: "Decrease Font Size", action: #selector(MenuZoomTarget.zoomOut(_:)), keyEquivalent: "-")
        decItem.keyEquivalentModifierMask = .command
        decItem.target = target
        menu.addItem(incItem)
        menu.addItem(decItem)

        #expect(menu.performKeyEquivalent(with: cmdPlus))
        try await waitUntil("⌘+ updated stepper to 17 and grew code sample height (baseline=\(baselineHeight))") {
            guard findField(in: host, identifier: "onboarding.fontSize")?.stringValue == "17",
                  let grown = findCodeSampleDocumentHeight(in: host) else { return false }
            return grown > baselineHeight
        }
        #expect(actions.snapshot().contains(.fontSizeAdjust(direction: 0x01)))

        #expect(menu.performKeyEquivalent(with: cmdMinus))
        try await waitUntil("⌘- updated stepper back to 16 and restored code sample height (baseline=\(baselineHeight))") {
            guard findField(in: host, identifier: "onboarding.fontSize")?.stringValue == "16",
                  let restored = findCodeSampleDocumentHeight(in: host) else { return false }
            return abs(restored - baselineHeight) <= 1
        }
        #expect(actions.snapshot().contains(.fontSizeAdjust(direction: 0x00)))
    }

    @MainActor @Observable final class OnboardingTitleChromeBox {
        var chrome: WindowChrome
        init(_ chrome: WindowChrome) { self.chrome = chrome }
    }

    @Test("Opening onboarding with a focused file shows Setup in both title bar and window title, then restores on exit")
    func onboardingOverridesFocusedFileTitleAndRestores() async throws {
        let application = try await FocusTestApplicationScope("onboarding_window_title")
        defer { application.close() }

        struct HostedTitleRoot: View {
            let gui: GUIState
            let box: OnboardingTitleChromeBox
            var body: some View {
                ContentView(
                    gui: gui,
                    encoder: { nil },
                    editorGeometry: { .preview },
                    chrome: box.chrome,
                    onAgentChatVisibleChange: { _ in }
                ) {
                    Color.clear
                }
            }
        }

        let gui = GUIState()
        let file = GUIFileIdentity(basename: "retry.ex", directory: "lib/minga_agent", isFocused: true)
        _ = gui.presentFocusedFile(file)
        let box = OnboardingTitleChromeBox(WindowChrome(isFullScreen: false, title: "retry.ex — minga_agent", backgroundIsDark: true))

        let recorder = AnatomyPartRecorder()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 640),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let controller = NSHostingController(rootView: HostedTitleRoot(gui: gui, box: box).environment(\.anatomyPartRecorder, recorder))
        let host = controller.view
        window.contentViewController = controller
        window.makeKeyAndOrderFront(nil)
        defer {
            window.contentViewController = nil
            window.close()
        }

        func waitUntil(timeoutIterations: Int = 100, _ message: String = "", sourceLocation: SourceLocation = #_sourceLocation, _ predicate: () -> Bool) async throws {
            for _ in 0..<timeoutIterations {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                if predicate() { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(predicate(), "\(message)", sourceLocation: sourceLocation)
        }

        func hasRenderedPart(_ name: String, text: String? = nil) -> Bool {
            recorder.frames.contains { $0.name == name && (text == nil || $0.text == text) }
        }

        try await waitUntil("initial file title on window") {
            window.title.contains("retry.ex") && hasRenderedPart("titleBar.basename", text: "retry.ex")
        }

        gui.onboardingState.update(snapshot: PreviewFixtures.onboardingSnapshot(stepIndex: 0))
        box.chrome = WindowChrome(isFullScreen: false, title: "minga · Setup", backgroundIsDark: true)

        try await waitUntil("onboarding Setup title in title bar and window title (window.title=\(window.title), parts=\(recorder.frames.map { "\($0.name)=\($0.text)" }))") {
            window.title == "minga · Setup"
                && !hasRenderedPart("titleBar.basename")
                && hasRenderedPart("titleBar.semanticTitle", text: "minga · Setup")
        }

        gui.onboardingState.hide()
        box.chrome = WindowChrome(isFullScreen: false, title: "retry.ex — minga_agent", backgroundIsDark: true)

        try await waitUntil("restored file title after onboarding exit (window.title=\(window.title), parts=\(recorder.frames.map { "\($0.name)=\($0.text)" }))") {
            window.title.contains("retry.ex")
                && hasRenderedPart("titleBar.basename", text: "retry.ex")
                && !hasRenderedPart("titleBar.semanticTitle")
        }
    }

    @Test("Wide and narrow short onboarding windows expose persistent status to VoiceOver and keep controls reachable")
    func onboardingNarrowWindowExposesOverflowWarnings() async throws {
        let application = try await FocusTestApplicationScope("onboarding_narrow_overflow_warnings")
        defer { application.close() }

        let recorder = AnatomyPartRecorder()
        let context = try FocusReplayWindowContext(
            chrome: WindowChrome(isFullScreen: false, title: "minga · Setup", backgroundIsDark: true),
            anatomyPartRecorder: recorder
        )
        defer { context.close() }
        let gui = context.gui
        let editor = context.editor
        let host = context.host
        let window = context.window
        window.setContentSize(NSSize(width: 1200, height: 700))
        host.frame = NSRect(origin: .zero, size: NSSize(width: 1200, height: 700))
        try await context.waitUntilAttached()

        func seg(_ id: Int, _ text: String, kind: String, compact: String? = nil, state: SpineState? = nil, label: String = "", icon: String = "") -> Wire.StatusBarSegment {
            Wire.StatusBarSegment(
                id: id, kind: kind, text: text,
                fgColor: 0xFFFFFF, bgColor: 0x000000, attrs: 0,
                command: "", drop: 0, compact: compact,
                state: state, key: "", label: label, icon: icon, detail: ""
            )
        }

        gui.statusBarState.modelineLeftSegments = [
            seg(0, "NORMAL", kind: "mode", label: "Normal mode"),
            seg(1, "1 needs you", kind: "needs_you", compact: "1", state: .needsYou, label: "1 agent needs you"),
            seg(2, "Welcome", kind: "filename", label: "Welcome"),
            seg(3, "config: defaults", kind: "problem", label: "Config did not load", icon: "problem"),
            seg(4, "elixir-ls failed", kind: "problem", compact: "LSP failed", label: "elixir-ls failed", icon: "problem"),
            seg(5, "Parser failed", kind: "problem", label: "Parser failed", icon: "problem"),
            seg(6, "dev-gpu: upgrade required", kind: "problem", state: .failed, label: "dev-gpu: upgrade required", icon: "problem")
        ]
        gui.statusBarState.modelineRightSegments = [
            seg(7, "1 of 2", kind: "position", label: "Step 1 of 2")
        ]
        gui.onboardingState.update(snapshot: PreviewFixtures.onboardingSnapshot(stepIndex: 0))

        func waitUntil(timeoutIterations: Int = 100, _ message: String = "", sourceLocation: SourceLocation = #_sourceLocation, _ predicate: () -> Bool) async throws {
            for _ in 0..<timeoutIterations {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                if predicate() { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(predicate(), "\(message)", sourceLocation: sourceLocation)
        }

        func hasPart(_ name: String, text: String? = nil) -> Bool {
            recorder.frames.contains { $0.name == name && (text == nil || $0.text == text) }
        }

        func findAccessibilityView(in view: NSView, identifier: String) -> NSView? {
            if view.accessibilityIdentifier() == identifier { return view }
            for sub in view.subviews {
                if let found = findAccessibilityView(in: sub, identifier: identifier) { return found }
            }
            return nil
        }

        // 1. Wide window: all warnings fit in the modeline, yet VoiceOver still reads step count + every warning on the wizard side.
        #expect(StatusBarView.onboardingOverflowSegments(for: gui.statusBarState, width: 1200).isEmpty)
        try await waitUntil("wide onboarding exposes status summary to VoiceOver") {
            guard let summaryView = findAccessibilityView(in: host, identifier: "onboarding.statusSummary"),
                  let label = summaryView.accessibilityLabel() else { return false }
            return label.contains("Step 1 of 2")
                && label.contains("1 needs you")
                && label.contains("config: defaults")
                && label.contains("elixir-ls failed")
                && label.contains("Parser failed")
                && label.contains("dev-gpu: upgrade required")
        }

        // 2. Narrow, short window with extra failing hosts: step count stays visible, More stays hidden,
        // overflow warnings expand inside the scrollable body, and the pinned footer stays inside window bounds.
        gui.statusBarState.modelineLeftSegments.append(contentsOf: [
            seg(8, "gpu-east-1: upgrade required", kind: "problem", state: .failed, label: "gpu-east-1: upgrade required", icon: "problem"),
            seg(9, "gpu-west-2: upgrade required", kind: "problem", state: .failed, label: "gpu-west-2: upgrade required", icon: "problem"),
            seg(10, "gpu-central-3: upgrade required", kind: "problem", state: .failed, label: "gpu-central-3: upgrade required", icon: "problem")
        ])
        window.setContentSize(NSSize(width: 420, height: 460))
        host.frame = NSRect(origin: .zero, size: NSSize(width: 420, height: 460))

        try await waitUntil("step count kept, More hidden, and Setup warning toggle mounted (parts=\(recorder.frames.map { "\($0.name)=\($0.text)" }))") {
            hasPart("modeline.segment", text: "position: 1 of 2")
                && hasPart("onboarding.statusWarningsToggle", text: "Show ›")
                && !hasPart("modeline.control", text: "More ›")
        }

        let expectedOverflow = StatusBarView.onboardingOverflowSegments(for: gui.statusBarState, width: 420)
        #expect(!expectedOverflow.isEmpty)
        #expect(!expectedOverflow.contains { $0.text == "1 of 2" })

        let tabEvent = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: "\t", charactersIgnoringModifiers: "\t",
            isARepeat: false, keyCode: 48
        ))
        // Step 1 controls: 2 editing model cards, Next, 2 steps, Skip, then statusWarnings.
        for _ in 0..<7 {
            #expect(editor.focusPolicy.handleModalKeyDown(tabEvent))
        }
        let spaceEvent = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: " ", charactersIgnoringModifiers: " ",
            isARepeat: false, keyCode: 49
        ))
        #expect(editor.focusPolicy.handleModalKeyDown(spaceEvent))

        try await waitUntil("overflow warnings expanded inside scrollable body while footer and body stay reachable (parts=\(recorder.frames.map { "\($0.name)=\($0.text)" }))") {
            guard hasPart("onboarding.statusWarningsToggle", text: "Hide"),
                  expectedOverflow.allSatisfy({ hasPart("onboarding.statusWarning", text: $0.text) }),
                  let footer = recorder.frames.first(where: { $0.name == "onboarding.footer" }),
                  let body = recorder.frames.first(where: { $0.name == "onboarding.body" }) else {
                return false
            }
            return footer.frame.height > 0 && footer.frame.maxY <= 460 && body.frame.height > 0
        }
    }

    enum NarrowSwitcherCase: CaseIterable, Sendable {
        case ordinary, manyFiles, longTitleAndPrefix
    }

    @Test("The mounted switcher gives its query usable width without widening the modeline",
          arguments: NarrowSwitcherCase.allCases)
    func narrowSwitcherKeepsModelineWidth(_ scenario: NarrowSwitcherCase) async throws {
        let application = try await FocusTestApplicationScope("switcher_narrow_width_\(scenario)")
        defer { application.close() }
        let recorder = AnatomyPartRecorder()
        // Isolate the drawer's minimum width from the windowed title bar's clearance.
        let context = try FocusReplayWindowContext(
            chrome: WindowChrome(isFullScreen: true, title: "Minga", backgroundIsDark: true),
            anatomyPartRecorder: recorder
        )
        defer { context.close() }
        try await context.waitUntilAttached()
        let dispatcher = context.dispatcher
        let editor = context.editor
        let window = context.window
        let host = context.host

        let steps = try ConformanceCorpus.loadSteps("focus/picker_open_close.json")
        let initial = try #require(steps.first?["payload_base64"] as? String)
        context.dispatchRecorded(try #require(Data(base64Encoded: initial)))
        dispatcher.promoteVisibleEditorSnapshot(try #require(dispatcher.committedEditorSnapshot))
        editor.focusPolicy.firstFrameDidRender()
        _ = editor.focusPolicy.requestPresentationFocus()
        let title = scenario == .longTitleAndPrefix ? "Find files across the selected workspace" : "Find file"
        let prefix = scenario == .longTitleAndPrefix ? "project-only" : ""
        let filtered: UInt16 = scenario == .ordinary ? 2 : 387
        let total: UInt16 = scenario == .ordinary ? 2 : 928

        let pickerItems: [Wire.PickerItem] = [
            Wire.PickerItem(iconColor: 0, flags: 0, label: "alpha.txt", description: "", annotation: "", matchPositions: [], activationID: 17),
            Wire.PickerItem(iconColor: 0, flags: 0, label: "beta.txt", description: "", annotation: "", matchPositions: [], activationID: 82),
        ]
        let pickerHints: [Wire.KeyHint] = [
            Wire.KeyHint(keys: "⌃T", word: "pin"),
            Wire.KeyHint(keys: "⌃V", word: "split"),
        ]
        context.commit(frameSeq: 2, [], focus: .init(responder: 1, surface: 8, windowID: 1, generation: 3), chrome: CoreFrameHarness.picker(.init(
            filteredCount: filtered, totalCount: total, title: title, items: pickerItems, modePrefix: prefix,
            queryGeneration: 3, activationGeneration: 7, hints: pickerHints, presentation: .switcher
        )))
        dispatcher.promoteVisibleEditorSnapshot(try #require(dispatcher.committedEditorSnapshot))

        let responder = try await settle(kind: "picker_query", editor: editor, host: host, window: window,
                                         application: application, observation: "switcher opened")
        let field = try #require(responder as? NSTextField)
        var names = ["drawer", "modeline", "drawer.header", "drawer.title", "prompt.query", "drawer.count", "drawer.hints"]
        if !prefix.isEmpty { names.append("drawer.modePrefix") }
        func parts(at width: CGFloat) async throws -> [String: AnatomyPartFrame] {
            var previous: [AnatomyPartFrame]?
            var settled: [AnatomyPartFrame]?
            for _ in 0..<100 {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                let parts = recorder.frames.filter { names.contains($0.name) }
                if Set(parts.map(\.name)).count == names.count, parts.count == names.count,
                   parts.filter({ ["drawer", "modeline", "drawer.header"].contains($0.name) })
                    .allSatisfy({ abs($0.frame.minX) < 0.5 && abs($0.frame.width - width) < 0.5 }) {
                    // The enclosing frames can reach the new width before SwiftUI reports every child's final geometry.
                    if parts == previous {
                        settled = parts
                        break
                    }
                    previous = parts
                } else {
                    previous = nil
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            let parts = try #require(settled, "Switcher anatomy did not settle at \(width)pt: \(recorder.frames)")
            return Dictionary(uniqueKeysWithValues: parts.map { ($0.name, $0) })
        }

        let wide = try await parts(at: 900)
        let titleWidth = try #require(wide["drawer.title"]).frame.width
        let countWidth = try #require(wide["drawer.count"]).frame.width
        #expect(wide["drawer.title"]?.text == "\(title) ›")
        #expect(wide["drawer.count"]?.text == "\(filtered) of \(total)")
        if !prefix.isEmpty {
            #expect(wide["drawer.modePrefix"]?.text == "[\(prefix)]")
        }
        #expect(recorder.frames.contains { $0.name == "drawer.hint" && $0.text == "pin ⌃T" })
        let wideQueryWidth = try #require(wide["prompt.query"]).frame.width
        #expect(wideQueryWidth > 80)

        // These are the actual Picker Commands wire facts. Which-key does not take keyboard ownership from the picker.
        let commands = Wire.WhichKey(visible: true, path: "Picker",
            breadcrumb: [.init(key: "Picker", label: "Commands", path: "Picker")],
            hints: [.init(key: "esc", label: "close")], entries: [
                .init(kind: 0, key: "C-.", label: "Act on the highlighted row"),
                .init(kind: 0, key: "C-t", label: "Pin or unpin the highlighted file"),
                .init(kind: 0, key: "ESC", label: "Close"),
                .init(kind: 0, key: "PgDn", label: "Page down")
            ])
        var frameSequence: UInt32 = 2
        func commit(_ commands: [FrameCommand], focus: Wire.FocusOwner, chrome: Data = Data()) throws {
            frameSequence += 1
            context.commit(frameSeq: frameSequence, commands, focus: focus, chrome: chrome)
            dispatcher.promoteVisibleEditorSnapshot(try #require(dispatcher.committedEditorSnapshot))
        }

        func settledCommands(visible: Bool) async throws -> [AnatomyPartFrame] {
            for _ in 0..<100 {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                let parts = recorder.frames.filter { $0.name.hasPrefix("whichKey.") }
                if visible {
                    if parts.contains(where: { $0.name == "whichKey.panel" }),
                       parts.filter({ $0.name == "whichKey.entry" }).count == commands.entries.count {
                        return parts
                    }
                } else if parts.isEmpty {
                    return parts
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            Issue.record("Commands did not settle (visible: \(visible)): \(recorder.frames)")
            return recorder.frames.filter { $0.name.hasPrefix("whichKey.") }
        }

        var expectedQuery = ""
        for width: CGFloat in [240, 200, 160, 900] {
            window.setContentSize(CGSize(width: width, height: 650))
            let presented = try await parts(at: width)
            #expect(abs(host.bounds.width - width) < 0.5)
            for name in ["drawer", "modeline", "drawer.header"] {
                let frame = try #require(presented[name]).frame
                #expect(abs(frame.minX) < 0.5)
                #expect(abs(frame.maxX - width) < 0.5)
            }
            let header = try #require(presented["drawer.header"]).frame
            let titleFrame = try #require(presented["drawer.title"]).frame
            let countFrame = try #require(presented["drawer.count"]).frame
            let query = try #require(presented["prompt.query"]).frame
            #expect(header.height == ListDrawerMetrics.headerHeight)
            #expect(presented["drawer.title"]?.text == "\(title) ›")
            #expect(presented["drawer.count"]?.text == "\(filtered) of \(total)")
            if !prefix.isEmpty {
                #expect(presented["drawer.modePrefix"]?.text == "[\(prefix)]")
                let prefixFrame = try #require(presented["drawer.modePrefix"]).frame
                let widePrefix = try #require(wide["drawer.modePrefix"]).frame
                if width == 160 {
                    #expect(prefixFrame.width < widePrefix.width)
                } else if width == 900 {
                    #expect(abs(prefixFrame.width - widePrefix.width) < 0.5)
                }
            }
            for name in names where name != "modeline" {
                let frame = try #require(presented[name]).frame
                #expect(frame.minX >= -0.5 && frame.maxX <= width + 0.5, "\(name) at \(width)pt: \(frame)")
            }
            #expect(header.contains(titleFrame) && header.contains(countFrame) && header.contains(query))
            #expect(query.width >= 40 - 0.5)
            if scenario == .ordinary && width >= 200 {
                #expect(abs(titleFrame.width - titleWidth) < 0.5)
                #expect(abs(countFrame.width - countWidth) < 0.5)
                let headerGap = (titleWidth + countWidth + 4 * ListDrawerMetrics.headerGap <= width - 2 * ListDrawerMetrics.sideInset - 40)
                    ? ListDrawerMetrics.headerGap
                    : Spacing.xs
                let available = width - 2 * ListDrawerMetrics.sideInset - titleWidth - countWidth - 4 * headerGap
                #expect(query.width >= min(80, available) - 0.5)
                if width == 200 {
                    #expect(abs(query.width - available) < 0.5, "Hints and spacer must yield all remaining width to the query")
                }
            }
            if width == 160 && scenario != .ordinary {
                #expect(titleFrame.width < titleWidth || countFrame.width < countWidth, "Over-budget labels must compress before the query disappears")
                let hintFrame = try #require(presented["drawer.hints"]).frame
                #expect(hintFrame.width < 0.5)
            }
            if width == 900 {
                #expect(abs(query.width - wideQueryWidth) < 0.5)
                #expect(abs(titleFrame.width - titleWidth) < 0.5)
                #expect(abs(countFrame.width - countWidth) < 0.5)
            }
            let sameField = try await settle(kind: "picker_query", editor: editor, host: host, window: window,
                                             application: application, observation: "switcher at \(width)pt")
            #expect(sameField === field)
            try assertIdentity(sameField, kind: "picker_query", editor: editor, window: window, observation: "switcher at \(width)pt")
            #expect(field.isEditable)
            let superview = try #require(field.superview)
            let alignedField = superview.convert(field.alignmentRect(forFrame: field.frame), to: host)
            #expect(abs(alignedField.width - query.width) < 1, "Native alignment rect \(alignedField), allocated query \(query)")
            let actualField = field.convert(field.bounds, to: host)
            #expect(actualField.minX >= -0.5 && actualField.maxX <= width + 0.5)
            #expect(actualField.width > 0)
            if width < 900 {
                let key = try #require(NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, characters: "a", charactersIgnoringModifiers: "a",
                    isARepeat: false, keyCode: 0
                ))
                window.sendEvent(key)
                expectedQuery += "a"
                #expect(field.currentEditor()?.string == expectedQuery)
                #expect(field.stringValue == expectedQuery)
            }
            if scenario == .ordinary {
                let fieldEditor = try #require(field.currentEditor() as? NSTextView)
                let selection = fieldEditor.selectedRange()
                let source = editor.convert(editor.bounds, to: host)
                // The BEAM keeps the picker owner during both commits. Do not repair focus from the test.
                for visible in [true, false] {
                    try commit([], focus: .init(responder: 1, surface: 8, windowID: 1, generation: 3),
                               chrome: CoreFrameHarness.whichKey(visible ? commands : .hidden))
                    let commandParts = try await settledCommands(visible: visible)
                    let current = try await parts(at: width)
                    for name in names {
                        #expect(current[name]?.frame == presented[name]?.frame, "\(name) moved with Commands at \(width)pt")
                    }
                    #expect(editor.convert(editor.bounds, to: host) == source)
                    #expect(field.convert(field.bounds, to: host) == actualField)
                    if visible {
                        let panel = try #require(commandParts.first { $0.name == "whichKey.panel" }).frame
                        let bar = try #require(current["modeline"]).frame
                        #expect(abs(panel.minX) < 0.5 && abs(panel.maxX - width) < 0.5)
                        #expect(abs(panel.maxY - bar.minY) < 0.5)
                        #expect(commandParts.allSatisfy { panel.insetBy(dx: -0.5, dy: -0.5).contains($0.frame) })
                    }
                    let focused = try await settle(kind: "picker_query", editor: editor, host: host, window: window,
                                                  application: application, observation: "Commands \(visible ? "opened" : "closed") at \(width)pt")
                    #expect(focused === field)
                    try assertIdentity(focused, kind: "picker_query", editor: editor, window: window, observation: "Commands \(visible) at \(width)pt")
                    #expect(field.currentEditor() === fieldEditor)
                    #expect(fieldEditor.selectedRange() == selection)
                    #expect(field.currentEditor()?.string == expectedQuery)
                    #expect(field.stringValue == expectedQuery)
                }
            }
        }
        #expect(field.currentEditor()?.string == expectedQuery)
        if scenario == .ordinary {
            try commit([], focus: .init(responder: 0, surface: 0, windowID: 1, generation: 0), chrome: CoreFrameHarness.picker(nil))
            let source = try await settle(kind: "editor_view", editor: editor, host: host, window: window,
                                         application: application, observation: "switcher closed after Commands")
            try assertIdentity(source, kind: "editor_view", editor: editor, window: window, observation: "switcher closed after Commands")
        }
    }

    private func settle(
        kind: String, editor: EditorNSView, host: NSView, window: NSWindow,
        application: FocusTestApplicationScope, observation: String
    ) async throws -> NSView {
        for iteration in 0..<100 {
            if NSApp.isActive, window.isKeyWindow,
               let target = responder(kind: kind, editor: editor, host: host),
               target.window === window, hasFocus(target, in: window), hasPublishedAXIdentity(target, editor: editor) {
                print("[Focus settled] \(observation) responder=\(kind) iteration=\(iteration)")
                return target
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let target = try #require(responder(kind: kind, editor: editor, host: host), "Production field did not register: \(kind)")
        try #require(
            NSApp.isActive && window.isKeyWindow,
            "Production replay requires active/key presentation; visible=\(window.isVisible) canBecomeKey=\(window.canBecomeKey): \(application.diagnostics)"
        )
        try #require(target.window === window, "Committed responder must belong to the replay window")
        try #require(
            hasFocus(target, in: window),
            "Committed responder not focused: \(kind); attached=\(editor.window === window) visible=\(window.isVisible) key=\(window.isKeyWindow) active=\(NSApp.isActive) pending=\(editor.focusPolicy.pendingOwnerApply) firstResponder=\(String(describing: window.firstResponder))"
        )
        return target
    }

    private func responder(kind: String, editor: EditorNSView, host: NSView) -> NSView? {
        if kind == "editor_view" { return editor }
        let identifiers = ["picker_query": "minga.picker.query", "search_query": "minga.search.query", "inline_edit": "minga.file-tree.inline-edit"]
        guard let identifier = identifiers[kind] else { return nil }
        return nativeFields(in: host).first { $0.accessibilityIdentifier() == identifier }
    }

    private func nativeFields(in view: NSView) -> [NSTextField] {
        (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap { nativeFields(in: $0) }
    }

    private func hasFocus(_ target: NSView, in window: NSWindow) -> Bool {
        if window.firstResponder === target { return true }
        guard let field = target as? NSTextField, let fieldEditor = field.currentEditor() else { return false }
        return window.firstResponder === fieldEditor
    }

    private func applicationAXFocus() -> AnyObject? {
        let selector = NSSelectorFromString("accessibilityFocusedUIElement")
        guard NSApp.responds(to: selector) else { return nil }
        return NSApp.perform(selector)?.takeUnretainedValue()
    }

    private func nativeAXIdentityMatches(_ focused: AnyObject?, field: NSTextField) -> Bool {
        guard let cell = field.cell else { return false }
        return cell.controlView === field && focused === cell
    }

    private func hasPublishedAXIdentity(_ target: NSView, editor: EditorNSView) -> Bool {
        guard let field = target as? NSTextField else {
            guard target === editor,
                  let pane = editor.accessibilityChildren()?.first(where: { $0 is EditorPaneAccessibilityElement }) as? EditorPaneAccessibilityElement else { return false }
            return editor.accessibilityFocusedUIElement as? EditorPaneAccessibilityElement === pane
        }
        guard field.currentEditor() != nil else { return false }
        return editor.accessibilityFocusedUIElement == nil
            && nativeAXIdentityMatches(applicationAXFocus(), field: field)
    }

    private func describeAXObject(_ object: AnyObject?) -> String {
        guard let object else { return "nil" }
        return "\(String(reflecting: type(of: object))) \(ObjectIdentifier(object)): \(String(describing: object))"
    }

    private func assertIdentity(_ target: NSView, kind: String, editor: EditorNSView, window: NSWindow, observation: String) throws {
        try #require(NSApp.isActive && window.isKeyWindow, "AX identity requires the actual active key window")
        try #require(target.window === window)
        #expect(hasFocus(target, in: window), "First responder must belong to \(kind)")
        if target === editor {
            let pane = try #require(editor.accessibilityChildren()?.first(where: { $0 is EditorPaneAccessibilityElement }) as? EditorPaneAccessibilityElement)
            #expect(editor.accessibilityFocusedUIElement as? EditorPaneAccessibilityElement === pane)
        } else {
            let field = try #require(target as? NSTextField)
            let fieldEditor = try #require(field.currentEditor())
            let cell = try #require(field.cell)
            #expect(cell.controlView === field, "\(observation): the AX cell must belong to the expected production field")
            #expect(window.firstResponder === fieldEditor)
            #expect(editor.accessibilityFocusedUIElement == nil)
            let selector = NSSelectorFromString("accessibilityFocusedUIElement")
            try #require(NSApp.responds(to: selector))
            let focused = applicationAXFocus()
            #expect(nativeAXIdentityMatches(focused, field: field),
                    "\(observation): AX focus=\(describeAXObject(focused)) must be cell=\(describeAXObject(cell)) owned by production field=\(describeAXObject(field)); cellControlView=\(describeAXObject(cell.controlView)); fieldEditor=\(describeAXObject(fieldEditor))")
        }
        print("[Focus identity] responder=\(kind) fieldID=\(target.accessibilityIdentifier() ?? "-") active=\(NSApp.isActive) key=\(window.isKeyWindow) owner=\(String(describing: editor.focusPolicy.decodedOwner)) firstResponder=\(String(describing: window.firstResponder))")
    }
}

/// One native consumer lifetime. Reattach replaces this entire context before
/// dispatching the keyframe, so no model, registration or responder survives.
@MainActor
private final class FocusReplayWindowContext {
    let gui: GUIState
    /// The shared Rust core this window's frames settle through: it owns the focus owner, so a frame names one only in its bytes.
    let harness: CoreFrameHarness
    let dispatcher: CommandDispatcher
    let editor: EditorNSView
    let host: NSView
    let window: NSWindow
    var firstFrameRendered = false

    init(chrome: WindowChrome = .preview, anatomyPartRecorder: AnatomyPartRecorder? = nil, onOutboundAction: (@Sendable (OutboundAction) -> Void)? = nil) throws {
        _ = NSApplication.shared
        let gui = GUIState()
        let bridge = FocusReplayBridge()
        let harness = CoreFrameHarness()
        let dispatcher = harness.makeDispatcher(guiState: gui, applicationEffectSink: { effect in
            switch effect {
            case .focusOwnerChanged(let owner): bridge.editor?.focusPolicy.focusOwnerDidChange(owner)
            case .agentChatVisibilityChanged(let visible): bridge.editor?.setAgentChatVisible(visible)
            default: break
            }
        })
        let font = FontManager(name: "Menlo", size: 13, scale: 1)
        var factories = NativeRenderFactories.production
        factories.makeLibrary = { device in
            (try? device.makeDefaultLibrary(bundle: NativeRenderFactories.shaderBundle))
                ?? Bundle.allBundles.lazy.compactMap { try? device.makeDefaultLibrary(bundle: $0) }.first
        }
        let renderer = try #require(CoreTextMetalRenderer(factories: factories))
        renderer.setupRenderers(fontManager: font)
        let encoder = ClosureOutboundActionEncoder { action in
            onOutboundAction?(action)
            return .accepted
        }
        let editor = EditorNSView(encoder: encoder, dispatcher: dispatcher, coreTextRenderer: renderer, fontManager: font)
        editor.editorInput = gui.editorInput
        bridge.editor = editor
        let root = ContentView(
            gui: gui, encoder: { encoder }, editorGeometry: { .preview }, chrome: chrome,
            onAgentChatVisibleChange: { editor.setAgentChatVisible($0) }
        ) { FocusReplayEditorSurface(editor: editor) }
            .environment(\.anatomyPartRecorder, anatomyPartRecorder)
            .environment(\.editorFocusPolicy, editor.focusPolicy)
            .focusable(false)
        let host = NSHostingView(rootView: root)
        let rect = NSRect(x: 0, y: 0, width: 900, height: 650)
        host.frame = rect
        let window = NSWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        self.gui = gui
        self.harness = harness
        self.dispatcher = dispatcher
        self.editor = editor
        self.host = host
        self.window = window
    }

    /// Delivers a recorded BEAM packet as the reader thread does: the core frames and settles its bytes.
    func dispatchRecorded(_ payload: Data) {
        dispatcher.dispatch(harness.recorded(payload))
    }

    /// Commits a hand-built delta against the previous frame, naming `focus` as its owner in the bytes the core reads.
    /// Commits `commands` with the focus owner; `chrome` adds other bytes only the core reads, such as the picker or which-key.
    func commit(frameSeq: UInt32, _ commands: [FrameCommand], focus: Wire.FocusOwner, chrome: Data = Data()) {
        harness.send(
            CoreFrameHarness.delta(frameSeq: frameSeq, base: frameSeq - 1, commands),
            to: dispatcher, coreOnly: CoreFrameHarness.focusOwner(focus) + chrome
        )
    }

    /// Production cannot receive a frame until the mounted EditorNSView has supplied its ready dimensions.
    /// NSHostingView mounts asynchronously in this standalone test window, so observe that prerequisite without laying out the hierarchy or invoking focus policy from the polling loop.
    func waitUntilAttached() async throws {
        for _ in 0..<100 {
            if editor.window === window, editor.bounds.width > 0, editor.bounds.height > 0 {
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(editor.window === window, "Production EditorNSView did not attach before the first frame")
        try #require(editor.bounds.width > 0 && editor.bounds.height > 0, "Production EditorNSView has no ready dimensions")
    }

    func close() {
        editor.focusPolicy.detach()
        window.orderOut(nil)
        window.contentView = nil
        window.close()
    }
}

@MainActor
private final class FocusReplayBridge {
    weak var editor: EditorNSView?
}

private struct FocusReplayEditorSurface: NSViewRepresentable {
    let editor: EditorNSView
    func makeNSView(context: Context) -> EditorNSView { editor }
    func updateNSView(_ nsView: EditorNSView, context: Context) { nsView.swiftUIUpdateDidOccur() }
}

private final class RecordedOutboundActions: @unchecked Sendable {
    private let lock = NSLock()
    private var actions: [OutboundAction] = []

    func append(_ action: OutboundAction) {
        lock.lock()
        actions.append(action)
        lock.unlock()
    }

    func snapshot() -> [OutboundAction] {
        lock.lock()
        defer { lock.unlock() }
        return actions
    }
}
