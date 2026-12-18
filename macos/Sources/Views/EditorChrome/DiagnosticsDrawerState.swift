import MingaProtocol
import Observation

/// The BEAM's committed Diagnostics offer, with the rows the shared Rust core keeps for it across metadata-only frames.
@Observable
public final class DiagnosticsDrawerState {
    public private(set) var drawer: Wire.DiagnosticsDrawer = .hidden
    @ObservationIgnored let viewport = ListDrawerViewport()

    public init() {}

    /// Shows the committed drawer, leaving observers alone when nothing they draw changed.
    public func update(_ next: Wire.DiagnosticsDrawer) {
        guard next != drawer else { return }
        drawer = next
    }

    /// Clears resident rows when the frontend loses its committed base.
    public func hide() {
        viewport.reset()
        update(.hidden)
    }
}
