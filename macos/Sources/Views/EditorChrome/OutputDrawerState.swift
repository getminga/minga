import MingaProtocol
import Observation

/// The committed output offer and the rows the shared Rust core holds for it. The core prunes and appends the rows; the BEAM owns filtering and selection.
@Observable
public final class OutputDrawerState {
    /// Presentation metadata is separate from the rows so a focus or selection update never touches them.
    nonisolated public struct Presentation: Equatable, Sendable {
        public let offer: UInt64
        public let streamInstance: UInt32
        public let focused: Bool
        public let title: String
        public let levelMask: UInt8
        public let subsystemMask: UInt8
        public let query: String
        public let selectedID: UInt32
        public let follow: Bool
        public let heightPercent: UInt8
        public let anchorID: UInt32
        public let resumeGeneration: UInt32
        public let scrollSequence: UInt32
        /// The BEAM's words for the level filter, such as "Info and up".
        public let levelLabel: String
        /// The BEAM's words for the source (subsystem) filter, such as "All sources".
        public let subsystemLabel: String
        /// True while any filter differs from the preset's defaults, which is when Reset filters is offered.
        public let filtersChanged: Bool

        public init(
            offer: UInt64, streamInstance: UInt32, focused: Bool, title: String, levelMask: UInt8,
            subsystemMask: UInt8, query: String, selectedID: UInt32, follow: Bool, heightPercent: UInt8,
            anchorID: UInt32, resumeGeneration: UInt32, scrollSequence: UInt32,
            levelLabel: String, subsystemLabel: String, filtersChanged: Bool
        ) {
            self.offer = offer
            self.streamInstance = streamInstance
            self.focused = focused
            self.title = title
            self.levelMask = levelMask
            self.subsystemMask = subsystemMask
            self.query = query
            self.selectedID = selectedID
            self.follow = follow
            self.heightPercent = heightPercent
            self.anchorID = anchorID
            self.resumeGeneration = resumeGeneration
            self.scrollSequence = scrollSequence
            self.levelLabel = levelLabel
            self.subsystemLabel = subsystemLabel
            self.filtersChanged = filtersChanged
        }

        func hasSameFilter(as other: Self) -> Bool {
            levelMask == other.levelMask && subsystemMask == other.subsystemMask && query == other.query
        }
    }

    /// The drawer's rows in ascending id order, read where they are held: the committed chrome snapshot's rows, which the core hands out one at a time, or a fixed list for a preview. A frame that appends a message hands over the core's new rows without copying the history into Swift.
    nonisolated public struct Rows: RandomAccessCollection, Sendable {
        private let rowCount: Int
        private let rowAt: @Sendable (Int) -> Wire.OutputDrawerRow
        private let idAt: @Sendable (Int) -> UInt32

        /// Rows read through `row` and `id`, which take an index below `count`.
        public init(count: Int, row: @escaping @Sendable (Int) -> Wire.OutputDrawerRow, id: @escaping @Sendable (Int) -> UInt32) {
            rowCount = count
            rowAt = row
            idAt = id
        }

        /// A fixed list of rows, for a preview or a drawer with none.
        public init(_ rows: [Wire.OutputDrawerRow] = []) {
            self.init(count: rows.count, row: { rows[$0] }, id: { rows[$0].id })
        }

        public var startIndex: Int { 0 }
        public var endIndex: Int { rowCount }
        public subscript(position: Int) -> Wire.OutputDrawerRow { rowAt(position) }

        /// The id of row `position`, without reading its text.
        public func id(at position: Int) -> UInt32 { idAt(position) }

        /// The first row's id, without reading the row.
        public var firstID: UInt32? { isEmpty ? nil : idAt(0) }

        /// The newest row's id, without reading the row.
        public var lastID: UInt32? { isEmpty ? nil : idAt(rowCount - 1) }

        /// Each row's position and id, which is what a list needs to lay out and identify rows it has not drawn yet; read a row's text only when drawing it.
        public var refs: Refs { Refs(rows: self) }

        /// One row's position in these rows and its id.
        nonisolated public struct Ref: Identifiable, Sendable {
            public let index: Int
            public let id: UInt32
        }

        /// The rows' positions and ids, read without reading any row's text.
        nonisolated public struct Refs: RandomAccessCollection, Sendable {
            let rows: Rows
            public var startIndex: Int { 0 }
            public var endIndex: Int { rows.count }
            public subscript(position: Int) -> Ref { Ref(index: position, id: rows.id(at: position)) }
        }
    }

    public private(set) var presentation: Presentation?
    public private(set) var rows = Rows()

    public init() {}

    /// Shows the committed drawer. `rows` replaces the held rows when the frame changed them; `nil` keeps them.
    public func update(_ next: Presentation, rows: Rows?) {
        if let rows { self.rows = rows }
        if presentation != next { presentation = next }
    }

    /// A hidden drawer keeps neither its offer nor its rendered output.
    public func hide() {
        if presentation != nil { presentation = nil }
        if !rows.isEmpty { rows = Rows() }
    }

    /// Whether the committed list holds row `id`, without reading the row.
    public func contains(id: UInt32) -> Bool {
        let index = lowerBound(id)
        return index != rows.endIndex && rows.id(at: index) == id
    }

    /// Finds a row in the exact committed, already filtered list.
    public func row(id: UInt32) -> Wire.OutputDrawerRow? {
        let index = lowerBound(id)
        guard index != rows.endIndex, rows.id(at: index) == id else { return nil }
        return rows[index]
    }

    /// Returns the next matching identity, or the last row if the anchor was beyond the new end.
    func clampedAnchor(_ id: UInt32) -> UInt32? {
        guard !rows.isEmpty else { return nil }
        let index = lowerBound(id)
        return rows.id(at: index == rows.endIndex ? rows.endIndex - 1 : index)
    }

    private func lowerBound(_ id: UInt32) -> Int {
        var low = rows.startIndex
        var high = rows.endIndex
        while low < high {
            let mid = low + (high - low) / 2
            if rows.id(at: mid) < id { low = mid + 1 } else { high = mid }
        }
        return low
    }
}
