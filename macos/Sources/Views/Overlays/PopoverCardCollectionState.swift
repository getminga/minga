/// Observable collection state for multi-instance popover card surfaces (extension panels).

import Observation
import MingaProtocol

/// Holds multiple concurrently displayed popover cards sharing a surface (extension panels).
@Observable
public final class PopoverCardCollectionState {
    public init(surface: Wire.PopoverCardSurface = .extensionPanel) {
        self.surface = surface
    }

    public let surface: Wire.PopoverCardSurface
    public private(set) var cards: [Wire.PopoverCard] = []

    /// Replaces the displayed cards with the committed visible list ordered by ascending `cardID`.
    public func update(_ next: [Wire.PopoverCard]) {
        let visible = next.filter(\.isVisible)
        guard visible != cards else { return }
        cards = visible
    }

    /// Returns visible cards matching a placement (dock bottom, dock right, or floating).
    public func cards(for placement: Wire.PopoverPlacement) -> [Wire.PopoverCard] {
        cards.filter { $0.placement == placement }
    }

    public var hasVisibleCards: Bool { !cards.isEmpty }

    public func hideAll() {
        guard !cards.isEmpty else { return }
        cards = []
    }
}
