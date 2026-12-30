import AppKit
import MingaUI

/// Keeps standard macOS editing commands local when an AppKit field editor owns focus.
@MainActor
package enum NativeTextCommandRouter {
    package enum Command: String, CaseIterable {
        case undo = "undo:"
        case redo = "redo:"
        case cut = "cut:"
        case copy = "copy:"
        case paste = "paste:"
        case selectAll = "selectAll:"

        var selector: Selector { Selector((rawValue)) }
    }

    static func perform(_ command: Command, application: NSApplication = NSApp) -> Bool {
        route(command, to: application.keyWindow?.firstResponder) { selector, target in
            application.sendAction(selector, to: target, from: nil)
        }
    }

    package static func route(
        _ command: Command,
        to responder: NSResponder?,
        send: (Selector, NSResponder) -> Bool
    ) -> Bool {
        guard let responder, handles(command, responder: responder) else { return false }
        return send(command.selector, responder)
    }

    static func handles(_ responder: NSResponder?) -> Bool {
        responder is NSTextView
    }

    static func handles(_ command: Command, responder: NSResponder?) -> Bool {
        guard let responder else { return false }
        if responder is NSTextView { return true }
        return command == .copy && isNativeCopySelectionResponder(responder)
    }

    /// Identifies read-only native text selection responders (such as SwiftUI's `.textSelection(.enabled)` view) that handle `copy:` without being `NSTextView`.
    static func isNativeCopySelectionResponder(_ responder: NSResponder?) -> Bool {
        guard let responder else { return false }
        if responder is NSTextView || responder is NSTextField { return false }
        guard responder is NSView else { return false }
        return responder.responds(to: Command.copy.selector)
    }

    static func isAvailable(
        _ command: Command,
        to responder: NSResponder?,
        target: (Selector, NSResponder) -> Any?
    ) -> Bool {
        guard let responder, handles(command, responder: responder) else { return false }
        if let textView = responder as? NSTextView {
            switch command {
            case .undo:
                return textView.undoManager?.canUndo ?? false
            case .redo:
                return textView.undoManager?.canRedo ?? false
            case .cut, .copy, .paste, .selectAll:
                break
            }
        }
        guard let actionTarget = target(command.selector, responder) else { return false }
        let menuItem = NSMenuItem(title: "", action: command.selector, keyEquivalent: "")
        if let validator = actionTarget as? NSMenuItemValidation {
            return validator.validateMenuItem(menuItem)
        }
        let object = actionTarget as AnyObject
        if object.responds(to: #selector(NSMenuItemValidation.validateMenuItem(_:))) {
            return object.validateMenuItem?(menuItem) ?? false
        }
        if let validator = actionTarget as? NSUserInterfaceValidations {
            return validator.validateUserInterfaceItem(menuItem)
        }
        if object.responds(to: #selector(NSUserInterfaceValidations.validateUserInterfaceItem(_:))) {
            return object.validateUserInterfaceItem?(menuItem) ?? false
        }
        return true
    }
}

/// Routes standard Edit menu actions to the focused native field editor or one BEAM-owned editor fallback.
@MainActor
package enum NativeMenuTextRouter {
    package static func perform(
        _ command: NativeTextCommandRouter.Command,
        encoder: OutboundActionEncoding?,
        fallbackAllowed: Bool = true,
        startupResponder: NSResponder? = nil,
        application: NSApplication = NSApp,
        fallback: (OutboundActionEncoding) -> Void
    ) {
        route(
            command,
            encoder: encoder,
            fallbackAllowed: fallbackAllowed,
            responder: application.keyWindow?.firstResponder ?? startupResponder
        ) { selector, target in
            // The native document owns the undo stack. NSTextView does not
            // implement undo: or redo: as directly targeted menu actions.
            switch command {
            case .undo: target.undoManager?.undo()
            case .redo: target.undoManager?.redo()
            default: return application.sendAction(selector, to: target, from: nil)
            }
            return true
        } fallback: {
            fallback($0)
        }
    }

    package static func isAvailable(
        _ command: NativeTextCommandRouter.Command,
        encoder: OutboundActionEncoding?,
        fallbackAvailable: Bool = true,
        startupResponder: NSResponder? = nil,
        application: NSApplication = NSApp
    ) -> Bool {
        isAvailable(
            command,
            encoder: encoder,
            fallbackAvailable: fallbackAvailable,
            responder: application.keyWindow?.firstResponder ?? startupResponder
        ) { selector, responder in
            application.target(forAction: selector, to: responder, from: nil)
        }
    }

    package static func route(
        _ command: NativeTextCommandRouter.Command,
        encoder: OutboundActionEncoding?,
        fallbackAllowed: Bool = true,
        responder: NSResponder?,
        sendNative: (Selector, NSResponder) -> Bool,
        fallback: (OutboundActionEncoding) -> Void
    ) {
        if NativeTextCommandRouter.handles(command, responder: responder) {
            _ = NativeTextCommandRouter.route(command, to: responder, send: sendNative)
            return
        }
        guard fallbackAllowed, let encoder else { return }
        fallback(encoder)
    }

    package static func isAvailable(
        _ command: NativeTextCommandRouter.Command,
        encoder: OutboundActionEncoding?,
        fallbackAvailable: Bool = true,
        responder: NSResponder?,
        target: (Selector, NSResponder) -> Any?
    ) -> Bool {
        if NativeTextCommandRouter.handles(command, responder: responder) {
            return NativeTextCommandRouter.isAvailable(command, to: responder, target: target)
        }
        return encoder != nil && fallbackAvailable
    }
}
