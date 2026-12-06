import AppKit
import Testing
@testable import MingaUI

@Suite("Native menu recovery input")
@MainActor
struct NativeMenuInputFenceTests {
    @Test("a delayed menu selection cannot act on the replacement field or editor, even with a new command closure")
    func delayedSelection() throws {
        let gui = GUIState()
        let center = NotificationCenter()
        let menu = NSMenu(title: "Edit")
        var event: NSEvent? = try mouse(.leftMouseDown, at: 10)
        let fence = NativeMenuInputFence(gui: gui, notificationCenter: center, currentEvent: { event })
        fence.startObserving()
        defer { fence.stopObserving() }
        let old = fence.capture()
        center.post(name: NSMenu.didBeginTrackingNotification, object: menu)
        let oldEncoder = SpyEncoder()
        routeSelectAll(old, encoder: oldEncoder, responder: NSView())
        #expect(oldEncoder.actions == [.executeCommand(name: "select_all")])

        gui.setLocalEditorRecoveryPaused(true)
        fence.retireTracking()
        let waiting = fence.capture()
        let replacement = SpyEncoder()
        let field = NSTextView()
        field.string = "replacement query"
        field.setSelectedRange(NSRange(location: 3, length: 0))
        routeSelectAll(waiting, encoder: replacement, responder: field)
        routeSelectAll(waiting, encoder: replacement, responder: NSView())
        for command in NativeTextCommandRouter.Command.allCases {
            NativeMenuTextRouter.route(command, acquired: waiting, encoder: replacement, responder: field) { _, _ in
                Issue.record("Paused native menu action must not reach the replacement input context")
                return true
            } fallback: { _ in
                Issue.record("Paused menu action must not fall back to the replacement editor")
            }
        }
        #expect(field.selectedRange() == NSRange(location: 3, length: 0))
        #expect(replacement.actions.isEmpty)

        // The tracking loop can end before sending an action, and its release can have a timestamp AFTER resume.
        gui.setLocalEditorRecoveryPaused(false)
        fence.resume(at: 20)
        let fresh = fence.capture()
        // Even a newly timestamped key inside the cancelled loop cannot turn it into a fresh menu.
        let keyInCancelledMenu = try key(at: 20.5)
        event = keyInCancelledMenu
        fence.observeAdmittedEvent(keyInCancelledMenu)
        center.post(name: NSMenu.didEndTrackingNotification, object: menu)
        routeSelectAll(fresh, encoder: replacement, responder: NSView())
        #expect(replacement.actions.isEmpty)

        event = try mouse(.leftMouseUp, at: 21)
        center.post(name: NSMenu.willSendActionNotification, object: menu)
        #expect(!fence.currentMenuInvocationIsAllowed)
        for acquired in [old, waiting, fresh] {
            routeSelectAll(acquired, encoder: replacement, responder: field)
            routeSelectAll(acquired, encoder: replacement, responder: NSView())
        }
        center.post(name: NSMenu.didSendActionNotification, object: menu)
        #expect(field.selectedRange() == NSRange(location: 3, length: 0))
        #expect(replacement.actions.isEmpty)

        // A delayed release must not even acquire a new tracking epoch if AppKit starts another tracking loop for it.
        center.post(name: NSMenu.didBeginTrackingNotification, object: menu)
        center.post(name: NSMenu.didEndTrackingNotification, object: menu)
        routeSelectAll(fresh, encoder: replacement, responder: NSView())
        #expect(replacement.actions.isEmpty)

        // A genuinely new menu opening is acquired through AppKit tracking, not the local event monitor.
        event = try mouse(.leftMouseDown, at: 22)
        center.post(name: NSMenu.didBeginTrackingNotification, object: menu)
        event = try mouse(.leftMouseUp, at: 23)
        center.post(name: NSMenu.didEndTrackingNotification, object: menu)
        center.post(name: NSMenu.willSendActionNotification, object: menu)
        #expect(fence.currentMenuInvocationIsAllowed)
        routeSelectAll(old, encoder: replacement, responder: field)
        #expect(field.selectedRange() == NSRange(location: 3, length: 0))
        routeSelectAll(fresh, encoder: replacement, responder: field)
        #expect(field.selectedRange() == NSRange(location: 0, length: field.string.utf16.count))
        routeSelectAll(fresh, encoder: replacement, responder: NSView())
        #expect(replacement.actions == [.executeCommand(name: "select_all")])
        center.post(name: NSMenu.didSendActionNotification, object: menu)
    }

