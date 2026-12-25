import AppKit
import MingaProtocol
import Observation
import SwiftUI


/// Read-only SwiftUI mirror. Only EditorFocusPolicy publishes changes through its SPI.
@Observable
public final class FocusOwnerState {
    public private(set) var decodedOwner: Wire.FocusOwner?
    /// True when a BEAM prompt owns input and no active IME composition is deferring the handoff.
    public private(set) var promptControlsSuspended = false

    public init() {}

    @_spi(FocusPolicy) public func publish(owner: Wire.FocusOwner?) {
        decodedOwner = owner
    }

    @_spi(FocusPolicy) public func publishPromptSuspended(_ suspended: Bool) {
        if promptControlsSuspended != suspended {
            promptControlsSuspended = suspended
        }
    }
}

/// Narrow focus-policy access shared by native fields and SwiftUI chrome leaves.
public protocol EditorFocusControlling: AnyObject, Sendable {
    var focusOwnerState: FocusOwnerState { get }
    func register(_ responder: NSResponder, as kind: Wire.FocusOwner.Responder)
    /// A registered native responder became attached to its actual window.
    func nativeResponderDidAttach(_ responder: NSResponder, as kind: Wire.FocusOwner.Responder)
    func unregister(_ responder: NSResponder, as kind: Wire.FocusOwner.Responder)
    func registerLocalTextField(_ responder: NSResponder, wantsFocus: Bool)
    func nativeLocalTextFieldDidAttach(_ responder: NSResponder)
    func unregisterLocalTextField(_ responder: NSResponder)
    func nativeTextEditingDidEnd()
    func registerModalKeyHandler(_ id: UUID, accessibilityTarget: AnyObject?, handler: @escaping @MainActor (NSEvent) -> Bool)
    func unregisterModalKeyHandler(_ id: UUID)
    func routeHoverSelectionKey(_ event: NSEvent, from document: NSView) -> Bool
}

/// Native fields may initialize their field editor after policy focus succeeds.
public protocol EditorFocusReceiving: AnyObject {
    func editorFocusDidApply()
}

private struct EditorFocusPolicyKey: EnvironmentKey {
    static let defaultValue: (any EditorFocusControlling)? = nil
}

extension EnvironmentValues {
    /// Injected at the application boundary; previews may omit a native focus policy.
    public var editorFocusPolicy: (any EditorFocusControlling)? {
        get { self[EditorFocusPolicyKey.self] }
        set { self[EditorFocusPolicyKey.self] = newValue }
    }
}
