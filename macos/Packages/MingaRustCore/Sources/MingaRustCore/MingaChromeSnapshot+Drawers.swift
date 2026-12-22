import CMingaMacosCore
import Foundation

// The list drawers of a chrome snapshot: diagnostics (0xB3), output (0xB4), quickfix (0xB5) and install output (0xBA).
//
// The core already applied each drawer's rules: a diagnostics or quickfix command always lands, keeping the held rows only for a metadata update of the same offer (so offer 0 hides the drawer and a new offer opens it), and an output delta prunes and appends against the same offer, stream and filter or hides the drawer. Each drawer splits its metadata (`diagnosticsDrawer`, `quickfixDrawer`, `outputDrawer`) from its rows. `hasSame…(as:)` says whether this snapshot holds the very command `previous` holds, so no frame between them sent it again, and `hasSame…Rows(as:)` whether it holds the very rows, so the shell reads them again only when a frame changed them. Diagnostics and quickfix rows are copied out; output rows and install output lines are read in place through `MingaOutputDrawerRows` and `MingaInstallOutputLines`, which keep the snapshot alive. The install output drawer is held while it is shown: offer 0 holds nothing, a replacement installs its lines, and an append for the shown run drops the lines below `first_retained_id` and adds its own. `nil` for `previous` stands for the empty chrome before any frame.

extension MingaChromeSnapshot {
    private func hints(
        _ count: Int, _ read: (OpaquePointer?, Int, UnsafeMutablePointer<CMingaMacosCore.MingaTasksDrawerHint>) -> Bool
    ) -> [MingaTasksDrawerHint] {
        (0..<count).compactMap { index in
            var hint = CMingaMacosCore.MingaTasksDrawerHint()
            guard read(handle, index, &hint) else { return nil }
            return MingaTasksDrawerHint(key: MingaText.string(hint.key), label: MingaText.string(hint.label))
        }
    }

    // MARK: Diagnostics

    /// The last diagnostics drawer command that landed, without its rows, or `nil` when no frame since the last keyframe sent one. Offer 0 is the hidden drawer.
    public var diagnosticsDrawer: MingaDiagnosticsDrawer? {
        var raw = CMingaMacosCore.MingaDiagnosticsDrawer()
        guard minga_chrome_snapshot_diagnostics_drawer(handle, &raw) else { return nil }
        return MingaDiagnosticsDrawer(
            offer: raw.offer, focused: raw.focused, selectedID: raw.selected_id, title: MingaText.string(raw.title),
            hints: hints(raw.hint_count, minga_chrome_snapshot_diagnostics_drawer_hint),
            empty: emptyList(minga_chrome_snapshot_diagnostics_drawer_empty, action: minga_chrome_snapshot_diagnostics_drawer_empty_action)
                ?? MingaEmptyList(glyph: "", title: "", why: "", selected: 0, actions: []),
            rowCount: raw.row_count
        )
    }

    /// The rows of the held diagnostics offer, in document order.
    public var diagnosticsDrawerRows: [MingaDiagnosticsDrawerRow] {
        var raw = CMingaMacosCore.MingaDiagnosticsDrawer()
        guard minga_chrome_snapshot_diagnostics_drawer(handle, &raw) else { return [] }
        return (0..<raw.row_count).compactMap { index in
            var row = CMingaMacosCore.MingaDiagnosticsDrawerRow()
            guard minga_chrome_snapshot_diagnostics_drawer_row(handle, index, &row) else { return nil }
            return MingaDiagnosticsDrawerRow(
                id: row.id, severity: row.severity, message: MingaText.string(row.message),
                location: MingaText.string(row.location), producer: MingaText.string(row.producer)
            )
        }
    }

    /// Whether this snapshot holds the diagnostics drawer of the very command `previous` holds.
    public func hasSameDiagnosticsDrawer(as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_diagnostics_drawer(handle, previous?.handle)
    }

