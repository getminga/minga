import MingaProtocol
import Observation

/// The BEAM's committed structured list offer, with the rows the shared Rust core keeps across metadata-only frames.
@Observable
public final class StructuredListState {
    public let surface: Wire.StructuredListSurface
    public private(set) var list: Wire.StructuredList
    @ObservationIgnored let viewport = ListDrawerViewport()

    public init(surface: Wire.StructuredListSurface) {
        self.surface = surface
        self.list = .hidden(surface: surface)
    }

    /// Shows the committed list, leaving observers alone when nothing they draw changed.
    public func update(_ next: Wire.StructuredList) {
        guard next != list else { return }
        list = next
    }

    /// Clears resident rows when the frontend loses its committed base.
    public func hide() {
        viewport.reset()
        update(.hidden(surface: surface))
    }
}
