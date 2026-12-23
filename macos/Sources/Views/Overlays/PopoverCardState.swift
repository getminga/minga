/// Observable state for shared popover card surfaces (`gui_popover_card`, `0xBC`).

import AppKit
import Observation
import MingaProtocol

/// Holds one singleton popover card surface (hover, signature help, or float popup).
@Observable
public final class PopoverCardState {
    public init(surface: Wire.PopoverCardSurface) {
        self.surface = surface
        self.card = .hidden(surface: surface)
    }

    public let surface: Wire.PopoverCardSurface
    public private(set) var card: Wire.PopoverCard

    public var isVisible: Bool { card.isVisible }

    // Weak native view handles used for pointer occlusion and keyboard scrolling, not protocol state.
    @ObservationIgnored private weak var pointerSurface: NSView?
    @ObservationIgnored private weak var scrollingDocument: NSView?
    @ObservationIgnored private var scrollingOfferID: UInt64?

    /// Installs the committed popover card when it differs from the current one.
    public func update(_ next: Wire.PopoverCard) {
        guard next != card else { return }
        card = next
    }

    /// Hides the card and clears its content.
    public func hide() {
        let hidden = Wire.PopoverCard.hidden(surface: surface)
        guard card != hidden else { return }
        card = hidden
    }

    @MainActor
    func registerScrollingDocument(_ document: NSView, offerID: UInt64?) {
        scrollingDocument = document
        scrollingOfferID = offerID
    }

    /// Moves the native document viewport shared with the wheel without changing the committed card.
    @MainActor
    public func scrollFocusedDocument(_ event: NSEvent, in window: NSWindow?) -> Bool {
        guard card.focused, card.offer == scrollingOfferID, let window,
              let scroll = scrollingDocument?.enclosingScrollView, scroll.window === window,
              !scroll.isHiddenOrHasHiddenAncestor, let document = scroll.documentView else { return false }

        let modifiers = event.modifierFlags.intersection([.shift, .control, .option, .command])
        let clip = scroll.contentView
        let line = max(1, scroll.verticalLineScroll)
        let step: CGFloat
        switch (event.charactersIgnoringModifiers, modifiers) {
        case ("j", []): step = line
        case ("k", []): step = -line
        case ("d", .control): step = max(line, clip.bounds.height / 2)
        case ("u", .control): step = -max(line, clip.bounds.height / 2)
        default: return false
        }

        var bounds = clip.bounds
        bounds.origin.y += document.isFlipped ? step : -step
        clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
        scroll.reflectScrolledClipView(clip)
        return true
    }

    @MainActor
    func registerPointerSurface(_ view: NSView) {
        pointerSurface = view
    }

    /// Returns whether a visible card owns the pointer in this native window.
    @MainActor
    public func capturesPointer(at locationInWindow: NSPoint, window: NSWindow?) -> Bool {
        guard card.isVisible,
              let window, let surface = pointerSurface, surface.window === window else { return false }
        return surface.bounds.contains(surface.convert(locationInWindow, from: nil))
    }
}