    /// Whether this snapshot holds the very diagnostics rows `previous` holds: a metadata update since keeps them.
    public func hasSameDiagnosticsDrawerRows(as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_diagnostics_drawer_rows(handle, previous?.handle)
    }

    // MARK: Quickfix

    /// The last quickfix drawer command that landed, without its rows, or `nil` when no frame since the last keyframe sent one. Offer 0 is the hidden drawer.
    public var quickfixDrawer: MingaQuickfixDrawer? {
        var raw = CMingaMacosCore.MingaQuickfixDrawer()
        guard minga_chrome_snapshot_quickfix_drawer(handle, &raw) else { return nil }
        return MingaQuickfixDrawer(
            offer: raw.offer, focused: raw.focused, selectedID: raw.selected_id, currentID: raw.current_id,
            title: MingaText.string(raw.title), hints: hints(raw.hint_count, minga_chrome_snapshot_quickfix_drawer_hint),
            rowCount: raw.row_count
        )
    }

    /// The rows of the held quickfix list, in order; a row's id is its index plus one.
    public var quickfixDrawerRows: [MingaQuickfixDrawerRow] {
        var raw = CMingaMacosCore.MingaQuickfixDrawer()
        guard minga_chrome_snapshot_quickfix_drawer(handle, &raw) else { return [] }
        return (0..<raw.row_count).compactMap { index in
            var row = CMingaMacosCore.MingaQuickfixDrawerRow()
            guard minga_chrome_snapshot_quickfix_drawer_row(handle, index, &row) else { return nil }
            return MingaQuickfixDrawerRow(location: MingaText.string(row.location), text: MingaText.string(row.text))
        }
    }

    /// Whether this snapshot holds the quickfix drawer of the very command `previous` holds.
    public func hasSameQuickfixDrawer(as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_quickfix_drawer(handle, previous?.handle)
    }

    /// Whether this snapshot holds the very quickfix rows `previous` holds: a metadata update since keeps them.
    public func hasSameQuickfixDrawerRows(as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_quickfix_drawer_rows(handle, previous?.handle)
    }

    // MARK: Output

    /// The visible output drawer's presentation, or `nil` while it is hidden.
    public var outputDrawer: MingaOutputDrawer? {
        var raw = CMingaMacosCore.MingaOutputDrawer()
        guard minga_chrome_snapshot_output_drawer(handle, &raw) else { return nil }
        return MingaOutputDrawer(
            offer: raw.offer, streamInstance: raw.stream_instance, focused: raw.focused != 0,
            title: MingaText.string(raw.title), levelMask: raw.level_mask, subsystemMask: raw.subsystem_mask,
            query: MingaText.string(raw.query), selectedID: raw.selected_id, follow: raw.follow != 0,
            heightPercent: raw.height_percent, firstRetainedID: raw.first_retained_id,
            anchorID: raw.anchor_id, resumeGeneration: raw.resume_generation, scrollSequence: raw.scroll_sequence,
            levelLabel: MingaText.string(raw.level_label), subsystemLabel: MingaText.string(raw.subsystem_label),
            filtersChanged: raw.filters_changed != 0
        )
    }

    /// The visible output drawer's rows, read in place from this snapshot; empty while the drawer is hidden.
    public var outputDrawerRows: MingaOutputDrawerRows {
        var raw = CMingaMacosCore.MingaOutputDrawer()
        let count = minga_chrome_snapshot_output_drawer(handle, &raw) ? raw.row_count : 0
        return MingaOutputDrawerRows(snapshot: self, count: count)
    }

    /// Whether this snapshot holds the output drawer of the very command `previous` holds.
    public func hasSameOutputDrawer(as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_output_drawer(handle, previous?.handle)
    }

    /// Whether this snapshot holds the very output rows `previous` holds: no frame between them replaced, pruned or appended a row.
    public func hasSameOutputDrawerRows(as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_output_drawer_rows(handle, previous?.handle)
    }
}

extension MingaChromeSnapshot {
    // MARK: Install output

