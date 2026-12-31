import Foundation
import MingaProtocol
import Observation

/// Lazy backing store for structured list rows, keeping `MingaUI` independent of `MingaRustCore`.
nonisolated public protocol StructuredListRowBacking: Sendable {
    var count: Int { get }
    func isSameBacking(as other: any StructuredListRowBacking) -> Bool
    func id(at index: Int) -> UInt64
    func row(at index: Int) -> Wire.StructuredListRow
}

/// One keyboard-focusable control inside a sidebar or strip `StructuredListView`.
public struct StructuredListKeyboardTarget: Equatable, Hashable, Sendable {
    public let stableID: String
    public let actionID: String
    public let rowID: UInt64
    public let accessibilityLabel: String

    public init(stableID: String, actionID: String, rowID: UInt64, accessibilityLabel: String) {
        self.stableID = stableID
        self.actionID = actionID
        self.rowID = rowID
        self.accessibilityLabel = accessibilityLabel
    }
}

/// The BEAM's committed structured list offer, with its rows kept separate so append and metadata-only frames avoid copying unchanged rows.
@Observable
public final class StructuredListState {
    /// A row's position and id for `ForEach`, so SwiftUI reads row strings only when a row draws.
    nonisolated public struct RowRef: Identifiable, Equatable, Sendable {
        public let index: Int
        public let id: UInt64
    }

    /// Lazy or eager backing store for a structured list's rows in strictly ascending id order.
    nonisolated public struct Rows: RandomAccessCollection, Equatable, Sendable {
        private enum Source: Equatable, Sendable {
            case array([Wire.StructuredListRow])
            case backing(any StructuredListRowBacking)

            static func == (lhs: Source, rhs: Source) -> Bool {
                switch (lhs, rhs) {
                case (.array(let a), .array(let b)):
                    return a == b
                case (.backing(let a), .backing(let b)):
                    return a.isSameBacking(as: b)
                default:
                    return false
                }
            }
        }

        private let source: Source
        private let indexByID: [UInt64: Int]
        /// Every row's position and id, read without decoding row strings.
        public let refs: [RowRef]

        public static let empty = Rows([])

        public init(_ rows: [Wire.StructuredListRow]) {
            self.source = .array(rows)
            var index = [UInt64: Int](minimumCapacity: rows.count)
            var refs = [RowRef]()
            refs.reserveCapacity(rows.count)
            for (position, row) in rows.enumerated() {
                index[row.id] = position
                refs.append(RowRef(index: position, id: row.id))
            }
            self.indexByID = index
            self.refs = refs
        }

        public init(_ backing: any StructuredListRowBacking) {
            self.source = .backing(backing)
            let count = backing.count
            var index = [UInt64: Int](minimumCapacity: count)
            var refs = [RowRef]()
            refs.reserveCapacity(count)
            for position in 0..<count {
                let id = backing.id(at: position)
                index[id] = position
                refs.append(RowRef(index: position, id: id))
            }
            self.indexByID = index
            self.refs = refs
        }

        public var startIndex: Int { 0 }
        public var endIndex: Int { refs.count }
        public var firstID: UInt64? { refs.first?.id }
        public var lastID: UInt64? { refs.last?.id }

        public subscript(position: Int) -> Wire.StructuredListRow {
            switch source {
            case .array(let rows):
                return rows[position]
            case .backing(let backing):
                return backing.row(at: position)
            }
        }

        public func contains(id: UInt64) -> Bool { indexByID[id] != nil }

        public func row(id: UInt64) -> Wire.StructuredListRow? {
            indexByID[id].map { self[$0] }
        }

        public func clampedAnchor(_ id: UInt64) -> UInt64? {
            guard !refs.isEmpty else { return nil }
            if indexByID[id] != nil { return id }
            var low = 0
            var high = refs.count
            while low < high {
                let middle = low + (high - low) / 2
                if refs[middle].id < id {
                    low = middle + 1
                } else {
                    high = middle
                }
            }
            return refs[Swift.min(low, refs.count - 1)].id
        }
    }

