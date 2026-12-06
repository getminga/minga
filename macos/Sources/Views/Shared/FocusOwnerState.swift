import AppKit
import MingaProtocol
import Observation
import SwiftUI


/// Read-only SwiftUI mirror. Only EditorFocusPolicy publishes changes through its SPI.
@Observable
public final class FocusOwnerState {
    public private(set) var decodedOwner: Wire.FocusOwner?

    public init() {}

    @_spi(FocusPolicy) public func publish(owner: Wire.FocusOwner?) {
        decodedOwner = owner
    }
}

/// Narrow focus-policy access shared by native fields and SwiftUI chrome leaves.
public protocol EditorFocusControlling: AnyObject, Sendable {
    var focusOwnerState: FocusOwnerState { get }
    var localEditorInputPaused: Bool { get }
    func register(_ responder: NSResponder, as kind: Wire.FocusOwner.Responder)
    /// A registered native responder became attached to its actual window.
    func nativeResponderDidAttach(_ responder: NSResponder, as kind: Wire.FocusOwner.Responder)
    func unregister(_ responder: NSResponder, as kind: Wire.FocusOwner.Responder)
    func nativeTextEditingDidEnd()
    func routeHoverSelectionKey(_ event: NSEvent, from document: NSView) -> Bool
}

/// Native fields may initialize their field editor after policy focus succeeds.
public protocol EditorFocusReceiving: AnyObject {
    func editorFocusDidApply()
}

/// Mounted native text fields discard any deferred input at the local Editor boundary.
@_spi(FocusPolicy) public protocol LocalEditorInputInvalidating: AnyObject {
    func invalidateLocalEditorInput()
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
