import MingaCore
import AppKit
import Foundation
import SwiftUI
import Testing
@testable import MingaUI

@Suite("Picker Native Query Editing")
@MainActor
struct PickerQueryFieldTests {
    @Test("picker query echo decisions match the shared native frontend cases")
    func sharedQueryEchoCases() throws {
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("test/fixtures/picker_query_echo.tsv")
        let rows = try String(contentsOf: fixture, encoding: .utf8).split(separator: "\n")
        try #require(rows.contains { $0.hasPrefix("echo\t") })
        var reconciler = PickerQueryReconciler()
        var scenario = ""
        for row in rows where !row.hasPrefix("#") {
            let fields = row.split(separator: "\t", omittingEmptySubsequences: false)
            let context: Comment = "\(scenario): \(row)"
            switch (fields[0], fields.count) {
            case ("case", 2):
                reconciler = PickerQueryReconciler()
                scenario = String(fields[1])
            case ("edit", 4):
                let generation = try #require(UInt32(fields[1]), context)
                let sequence = try #require(UInt32(fields[2]), context)
                let text = String(fields[3])
                let edit = reconciler.recordLocalEdit(text)
                #expect(edit == PickerQueryReconciler.Edit(generation: generation, sequence: sequence, text: text), context)
            case ("echo", 5):
                let generation = try #require(UInt32(fields[1]), context)
                let acknowledged = try #require(UInt32(fields[2]), context)
                let text = String(fields[3])
                try #require(fields[4] == "adopt" || fields[4] == "ignore", context)
                let adopted = reconciler.reconcile(generation: generation, acknowledgedSequence: acknowledged, authoritativeText: text)
                #expect(adopted == (fields[4] == "adopt" ? text : nil), context)
            default:
                Issue.record("Invalid picker query fixture row: \(row)")
            }
        }
    }

    @Test("the AppKit coordinator sends complete correlated edits and rejects stale echoes")
    @MainActor func coordinatorEditingPath() {
        let recorder = LocalActionRecorder<PickerQueryField.Action>()
        let style = InlineEditFieldStyle(textColor: .primary, selectionBackgroundColor: .accentColor, selectionForegroundColor: .primary, insertionPointColor: .accentColor)
        let coordinator = PickerQueryField.Coordinator(sendAction: recorder.handler, style: style)
        let field = PickerNSTextField()
        let editor = NSTextView()
        field.isEditable = true
        let path = "/tmp/Folder Name/résumé.txt"

        coordinator.reconcile(field: field, editor: editor, generation: 7, acknowledgedSequence: 0, authoritativeText: "")
        field.stringValue = path
        editor.string = path
        coordinator.handleTextChange(field: field, editor: editor)

        #expect(recorder.actions == [.queryChanged(generation: 7, editSequence: 1, text: path)])

        editor.setSelectedRange(NSRange(location: 1, length: 2))
        coordinator.reconcile(field: field, editor: editor, generation: 7, acknowledgedSequence: 0, authoritativeText: "")
        #expect(field.stringValue == path)
        #expect(editor.string == path)
        #expect(editor.selectedRange() == NSRange(location: 1, length: 2))
    }