    public let surface: Wire.StructuredListSurface
    public private(set) var list: Wire.StructuredList
    public private(set) var filterOffer: UInt64?
    public private(set) var rows: Rows
    public var focusedKeyboardTarget: StructuredListKeyboardTarget?
    public private(set) var filterFocusRequestCount: Int = 0
    public private(set) var clearPendingQueryCount: Int = 0
    public var lastScrolledRowID: UInt64?
    package var lastScrolledControlID: String?
    @ObservationIgnored let viewport = ListDrawerViewport()

    public init(surface: Wire.StructuredListSurface) {
        self.surface = surface
        self.list = .hidden(surface: surface)
        self.rows = .empty
    }

    /// Shows the committed list with new rows (for previews and tests).
    public func update(_ next: Wire.StructuredList) {
        let nextRows = Rows(next.rows)
        if next != list { list = next }
        if nextRows != rows { rows = nextRows }
    }

    /// Shows the committed list, keeping `rows` untouched when `nextRows` is `nil` (metadata-only frame).
    public func update(_ next: Wire.StructuredList, rows nextRows: Rows?, filterOffer: UInt64? = nil) {
        if self.filterOffer != filterOffer { self.filterOffer = filterOffer }
        if next != list { list = next }
        if let nextRows { rows = nextRows }
    }

    /// Asks the mounted view to move keyboard focus into the inline filter text field.
    public func requestFilterFocus() {
        filterFocusRequestCount += 1
    }

    /// Asks the mounted view to drop any queued query draft after Escape/cancel.
    public func requestClearPendingQuery() {
        clearPendingQueryCount += 1
    }

    /// Clears resident rows when the frontend loses its committed base.
    public func hide() {
        viewport.reset()
        filterOffer = nil
        list = .hidden(surface: surface)
        rows = .empty
        focusedKeyboardTarget = nil
        lastScrolledRowID = nil
        lastScrolledControlID = nil
    }

    public func contains(id: UInt64) -> Bool { rows.contains(id: id) }
    public func row(id: UInt64) -> Wire.StructuredListRow? { rows.row(id: id) }
    public func clampedAnchor(_ id: UInt64) -> UInt64? { rows.clampedAnchor(id) }
}

/// Observable collection of multi-instance structured list surfaces (e.g., `extension_sidebar`).
@Observable
public final class StructuredListCollectionState {
    public let surface: Wire.StructuredListSurface
    private var statesByInstance: [UInt64: StructuredListState] = [:]
    public private(set) var orderedStates: [StructuredListState] = []

    public init(surface: Wire.StructuredListSurface) {
        self.surface = surface
    }

    /// Replaces the visible instances, reusing `StructuredListState` objects per `instanceID`.
    public func update(_ entries: [(list: Wire.StructuredList, rows: StructuredListState.Rows?)]) {
        var nextByID: [UInt64: StructuredListState] = [:]
        var nextOrder: [StructuredListState] = []
        nextOrder.reserveCapacity(entries.count)
        for entry in entries where entry.list.offer != 0 {
            let state = statesByInstance[entry.list.instanceID] ?? StructuredListState(surface: surface)
            if let rows = entry.rows {
                state.update(entry.list, rows: rows)
            } else {
                state.update(entry.list, rows: nil)
            }
            nextByID[entry.list.instanceID] = state
            nextOrder.append(state)
        }
        statesByInstance = nextByID
        orderedStates = nextOrder
    }

    /// Hides and clears every visible instance.
    public func hideAll() {
        for state in orderedStates {
            state.hide()
        }
        statesByInstance.removeAll()
        orderedStates.removeAll()
    }

    /// Returns the preferred active instance (focused first, then first visible).
    public var activeState: StructuredListState? {
        orderedStates.first(where: { $0.list.focused }) ?? orderedStates.first
    }
}
