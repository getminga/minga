import Observation

/// The BEAM's committed Show output run (docs/GUI_PROTOCOL.md 0xBA) and the lines the shared Rust core holds for it. The core installs, prunes and appends the lines; the BEAM owns the stage, the hints, the selection and the mark.
@Observable
public final class InstallOutputDrawerState {
    /// The drawer's header, focus, selection and mark, separate from its lines so a selection update never touches them.
    nonisolated public struct Presentation: Equatable, Sendable {
        /// The install's stage (`install_stage`).
        public enum Stage: UInt8, Sendable { case waiting = 0, resolving, downloading, compiling, ready, failed }

        /// A footer hint and the action a click on it sends.
        public struct Hint: Equatable, Sendable {
            public enum Action: UInt8, Sendable { case close = 0, retry = 1 }

            public let action: Action
            public let key: String
            public let label: String

            public init(action: Action, key: String, label: String) {
                self.action = action
                self.key = key
                self.label = label
            }
        }

        /// The identity of one install run of one extension; a retry is a new offer.
        public let offer: UInt64
        public let focused: Bool
        public let name: String
        public let stage: Stage
        public let stageLabel: String
        public let caption: String
        public let hints: [Hint]
        public let follow: Bool
        public let selectedID: UInt32
        public let markedID: UInt32

        public init(
            offer: UInt64, focused: Bool, name: String, stage: Stage, stageLabel: String, caption: String,
            hints: [Hint], follow: Bool, selectedID: UInt32, markedID: UInt32
        ) {
            self.offer = offer
            self.focused = focused
            self.name = name
            self.stage = stage
            self.stageLabel = stageLabel
            self.caption = caption
            self.hints = hints
            self.follow = follow
            self.selectedID = selectedID
            self.markedID = markedID
        }
    }

    /// One line of the installer's output. Its id is its line number in the run, starting at 1.
    nonisolated public struct Line: Identifiable, Equatable, Sendable {
        public let id: UInt32
        public let text: String

        public init(id: UInt32, text: String) {
            self.id = id
            self.text = text
        }
    }

    /// The run's lines in ascending id order, read where they are held: the committed chrome snapshot's lines, which the core hands out one at a time, or a fixed list for a preview. A frame that appends a line hands over the core's lines without copying the run's output into Swift.
    nonisolated public struct Lines: RandomAccessCollection, Sendable {
        private let lineCount: Int
        private let lineAt: @Sendable (Int) -> Line
        private let idAt: @Sendable (Int) -> UInt32

        /// Lines read through `line` and `id`, which take an index below `count`.
        public init(count: Int, line: @escaping @Sendable (Int) -> Line, id: @escaping @Sendable (Int) -> UInt32) {
            lineCount = count
            lineAt = line
            idAt = id
        }

        /// A fixed list of lines, for a preview or a run with none.
        public init(_ lines: [Line] = []) {
            self.init(count: lines.count, line: { lines[$0] }, id: { lines[$0].id })
        }

        public var startIndex: Int { 0 }
        public var endIndex: Int { lineCount }
        public subscript(position: Int) -> Line { lineAt(position) }

        /// The id of line `position`, without reading its text.
        public func id(at position: Int) -> UInt32 { idAt(position) }

        /// The newest line's id, without reading the line.
        public var lastID: UInt32? { isEmpty ? nil : idAt(lineCount - 1) }

        /// Each line's position and id, which is what a list needs to lay out and identify lines it has not drawn yet; read a line's text only when drawing it.
        public var refs: Refs { Refs(lines: self) }

        /// One line's position in these lines and its id.
        nonisolated public struct Ref: Identifiable, Sendable {
            public let index: Int
            public let id: UInt32
        }

        /// The lines' positions and ids, read without reading any line's text.
        nonisolated public struct Refs: RandomAccessCollection, Sendable {
            let lines: Lines
            public var startIndex: Int { 0 }
            public var endIndex: Int { lines.count }
            public subscript(position: Int) -> Ref { Ref(index: position, id: lines.id(at: position)) }
        }
    }

    /// The shown run, or nil while the drawer is hidden.
    public private(set) var presentation: Presentation?
    public private(set) var lines = Lines()

    public init() {}

    /// Shows the committed run. `lines` replaces the held lines when the frame changed them; `nil` keeps them.
    public func update(_ next: Presentation, lines: Lines?) {
        if let lines { self.lines = lines }
        if presentation != next { presentation = next }
    }

    /// A hidden drawer keeps neither its run nor its lines.
    public func hide() {
        if presentation != nil { presentation = nil }
        if !lines.isEmpty { lines = Lines() }
    }
}
