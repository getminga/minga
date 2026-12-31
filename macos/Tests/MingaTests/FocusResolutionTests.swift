import AppKit
import MingaCore
import Testing
import MingaProtocol
@testable import MingaUI

@Suite("Committed focus resolution")
struct FocusResolutionTests {
    @Test("every wire responder resolves without visibility inputs", arguments: Wire.FocusOwner.Responder.allCases)
    func resolves(_ kind: Wire.FocusOwner.Responder) {
        let owner = Wire.FocusOwner(responder: kind.rawValue, surface: 0, windowID: 1, generation: 7)
        #expect(FocusResolution.resolve(committed: owner, lifecycle: FocusLifecycleState()) == kind)
        #expect(FocusResolution.resolve(committed: owner, lifecycle: FocusLifecycleState(nativeModalDepth: 1)) == nil)
        #expect(FocusResolution.resolve(committed: owner, lifecycle: FocusLifecycleState(windowIsKey: false)) == nil)
        #expect(FocusResolution.resolve(committed: owner, lifecycle: FocusLifecycleState(nativeTextEditingActive: true)) == nil)
        #expect(FocusResolution.resolve(committed: owner, lifecycle: FocusLifecycleState(nativeModalDepth: 2)) == nil)
    }

    @Test("missing and unknown owner never invent an editor fallback")
    func missingOwner() {
        #expect(FocusResolution.resolve(committed: nil, lifecycle: FocusLifecycleState()) == nil)
        let unknown = Wire.FocusOwner(responder: 255, surface: 0, windowID: 1, generation: 0)
        #expect(FocusResolution.resolve(committed: unknown, lifecycle: FocusLifecycleState()) == nil)
    }
}

@MainActor
@Suite("Snapshot drawer native filter")
struct SnapshotDrawerFilterFieldTests {
    @Test("Pointer focus ends on blur and on replacement without a model focus request", arguments: [false, true])
    func pointerFocusRetiresOnHandoff(replacement: Bool) throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 200),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let content = try #require(window.contentView)
        let editor = NSTextView(frame: content.bounds)
        content.addSubview(editor)
        let policy = EditorFocusPolicy(editorView: editor, focusOwnerState: FocusOwnerState())
        policy.attach(to: window)
        defer { policy.detach() }
        policy.focusOwnerDidChange(Wire.FocusOwner(
            responder: Wire.FocusOwner.Responder.editorView.rawValue, surface: 21, windowID: 1, generation: 0
        ))

        let field = StructuredListFilterField.Field(frame: NSRect(x: 10, y: 10, width: 200, height: 20))
        field.installFilterEditor()
        let coordinator = StructuredListFilterField.Coordinator()
        field.delegate = coordinator
        content.addSubview(field)
        try #require(window.makeFirstResponder(editor))
        coordinator.applyFocus(false, offer: 10, drawerFocused: true, policy: policy, to: field)
        #expect(window.firstResponder === editor)
        #expect(field.currentEditor() == nil)

        try #require(window.makeFirstResponder(field))
        coordinator.controlTextDidBeginEditing(Notification(name: NSControl.textDidBeginEditingNotification, object: field))
        field.filterEditor.setMarkedText("候", selectedRange: NSRange(location: 0, length: 0),
                                         replacementRange: NSRange(location: NSNotFound, length: 0))
        coordinator.applyFocus(false, offer: 10, drawerFocused: true, policy: policy, to: field)
        #expect(window.firstResponder === field.filterEditor)
        #expect(field.filterEditor.hasMarkedText())
        field.filterEditor.unmarkText()

        coordinator.applyFocus(
            false, offer: replacement ? 11 : 10, drawerFocused: replacement, policy: policy, to: field
        )
        #expect(window.firstResponder === editor)
        #expect(field.currentEditor() == nil)
    }

    @Test("Control navigation overrides AppKit commands without consuming marked text")
    func controlNavigationRespectsComposition() throws {
        let text = StructuredListFilterField.FilterEditor(frame: .zero)
        var actions: [String] = []
        text.navigate = { actions.append($0) }

        func controlEvent(_ character: String, keyCode: UInt16) throws -> NSEvent {
            try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .control, timestamp: 0,
                windowNumber: 0, context: nil, characters: character,
                charactersIgnoringModifiers: character, isARepeat: false, keyCode: keyCode
            ))
        }

        let down = try controlEvent("j", keyCode: 38)
        let up = try controlEvent("k", keyCode: 40)
        text.keyDown(with: down)
        text.keyDown(with: up)
        #expect(actions == ["select_next", "select_prev"])

        text.setMarkedText("候", selectedRange: NSRange(location: 0, length: 0),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        try #require(text.hasMarkedText())
        #expect(!text.routeNavigation(down))
        #expect(!text.routeNavigation(up))
        #expect(actions == ["select_next", "select_prev"])
    }
}