    @Test("the picker field sends Control-Q before Cocoa can consume it")
    func forwardsBoundControlQ() throws {
        let recorder = LocalActionRecorder<PickerQueryField.Action>()
        let quickfix = KeyPressIdentity(codepoint: 113, modifiers: 0x02)
        let style = InlineEditFieldStyle(textColor: .primary, selectionBackgroundColor: .accentColor, selectionForegroundColor: .primary, insertionPointColor: .accentColor)
        let coordinator = PickerQueryField.Coordinator(sendAction: recorder.handler, style: style, binds: { $0 == quickfix })
        let field = PickerNSTextField()
        field.delegate = coordinator
        let editor = try #require(field.cell?.fieldEditor(for: field))
        editor.string = "trial"
        editor.setSelectedRange(NSRange(location: 1, length: 2))
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .control, timestamp: 1,
                                                 windowNumber: 0, context: nil, characters: "\u{11}", charactersIgnoringModifiers: "q",
                                                 isARepeat: false, keyCode: 12))

        editor.keyDown(with: event)

        #expect(recorder.actions == [.keyPress(codepoint: 113, modifiers: 0x02)])
        #expect(editor.string == "trial")
        #expect(editor.selectedRange() == NSRange(location: 1, length: 2))
    }

    @Test("the native field adopts a BEAM-completed query with the caret at its end")
    @MainActor func adoptsCompletedQuery() {
        let recorder = LocalActionRecorder<PickerQueryField.Action>()
        let style = InlineEditFieldStyle(textColor: .primary, selectionBackgroundColor: .accentColor, selectionForegroundColor: .primary, insertionPointColor: .accentColor)
        let coordinator = PickerQueryField.Coordinator(sendAction: recorder.handler, style: style)
        let field = PickerNSTextField()
        let editor = NSTextView()
        field.isEditable = true

        coordinator.reconcile(field: field, editor: editor, generation: 7, acknowledgedSequence: 0, authoritativeText: "")
        field.stringValue = "~/pro"
        editor.string = "~/pro"
        editor.setSelectedRange(NSRange(location: 5, length: 0))
        coordinator.handleTextChange(field: field, editor: editor)
        coordinator.reconcile(field: field, editor: editor, generation: 7, acknowledgedSequence: 1, authoritativeText: "~/pro")

        // Tab is a key press, not a query edit, so the completed query arrives with the same acknowledgement.
        coordinator.reconcile(field: field, editor: editor, generation: 7, acknowledgedSequence: 1, authoritativeText: "~/projects/")

        #expect(field.stringValue == "~/projects/")
        #expect(editor.string == "~/projects/")
        #expect(editor.selectedRange() == NSRange(location: 11, length: 0))
        #expect(recorder.actions == [.queryChanged(generation: 7, editSequence: 1, text: "~/pro")])
    }

    @Test("adopted text keeps a caret at the end and clamps any other selection")
    func adoptedSelection() {
        #expect(PickerQueryReconciler.adoptedSelection(NSRange(location: 5, length: 0), previousText: "~/pro", adoptedText: "~/projects/") == NSRange(location: 11, length: 0))
        #expect(PickerQueryReconciler.adoptedSelection(NSRange(location: 2, length: 0), previousText: "~/pro", adoptedText: "~/projects/") == NSRange(location: 2, length: 0))
        #expect(PickerQueryReconciler.adoptedSelection(NSRange(location: 1, length: 4), previousText: "~/pro", adoptedText: "~/p") == NSRange(location: 1, length: 2))
    }

    @Test("native text command routing covers standard editing operations")
    @MainActor func nativeTextCommands() {
        let editor = NSTextView()
        var routed: [String] = []

        for command in NativeTextCommandRouter.Command.allCases {
            let handled = NativeTextCommandRouter.route(command, to: editor) { selector, target in
                #expect(target === editor)
                routed.append(NSStringFromSelector(selector))
                return true
            }
            #expect(handled)
        }

        #expect(routed == ["undo:", "redo:", "cut:", "copy:", "paste:", "selectAll:"])
        #expect(!NativeTextCommandRouter.route(.copy, to: NSTextField()) { _, _ in true })
    }

    @Test("read-only native copy selection responders consume Copy without falling back to the editor")
    @MainActor func nativeCopySelectionResponder() {
        final class ObjCCopySelectionView: NSView {
            var hasSelection = false
            var copyCount = 0

            @objc func copy(_ sender: Any?) {
                copyCount += 1
            }

            @objc func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
                menuItem.action == #selector(copy(_:)) && hasSelection
            }
        }

        let selectionView = ObjCCopySelectionView()
        let encoder = SpyEncoder()
        var routedSelectors: [String] = []

        // With an active selection, Copy is available and routes natively without BEAM fallback.
        selectionView.hasSelection = true
        #expect(NativeMenuTextRouter.isAvailable(.copy, encoder: encoder, responder: selectionView) { _, responder in responder })
        NativeMenuTextRouter.route(.copy, encoder: encoder, responder: selectionView) { selector, target in
            #expect(target === selectionView)
            routedSelectors.append(NSStringFromSelector(selector))
            return true
        } fallback: { _ in
            Issue.record("Read-only native selection Copy must not fall back to the editor")
        }
        #expect(routedSelectors == ["copy:"])
        #expect(encoder.actions.isEmpty)

        // With an empty selection, Copy is unavailable via ObjC validateMenuItem: and still does not overwrite the clipboard via BEAM fallback.
        selectionView.hasSelection = false
        #expect(!NativeMenuTextRouter.isAvailable(.copy, encoder: encoder, responder: selectionView) { _, responder in responder })
        NativeMenuTextRouter.route(.copy, encoder: encoder, responder: selectionView) { selector, target in
            #expect(target === selectionView)
            routedSelectors.append(NSStringFromSelector(selector))
            return true
        } fallback: { _ in
            Issue.record("Empty read-only native selection Copy must not fall back to the editor")
        }
        #expect(encoder.actions.isEmpty)

        // Non-copy editing commands keep their existing fallback behavior for non-NSTextView responders.
        var fallbacks: [NativeTextCommandRouter.Command] = []
        for command in NativeTextCommandRouter.Command.allCases where command != .copy {
            NativeMenuTextRouter.route(command, encoder: encoder, responder: selectionView) { _, _ in
                Issue.record("Read-only copy selection must not claim \(command.rawValue)")
                return false
            } fallback: { _ in
                fallbacks.append(command)
            }
        }
        #expect(fallbacks == NativeTextCommandRouter.Command.allCases.filter { $0 != .copy })
    }

    @Test("standard Edit actions use exactly one editor fallback outside native fields")
    @MainActor func menuEditorFallback() {
        let encoder = SpyEncoder()
        let editorResponder = NSView()
        var fallbacks: [NativeTextCommandRouter.Command] = []

        for command in NativeTextCommandRouter.Command.allCases {
            NativeMenuTextRouter.route(command, encoder: encoder, responder: editorResponder) { _, _ in
                Issue.record("The editor surface must not use native text actions")
                return true
            } fallback: { _ in
                fallbacks.append(command)
            }
        }

        #expect(fallbacks == NativeTextCommandRouter.Command.allCases)
    }

    @Test("editor Select All sends the semantic document command")
    @MainActor func editorSelectAll() {
        let encoder = SpyEncoder()

        NativeMenuTextRouter.route(.selectAll, encoder: encoder, responder: NSView()) { _, _ in
            Issue.record("The editor surface must not use native text actions")
            return true
        } fallback: { fallbackEncoder in
            fallbackEncoder.send(.executeCommand(name: "select_all"))
        }

        #expect(encoder.actions == [.executeCommand(name: "select_all")])
    }

    @Test("Paste requests the ordered editor clipboard only outside native text fields")
    @MainActor func menuPasteOwnership() {
        let encoder = SpyEncoder()

        NativeMenuTextRouter.route(.paste, encoder: encoder, responder: NSView()) { _, _ in
            Issue.record("The editor surface must not use native text actions")
            return false
        } fallback: {
            $0.send(.pasteSystemClipboard)
        }
        #expect(encoder.actions == [.executeCommand(name: "paste_system_clipboard")])

        let field = NSTextView()
        NativeMenuTextRouter.route(.paste, encoder: encoder, responder: field) { selector, target in
            #expect(NSStringFromSelector(selector) == "paste:")
            #expect(target === field)
            return true
        } fallback: { _ in
            Issue.record("A native field owns its own paste")
        }
        #expect(encoder.actions == [.executeCommand(name: "paste_system_clipboard")])
    }

    @Test("native field ownership consumes unavailable actions without falling through to the editor")
    @MainActor func menuNativeFieldOwnership() {
        let encoder = SpyEncoder()
        let pickerQueryFieldEditor = NSTextView()
        let settingsSearchFieldEditor = NSTextView()

        for fieldEditor in [pickerQueryFieldEditor, settingsSearchFieldEditor] {
            var routedSelectors: [String] = []

            for command in NativeTextCommandRouter.Command.allCases {
                NativeMenuTextRouter.route(command, encoder: encoder, responder: fieldEditor) { selector, target in
                    #expect(target === fieldEditor)
                    routedSelectors.append(NSStringFromSelector(selector))
                    return false
                } fallback: { _ in
                    Issue.record("A native field action must never fall through to the editor")
                }
            }

            #expect(routedSelectors == ["undo:", "redo:", "cut:", "copy:", "paste:", "selectAll:"])
        }

        #expect(encoder.actions.isEmpty)
        #expect(encoder.keyPressCalls.isEmpty)
    }

    @Test("disconnected editor fallback is harmless")
    @MainActor func disconnectedEditorFallback() {
        for command in NativeTextCommandRouter.Command.allCases {
            NativeMenuTextRouter.route(command, encoder: nil, responder: nil) { _, _ in
                Issue.record("No native responder is available")
                return true
            } fallback: { _ in
                Issue.record("No editor connection is available")
            }
            #expect(!NativeMenuTextRouter.isAvailable(command, encoder: nil, responder: NSView()) { _, _ in nil })
        }
    }

    @Test("disconnected editor preserves native field ownership")
    @MainActor func disconnectedNativeFieldOwnership() {
        let fieldEditor = NSTextView()
        var routedSelectors: [String] = []

        for command in NativeTextCommandRouter.Command.allCases {
            NativeMenuTextRouter.route(command, encoder: nil, responder: fieldEditor) { selector, target in
                #expect(target === fieldEditor)
                routedSelectors.append(NSStringFromSelector(selector))
                return true
            } fallback: { _ in
                Issue.record("A disconnected native field must not call an editor fallback")
            }
        }

        #expect(routedSelectors == ["undo:", "redo:", "cut:", "copy:", "paste:", "selectAll:"])
    }

    @Test("Select All operates on the focused native field without a backend")
    @MainActor func disconnectedNativeFieldSelectAll() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 80), styleMask: [.titled], backing: .buffered, defer: false)
        let field = NSTextField(frame: NSRect(x: 20, y: 20, width: 280, height: 24))
        field.stringValue = "disposable query"
        window.contentView = NSView(frame: window.contentLayoutRect)
        window.contentView?.addSubview(field)
        window.makeKeyAndOrderFront(nil)
        #expect(window.makeFirstResponder(field))
        let fieldEditor = try #require(window.firstResponder as? NSTextView)
        fieldEditor.allowsUndo = true
        let undoManager = try #require(fieldEditor.undoManager)
        undoManager.removeAllActions()
        undoManager.groupsByEvent = false
        let isAvailable: (NativeTextCommandRouter.Command) -> Bool = { command in
            NativeMenuTextRouter.isAvailable(command, encoder: nil, responder: fieldEditor) { selector, responder in
                NSApp.target(forAction: selector, to: responder, from: nil)
            }
        }

        #expect(!isAvailable(.undo))
        #expect(!isAvailable(.redo))

        NativeMenuTextRouter.route(.selectAll, encoder: nil, responder: fieldEditor) { selector, target in
            target.tryToPerform(selector, with: nil)
        } fallback: { _ in
            Issue.record("The native field owns Select All")
        }

        #expect(fieldEditor.selectedRange() == NSRange(location: 0, length: fieldEditor.string.utf16.count))

        fieldEditor.string = "replacement"
        undoManager.beginUndoGrouping()
        undoManager.registerUndo(withTarget: fieldEditor) { _ in }
        undoManager.endUndoGrouping()
        #expect(isAvailable(.undo))
        #expect(!isAvailable(.redo))
        window.orderOut(nil)
    }

    @Test("query payloads stay within the complete UTF-8 wire limit")
    func queryWireLimit() {
        #expect(PickerQueryReconciler.queryFitsWire(String(repeating: "a", count: Int(UInt16.max))))
        #expect(!PickerQueryReconciler.queryFitsWire(String(repeating: "😀", count: 20_000)))
    }

    @Test("selection preservation clamps against UTF-16 text length")
    func selectionClamping() {
        #expect(PickerQueryReconciler.clampSelection(NSRange(location: 1, length: 5), to: "a😀") == NSRange(location: 1, length: 2))
        #expect(PickerQueryReconciler.clampSelection(NSRange(location: 20, length: 1), to: "abc") == NSRange(location: 3, length: 0))
    }

    @Test("a native picker routes the event identity before Cocoa's selector")
    func routesReboundKeysBeforeSelectors() {
        let rebound = KeyPressIdentity(codepoint: 110, modifiers: 0x02)
        let old = KeyPressIdentity(codepoint: 106, modifiers: 0x02)
        let pageUp = KeyPressIdentity(codepoint: 57_362, modifiers: 0)
        let escape = KeyPressIdentity(codepoint: 27, modifiers: 0)
        let binds: (KeyPressIdentity) -> Bool = { [rebound, pageUp, escape].contains($0) }

        #expect(PickerQueryKeyRouting.route(key: rebound, selector: "moveDown:", fieldIsEmpty: false, binds: binds) == .forward(rebound))
        #expect(PickerQueryKeyRouting.route(key: old, selector: "insertNewline:", fieldIsEmpty: false, binds: binds) == .ignore)
        #expect(PickerQueryKeyRouting.route(key: pageUp, selector: "pageUp:", fieldIsEmpty: false, binds: binds) == .forward(pageUp))
        #expect(PickerQueryKeyRouting.route(key: nil, selector: "cancelOperation:", fieldIsEmpty: false, binds: binds) == .forward(escape))
    }

    @Test("text editing and IME shortcuts are not picker actions")
    func preservesTextEditingKeys() {
        let keys: [(UInt32, PickerQueryKeyRouting.Route)] = [
            (97, .native), (101, .native), (104, .native),
            (119, .lineEdit(.deleteWordBackward)), (117, .lineEdit(.deleteToLineStart))
        ]
        for (code, expected) in keys {
            let key = KeyPressIdentity(codepoint: code, modifiers: 0x02)
            #expect(PickerQueryKeyRouting.route(key: key, selector: "deleteBackward:", fieldIsEmpty: true, binds: { _ in true }) == expected)
        }
        let backspace = KeyPressIdentity(codepoint: 127, modifiers: 0)
        #expect(PickerQueryKeyRouting.route(key: backspace, selector: "deleteBackward:", fieldIsEmpty: false, binds: { _ in false }) == .native)
        #expect(PickerQueryKeyRouting.route(key: backspace, selector: "deleteBackward:", fieldIsEmpty: true, binds: { _ in false }) == .forward(backspace))
        #expect(PickerQueryKeyRouting.route(key: nil, selector: "paste:", fieldIsEmpty: false, binds: { _ in true }) == .native)
    }

    @Test("AppKit normalizes keypad Enter, but not plain text or system shortcuts")
    func normalizesPickerKeyIdentity() throws {
        func event(code: UInt16, text: String, flags: NSEvent.ModifierFlags) throws -> NSEvent {
            try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 1,
                                         windowNumber: 0, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
        }

        let keypad = try event(code: 76, text: "\u{3}", flags: .numericPad)
        let rebound = try event(code: 45, text: "N", flags: [.control, .capsLock])
        let shifted = try event(code: 45, text: "N", flags: [.control, .shift])
        let plain = try event(code: 45, text: "n", flags: [])
        let paste = try event(code: 9, text: "v", flags: .command)
        #expect(KeyPressIdentity.command(from: keypad) == KeyPressIdentity(codepoint: 13, modifiers: 0))
        #expect(KeyPressIdentity.command(from: rebound) == KeyPressIdentity(codepoint: 110, modifiers: 0x02))
        #expect(KeyPressIdentity.command(from: shifted) == KeyPressIdentity(codepoint: 110, modifiers: 0x03))
        #expect(KeyPressIdentity.command(from: plain) == nil)
        #expect(KeyPressIdentity.command(from: paste) == nil)
    }

    @Test("dragging picker text cannot move the window")
    @MainActor func windowDragSuppression() {
        #expect(PickerNSTextField().mouseDownCanMoveWindow == false)
    }

    @Test("native Paste validation wins over the editor fallback", arguments: [false, true])
    func pasteValidation(enabled: Bool) {
        final class Validator: NSObject, NSMenuItemValidation {
            let enabled: Bool
            init(enabled: Bool) { self.enabled = enabled }
            func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
                #expect(menuItem.action == #selector(NSText.paste(_:)))
                return enabled
            }
        }

        let field = NSTextView()
        let encoder = SpyEncoder()
        let available = NativeMenuTextRouter.isAvailable(
            .paste, encoder: encoder, fallbackAvailable: !enabled, responder: field
        ) { selector, responder in
            #expect(selector == #selector(NSText.paste(_:)))
            #expect(responder === field)
            return Validator(enabled: enabled)
        }
        #expect(available == enabled)

        var sentToField = false
        NativeMenuTextRouter.route(.paste, encoder: encoder, responder: field) { selector, responder in
            sentToField = selector == #selector(NSText.paste(_:)) && responder === field
            return enabled
        } fallback: { _ in
            Issue.record("Native Paste must not fall through to the editor")
        }
        #expect(sentToField)
    }

    @Test("modal fallback gating preserves Edit commands in separate native fields while gating covered editor commands")
    @MainActor func modalGatingPreservesSeparateNativeFields() throws {
        let encoder = SpyEncoder()
        let settingsWindow = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: 320, height: 80),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        settingsWindow.isReleasedWhenClosed = false
        defer { settingsWindow.close() }
        let searchField = NSTextField(frame: NSRect(x: 20, y: 20, width: 280, height: 24))
        searchField.stringValue = "find me"
        settingsWindow.contentView = NSView(frame: settingsWindow.contentLayoutRect)
        settingsWindow.contentView?.addSubview(searchField)
        try #require(settingsWindow.makeFirstResponder(searchField))
        let settingsFieldEditor = try #require(settingsWindow.firstResponder as? NSTextView)

        let undoManager = try #require(settingsFieldEditor.undoManager)
        undoManager.removeAllActions()
        undoManager.groupsByEvent = false
        undoManager.beginUndoGrouping()
        undoManager.registerUndo(withTarget: settingsFieldEditor) { _ in }
        undoManager.endUndoGrouping()

        // While modal owns editor input (fallbackAllowed/fallbackAvailable = false for non-paste),
        // native text fields in another window still route and validate Edit commands natively.
        for command in NativeTextCommandRouter.Command.allCases where command != .redo {
            let available = NativeMenuTextRouter.isAvailable(
                command,
                encoder: encoder,
                fallbackAvailable: command == .paste,
                responder: settingsFieldEditor
            ) { selector, responder in
                NSApp.target(forAction: selector, to: responder, from: nil)
            }
            if command == .paste {
                // A machine with no pasteable text correctly disables Paste.
                let item = NSMenuItem(title: "", action: #selector(NSText.paste(_:)), keyEquivalent: "")
                #expect(available == settingsFieldEditor.validateMenuItem(item))
            } else {
                #expect(available, "Expected \(command.rawValue) to stay available in Settings field")
            }
        }

        NativeMenuTextRouter.route(
            .selectAll,
            encoder: encoder,
            fallbackAllowed: false,
            responder: settingsFieldEditor
        ) { selector, target in
            target.tryToPerform(selector, with: nil)
        } fallback: { _ in
            Issue.record("Native field Select All must not fall back to the BEAM")
        }
        #expect(settingsFieldEditor.selectedRange() == NSRange(location: 0, length: settingsFieldEditor.string.utf16.count))
        #expect(encoder.actions.isEmpty)

        // When the covered editor view is first responder, non-paste fallbacks are blocked.
        let editorView = NSView()
        var fallbacks: [NativeTextCommandRouter.Command] = []
        for command in NativeTextCommandRouter.Command.allCases {
            let allowed = command == .paste
            #expect(NativeMenuTextRouter.isAvailable(command, encoder: encoder, fallbackAvailable: allowed, responder: editorView) { _, _ in nil } == allowed)
            NativeMenuTextRouter.route(
                command,
                encoder: encoder,
                fallbackAllowed: allowed,
                responder: editorView
            ) { _, _ in
                Issue.record("Editor responder must not handle native text selectors")
                return true
            } fallback: { _ in
                fallbacks.append(command)
            }
        }
        #expect(fallbacks == [.paste])
    }
}
