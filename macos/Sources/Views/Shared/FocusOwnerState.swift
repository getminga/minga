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

/// Native panel slots reachable via `F6` / `Shift+F6` keyboard cycling from the editor.
public enum NativePanelFocusKind: Equatable, Sendable {
    /// The leading sidebar.
    case sidebar
    case trailingSidebar
    case editTimeline
    case extensionPanel(cardID: UInt64)
    case agentChat
    case agentWorkingFolder
    case subagentPeek
    case agentErrorRecovery
}

/// AppKit responder representing a mounted native sidebar or strip panel that handles its own keyboard traversal and activation.
@MainActor
public protocol NativePanelFocusResponder: NSResponder {
    var hasFocusableControls: Bool { get }
    /// The committed offer represented by a focused extension card responder.
    var extensionCardFocusOffer: UInt64? { get }
    var extensionRailFocusOffer: UInt64? { get }
    func enterPanelFocus(fromEnd: Bool)
    func exitPanelFocus()
}

public extension NativePanelFocusResponder {
    var extensionCardFocusOffer: UInt64? { nil }
    var extensionRailFocusOffer: UInt64? { nil }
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
    func registerNativePanel(_ responder: any NativePanelFocusResponder, kind: NativePanelFocusKind)
    func unregisterNativePanel(_ responder: any NativePanelFocusResponder, kind: NativePanelFocusKind)
    func cycleNativePanelFocus(reverse: Bool) -> Bool
    func returnFocusFromNativePanel()
    func routeExtensionCardKey(_ event: NSEvent, from responder: any NativePanelFocusResponder) -> Bool
}

public extension EditorFocusControlling {
    func registerNativePanel(_ responder: any NativePanelFocusResponder, kind: NativePanelFocusKind) {}
    func unregisterNativePanel(_ responder: any NativePanelFocusResponder, kind: NativePanelFocusKind) {}
    func cycleNativePanelFocus(reverse: Bool) -> Bool { false }
    func returnFocusFromNativePanel() {}
    func routeExtensionCardKey(_ event: NSEvent, from responder: any NativePanelFocusResponder) -> Bool { false }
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
