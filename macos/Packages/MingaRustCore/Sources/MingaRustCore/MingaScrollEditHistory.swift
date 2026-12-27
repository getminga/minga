import CMingaMacosCore

/// Owns the Rust histories for one dispatcher's panes. Recording borrows a
/// committed snapshot for the call; the history retains only splice metadata.
public struct MingaScrollEditHistory: ~Copyable {
    private let handle: OpaquePointer

    /// Creates an empty per-pane history.
    public init() {
        guard let created = minga_scroll_edit_history_new() else {
            preconditionFailure("minga_scroll_edit_history_new returned NULL")
        }
        handle = created
    }

    deinit {
        minga_scroll_edit_history_free(handle)
    }

    /// Discards a pane's history when it resets or closes.
    public mutating func reset(windowID: UInt16) {
        minga_scroll_edit_history_reset(handle, windowID)
    }

    /// Records the pane's transition from `fromBufferSequence` to its sequence in `snapshot`.
    public mutating func record(snapshot: MingaEditorSnapshot, windowID: UInt16, fromBufferSequence: UInt64) {
        withExtendedLifetime(snapshot) {
            minga_scroll_edit_history_record(handle, snapshot.handle, windowID, fromBufferSequence)
        }
    }

    /// Rebases a pending line, or clamps the original line if the edit chain is unknown.
    public borrowing func rebase(
        _ line: UInt32,
        windowID: UInt16,
        fromBufferSequence: UInt64,
        toBufferSequence: UInt64,
        maxFallbackLine: UInt32
    ) -> UInt32 {
        minga_scroll_edit_history_rebase(handle, windowID, line, fromBufferSequence, toBufferSequence, maxFallbackLine)
    }
}
