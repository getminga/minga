import MingaProtocol
import Observation

/// The BEAM's committed Show output run (docs/GUI_PROTOCOL.md 0xBA). A replacement installs the lines it carries; an
/// append for the same offer drops the lines below `first_retained_id` and adds the new ones. The frame transaction has
/// already checked that an append continues these lines, so `update` only applies it.
@Observable
public final class InstallOutputDrawerState {
    /// The drawer's header, focus, selection and mark from the newest update; its `lines` are not kept.
    public private(set) var drawer: Wire.InstallOutputDrawer = .hidden
    /// Every line the frontend holds for the offer, in id order.
    public private(set) var lines: ArraySlice<Wire.InstallOutputLine> = []

    public init() {}

    /// The offer the frontend shows and the id the next append must start at, which the frame transaction checks.
    public var cursor: InstallOutputCursor {
        InstallOutputCursor(offer: drawer.offer, nextLineID: drawer.nextLineID(after: lines.last?.id))
    }

    public func update(_ update: Wire.InstallOutputDrawer) {
        if update.replaceLines {
            let replaced = update.lines[...]
            if replaced != lines { lines = replaced }
        } else {
            guard update.offer == drawer.offer, update.offer != 0 else { return }
            let retained = lines.firstIndex { $0.id >= update.firstRetainedID } ?? lines.endIndex
            if retained != lines.startIndex {
                lines = lines[retained...]
                // Reclaim the dropped prefix in bulk rather than shifting the kept lines on every prune.
                if lines.isEmpty {
                    lines = []
                } else if lines.startIndex >= lines.count {
                    lines = Array(lines)[...]
                }
            }
            if !update.lines.isEmpty { lines.append(contentsOf: update.lines) }
        }
        let header = Wire.InstallOutputDrawer(
            offer: update.offer, focused: update.focused, name: update.name, stage: update.stage,
            stageLabel: update.stageLabel, caption: update.caption, hints: update.hints, follow: update.follow,
            selectedID: update.selectedID, markedID: update.markedID, replaceLines: update.replaceLines,
            firstRetainedID: update.firstRetainedID, lines: []
        )
        if header != drawer { drawer = header }
    }

    /// Clears resident lines when the frontend loses its committed base.
    public func hide() {
        update(.hidden)
    }
}

/// What the frame transaction needs to check an append: the offer shown and the id its first line must carry.
public struct InstallOutputCursor: Equatable, Sendable {
    public let offer: UInt64
    public let nextLineID: UInt32

    public static let hidden = InstallOutputCursor(offer: 0, nextLineID: 0)

    public init(offer: UInt64, nextLineID: UInt32) {
        self.offer = offer
        self.nextLineID = nextLineID
    }

    /// The cursor after `update` applies, or nil when it is an append that does not continue these lines.
    public func applying(_ update: Wire.InstallOutputDrawer) -> InstallOutputCursor? {
        if update.replaceLines {
            let held = update.lines.last?.id
            return InstallOutputCursor(offer: update.offer, nextLineID: update.nextLineID(after: held))
        }
        guard update.offer != 0, update.offer == offer else { return nil }
        // Lines below first_retained_id are dropped; the next id is one past the newest kept line, or first_retained_id.
        let expected = max(nextLineID, update.firstRetainedID)
        guard let first = update.lines.first else {
            return InstallOutputCursor(offer: offer, nextLineID: expected)
        }
        guard first.id == expected, let last = update.lines.last else { return nil }
        return InstallOutputCursor(offer: offer, nextLineID: last.id &+ 1)
    }
}