    /// The visible install output drawer, without its lines, or `nil` while it is hidden.
    public var installOutputDrawer: MingaInstallOutputDrawer? {
        var raw = CMingaMacosCore.MingaInstallOutputDrawer()
        guard minga_chrome_snapshot_install_output_drawer(handle, &raw) else { return nil }
        let hints: [MingaInstallOutputHint] = (0..<raw.hint_count).compactMap { index in
            var hint = CMingaMacosCore.MingaInstallOutputHint()
            guard minga_chrome_snapshot_install_output_drawer_hint(handle, index, &hint) else { return nil }
            return MingaInstallOutputHint(action: hint.action, key: MingaText.string(hint.key), label: MingaText.string(hint.label))
        }
        return MingaInstallOutputDrawer(
            offer: raw.offer, focused: raw.focused != 0, name: MingaText.string(raw.name), stage: raw.stage,
            stageLabel: MingaText.string(raw.stage_label), caption: MingaText.string(raw.caption), hints: hints,
            follow: raw.follow != 0, selectedID: raw.selected_id, markedID: raw.marked_id, firstRetainedID: raw.first_retained_id
        )
    }

    /// The visible install output drawer's lines, read in place from this snapshot; empty while the drawer is hidden.
    public var installOutputDrawerLines: MingaInstallOutputLines {
        var raw = CMingaMacosCore.MingaInstallOutputDrawer()
        let count = minga_chrome_snapshot_install_output_drawer(handle, &raw) ? raw.line_count : 0
        return MingaInstallOutputLines(snapshot: self, count: count)
    }

    /// Whether this snapshot holds the install output drawer of the very command `previous` holds.
    public func hasSameInstallOutputDrawer(as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_install_output_drawer(handle, previous?.handle)
    }

    /// Whether this snapshot holds the very install output lines `previous` holds: no frame between them replaced, pruned or appended a line.
    public func hasSameInstallOutputDrawerLines(as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_install_output_drawer_lines(handle, previous?.handle)
    }
}

/// The last diagnostics drawer command that landed, without its rows. `focused` is the wire byte; `empty` is empty when its title is.
public struct MingaDiagnosticsDrawer: Sendable, Equatable {
    public let offer: UInt64
    public let focused: UInt8
    public let selectedID: UInt64
    public let title: String
    public let hints: [MingaTasksDrawerHint]
    public let empty: MingaEmptyList
    public let rowCount: Int
}

/// One diagnostic. `severity` is 1 error to 4 hint.
public struct MingaDiagnosticsDrawerRow: Sendable, Equatable {
    public let id: UInt64
    public let severity: UInt8
    public let message: String
    public let location: String
    public let producer: String
}

/// The last quickfix drawer command that landed, without its rows. `focused` is the wire byte.
public struct MingaQuickfixDrawer: Sendable, Equatable {
    public let offer: UInt64
    public let focused: UInt8
    public let selectedID: UInt32
    public let currentID: UInt32
    public let title: String
    public let hints: [MingaTasksDrawerHint]
    public let rowCount: Int
}

/// One quickfix entry.
public struct MingaQuickfixDrawerRow: Sendable, Equatable {
    public let location: String
    public let text: String
}

/// The visible output drawer's presentation.
public struct MingaOutputDrawer: Sendable, Equatable {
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
    public let firstRetainedID: UInt32
    public let anchorID: UInt32
    public let resumeGeneration: UInt32
    public let scrollSequence: UInt32
    public let levelLabel: String
    public let subsystemLabel: String
    public let filtersChanged: Bool
}

/// One output message. `level` is 0 debug to 3 error; `subsystem` is the wire byte.
public struct MingaOutputDrawerRow: Sendable, Equatable, Identifiable {
    public let id: UInt32
    public let level: UInt8
    public let subsystem: UInt8
    public let tsSecs: UInt32
    public let hasSource: Bool
    public let text: String
}

