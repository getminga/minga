import MingaProtocol
import Observation

/// The BEAM's committed Show output run. Lines survive later frames for the same offer: a line whose id is already
/// held is replaced (the newest line can still be growing) and the rest append.
@Observable
public final class InstallOutputDrawerState {
    public private(set) var drawer: Wire.InstallOutputDrawer = .hidden

    public init() {}

    /// Installs a new run, or carries the resident lines into the next update of the same run.
    public func update(_ update: Wire.InstallOutputDrawer) {
        var next = update
        if !next.replaceLines {
            guard next.offer == drawer.offer else { return }
            next.lines = Self.merge(drawer.lines, update.lines)
        }
        guard next != drawer else { return }
        drawer = next
    }

    /// Clears resident lines when the frontend loses its committed base.
    public func hide() {
        update(.hidden)
    }

    /// Keeps every held line older than the first new one, then takes the new lines in order.
    static func merge(_ held: [Wire.InstallOutputLine], _ newer: [Wire.InstallOutputLine]) -> [Wire.InstallOutputLine] {
        guard let first = newer.first else { return held }
        return held.prefix { $0.id < first.id } + newer
    }
}
