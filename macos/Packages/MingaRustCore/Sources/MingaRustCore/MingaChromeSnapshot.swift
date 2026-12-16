import CMingaMacosCore
import Foundation

/// The chrome one published frame left, as the shared Rust core committed it (`minga-frontend-core::Chrome`).
///
/// A snapshot never changes: later frames replace the session's chrome, not this one, so the shell can present an older committed frame, or preview from it, without mixing in a newer frame. It shares the core's `Arc` rather than copying, and frees it on `deinit`. Accessors that borrow bytes copy them out before returning.
public final class MingaChromeSnapshot: @unchecked Sendable {
    // The Rust value behind `handle` is immutable and `Sync`; nothing writes through it.
    fileprivate let handle: OpaquePointer

    init?(_ handle: OpaquePointer?) {
        guard let handle else { return nil }
        self.handle = handle
    }

    deinit {
        minga_chrome_snapshot_free(handle)
    }

    /// The committed keyboard owner, or `nil` when no frame since the last keyframe named one.
    public var focusOwner: MingaFocusOwner? {
        var raw = CMingaMacosCore.MingaFocusOwner()
        guard minga_chrome_snapshot_focus_owner(handle, &raw) else { return nil }
        return MingaFocusOwner(surface: raw.surface, responder: raw.responder, windowID: raw.window_id, generation: raw.generation)
    }

    /// Whether this snapshot holds the very focus owner `previous` holds, so no frame between them named the owner again (even unchanged). `nil` stands for the empty chrome before any frame.
    public func hasSameFocusOwner(as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_focus_owner(handle, previous?.handle)
    }

    /// The committed search state, or `nil` when no frame since the last keyframe sent one.
    public var searchState: MingaSearchState? {
        var raw = CMingaMacosCore.MingaSearchState()
        guard minga_chrome_snapshot_search_state(handle, &raw) else { return nil }
        let query = raw.query_len > 0 && raw.query_ptr != nil
            ? Data(bytes: raw.query_ptr, count: raw.query_len)
            : Data()
        return MingaSearchState(
            active: raw.active, matchCount: raw.match_count, currentIndex: raw.current_index,
            flags: raw.flags, query: query, sessionID: raw.session_id,
            acknowledgedEditSeq: raw.acknowledged_edit_seq, status: raw.status
        )
    }

    /// Whether this snapshot holds the very search state `previous` holds, so no frame between them sent it again (even unchanged). `nil` stands for the empty chrome before any frame.
    public func hasSameSearchState(as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_search_state(handle, previous?.handle)
    }

    /// `windowID`'s committed authorship, or `nil` when its gutter carries none.
    public func authorship(windowID: UInt16) -> MingaAuthorship? {
        guard let pointer = minga_chrome_snapshot_authorship(handle, windowID) else { return nil }
        return MingaAuthorship(snapshot: self, pointer: pointer)
    }
}

/// The committed `gui_search_state`. `query` holds the BEAM's bytes exactly as sent.
public struct MingaSearchState: Sendable, Equatable {
    public let active: Bool
    public let matchCount: UInt32
    public let currentIndex: UInt32
    public let flags: UInt8
    public let query: Data
    public let sessionID: UInt32
    public let acknowledgedEditSeq: UInt32
    public let status: UInt8

    public init(active: Bool, matchCount: UInt32, currentIndex: UInt32, flags: UInt8, query: Data, sessionID: UInt32, acknowledgedEditSeq: UInt32, status: UInt8) {
        self.active = active
        self.matchCount = matchCount
        self.currentIndex = currentIndex
        self.flags = flags
        self.query = query
        self.sessionID = sessionID
        self.acknowledgedEditSeq = acknowledgedEditSeq
        self.status = status
    }

    /// The query as text, with invalid UTF-8 replaced.
    public var queryText: String { String(decoding: query, as: UTF8.self) }
}

/// One window's committed authored regions, borrowed from the snapshot it keeps alive.
public struct MingaAuthorship: @unchecked Sendable {
    // Keeps the snapshot, and so the borrowed Rust value, alive.
    private let snapshot: MingaChromeSnapshot
    private let pointer: OpaquePointer

    fileprivate init(snapshot: MingaChromeSnapshot, pointer: OpaquePointer) {
        self.snapshot = snapshot
        self.pointer = pointer
    }

    /// The revision a later retain or patch names.
    public var revision: UInt64 { minga_authorship_revision(pointer) }

    /// Whether the set has no regions.
    public var isEmpty: Bool { minga_authorship_is_empty(pointer) }

    /// The strand on source `line`, not a visual row index. `pin` is true for the first source row a pane shows, where a region that started above keeps its head; `continuation` for a wrapped row's later part.
    public func mark(line: UInt32, pin: Bool, continuation: Bool) -> MingaAuthorshipStrand? {
        var raw = CMingaMacosCore.MingaAuthorshipStrand()
        guard minga_authorship_mark(pointer, line, pin, continuation, &raw) else { return nil }
        return MingaAuthorshipStrand(raw)
    }

    /// The label the BEAM sent for authored `unit`, or `nil` for unit 0 or an unlabelled unit.
    public func unitLabel(for unit: UInt64) -> String? {
        var bytes: UnsafePointer<UInt8>?
        var count = 0
        guard minga_authorship_unit_label(pointer, unit, &bytes, &count), let bytes else { return nil }
        return String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self)
    }
}