/// The output drawer's rows as one snapshot holds them, in ascending id order. Each row is read from the core when it is accessed, so a frame that appends a message does not copy the drawer's history into Swift; `id(at:)` reads only the id. The collection keeps its snapshot alive.
public struct MingaOutputDrawerRows: RandomAccessCollection, Sendable {
    public let snapshot: MingaChromeSnapshot?
    public let count: Int

    init(snapshot: MingaChromeSnapshot?, count: Int) {
        self.snapshot = snapshot
        self.count = count
    }

    /// No rows.
    public static let empty = MingaOutputDrawerRows(snapshot: nil, count: 0)

    public var startIndex: Int { 0 }
    public var endIndex: Int { count }

    public subscript(position: Int) -> MingaOutputDrawerRow {
        var row = CMingaMacosCore.MingaOutputDrawerRow()
        guard let snapshot, minga_chrome_snapshot_output_drawer_row(snapshot.handle, position, &row) else {
            preconditionFailure("output drawer row \(position) is out of range")
        }
        return MingaOutputDrawerRow(
            id: row.id, level: row.level, subsystem: row.subsystem, tsSecs: row.ts_secs,
            hasSource: row.has_source != 0, text: MingaText.string(row.text)
        )
    }

    /// The id of row `position`, without reading its text.
    public func id(at position: Int) -> UInt32 {
        var row = CMingaMacosCore.MingaOutputDrawerRow()
        guard let snapshot, minga_chrome_snapshot_output_drawer_row(snapshot.handle, position, &row) else {
            preconditionFailure("output drawer row \(position) is out of range")
        }
        return row.id
    }
}

/// The visible install output drawer: one extension's install run, without its lines. `stage` is the `install_stage` byte.
public struct MingaInstallOutputDrawer: Sendable, Equatable {
    public let offer: UInt64
    public let focused: Bool
    public let name: String
    public let stage: UInt8
    public let stageLabel: String
    public let caption: String
    public let hints: [MingaInstallOutputHint]
    public let follow: Bool
    public let selectedID: UInt32
    public let markedID: UInt32
    public let firstRetainedID: UInt32
}

/// One install output footer hint. `action` is the `install_output_action` byte a click sends: 0 close, 1 retry.
public struct MingaInstallOutputHint: Sendable, Equatable {
    public let action: UInt8
    public let key: String
    public let label: String
}

/// One installer output line. Its text is the installer's bytes with each invalid UTF-8 sequence shown as U+FFFD (docs/GUI_PROTOCOL.md 0xBA).
public struct MingaInstallOutputLine: Sendable, Equatable, Identifiable {
    public let id: UInt32
    public let text: String
}

/// The install output drawer's lines as one snapshot holds them, in ascending id order. Each line is read from the core when it is accessed, so a frame that appends a line does not copy the run's output into Swift; `id(at:)` reads only the id. The collection keeps its snapshot alive.
public struct MingaInstallOutputLines: RandomAccessCollection, Sendable {
    public let snapshot: MingaChromeSnapshot?
    public let count: Int

    init(snapshot: MingaChromeSnapshot?, count: Int) {
        self.snapshot = snapshot
        self.count = count
    }

    /// No lines.
    public static let empty = MingaInstallOutputLines(snapshot: nil, count: 0)

    public var startIndex: Int { 0 }
    public var endIndex: Int { count }

    public subscript(position: Int) -> MingaInstallOutputLine {
        let line = raw(at: position)
        return MingaInstallOutputLine(id: line.id, text: MingaText.display(line.text))
    }

    /// The id of line `position`, without reading its text.
    public func id(at position: Int) -> UInt32 { raw(at: position).id }

    private func raw(at position: Int) -> CMingaMacosCore.MingaInstallOutputLine {
        var line = CMingaMacosCore.MingaInstallOutputLine()
        guard let snapshot, minga_chrome_snapshot_install_output_drawer_line(snapshot.handle, position, &line) else {
            preconditionFailure("install output line \(position) is out of range")
        }
        return line
    }
}