    @Test("a menu invocation acquired before interruption stays revoked through its eventual command route")
    func delayedInvocation() throws {
        let gui = GUIState()
        let center = NotificationCenter()
        let menu = NSMenu(title: "File")
        var event: NSEvent? = try key(at: 10)
        let fence = NativeMenuInputFence(gui: gui, notificationCenter: center, currentEvent: { event })
        fence.startObserving()
        defer { fence.stopObserving() }
        center.post(name: NSMenu.willSendActionNotification, object: menu)
        gui.setLocalEditorRecoveryPaused(true)
        fence.retireTracking()
        gui.setLocalEditorRecoveryPaused(false)
        fence.resume(at: 20)
        let fresh = fence.capture()
        let encoder = SpyEncoder()
        event = try key(at: 21)
        if let event { fence.observeAdmittedEvent(event) }
        routeSelectAll(fresh, encoder: encoder, responder: NSView())
        #expect(encoder.actions.isEmpty)
        #expect(!fence.currentMenuInvocationIsAllowed)
        center.post(name: NSMenu.didSendActionNotification, object: menu)

        center.post(name: NSMenu.willSendActionNotification, object: menu)
        routeSelectAll(fresh, encoder: encoder, responder: NSView())
        #expect(fence.currentMenuInvocationIsAllowed)
        center.post(name: NSMenu.didSendActionNotification, object: menu)
        #expect(encoder.actions == [.executeCommand(name: "select_all")])
        #expect(fence.currentMenuInvocationIsAllowed) // non-menu termination retains its normal policy
    }

    @Test("old static and leader commands cannot send through the replacement encoder; fresh shortcut can")
    func outboundMenuCommands() throws {
        let app = AppState()
        let old = app.menuInput.capture()
        let original = SpyEncoder()
        app.encoder = original
        app.sendMenuAction(.executeCommand(name: "save"), acquired: old)
        #expect(original.actions == [.executeCommand(name: "save")])

        app.gui.setLocalEditorRecoveryPaused(true)
        app.menuInput.retireTracking()
        let waiting = app.menuInput.capture()
        app.sendMenuAction(.executeCommand(name: "save"), acquired: waiting)
        #expect(original.actions == [.executeCommand(name: "save")])
        app.encoder = SpyEncoder()
        let replacement = try #require(app.encoder as? SpyEncoder)
        app.gui.setLocalEditorRecoveryPaused(false)
        app.menuInput.resume(at: 20)
        let fresh = app.menuInput.capture()

        let delayedKey = try key(at: 19)
        let oldRepeat = try key(at: 21, repeatKey: true)
        for event in [delayedKey, oldRepeat] {
            #expect(app.menuInput.withKeyEquivalent(event) {
                Issue.record("A stale key must not reach the menu's key-equivalent route")
                return false
            })
        }
        for event in [try key(at: 22), try key(at: 23, repeatKey: true)] {
            #expect(app.menuInput.withKeyEquivalent(event) {
                app.sendMenuAction(.executeCommand(name: "save"), acquired: old)
                app.sendMenuAction(.executeCommand(name: "save"), acquired: waiting)
                app.sendMenuAction(.executeCommand(name: "jump_back"), acquired: fresh)
                return true
            })
        }
        #expect(replacement.actions == [.executeCommand(name: "jump_back"), .executeCommand(name: "jump_back")])
    }

    private func routeSelectAll(_ acquired: NativeMenuInputFence.Action, encoder: SpyEncoder, responder: NSResponder) {
        NativeMenuTextRouter.route(.selectAll, acquired: acquired, encoder: encoder, responder: responder) { selector, target in
            target.tryToPerform(selector, with: nil)
        } fallback: { $0.send(.executeCommand(name: "select_all")) }
    }

    private func mouse(_ type: NSEvent.EventType, at timestamp: TimeInterval) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(with: type, location: .zero, modifierFlags: [], timestamp: timestamp,
                                      windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    }

    private func key(at timestamp: TimeInterval, repeatKey: Bool = false) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: timestamp,
                                    windowNumber: 0, context: nil, characters: "a", charactersIgnoringModifiers: "a", isARepeat: repeatKey, keyCode: 0))
    }
}
