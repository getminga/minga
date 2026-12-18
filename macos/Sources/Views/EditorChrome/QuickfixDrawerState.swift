import MingaProtocol
import Observation

/// The BEAM's committed quickfix list, with the rows the shared Rust core keeps for it across metadata-only frames.
@Observable
public final class QuickfixDrawerState {
    public private(set) var drawer: Wire.QuickfixDrawer = .hidden
    @ObservationIgnored let viewport = ListDrawerViewport()

    public init() {}

    /// Shows the committed drawer, leaving observers alone when nothing they draw changed.
    public func update(_ next: Wire.QuickfixDrawer) {
        guard next != drawer else { return }
        drawer = next
    }

    /// Clears resident rows when the frontend loses its committed base.
    public func hide() {
        viewport.reset()
        update(.hidden)
    }
}
