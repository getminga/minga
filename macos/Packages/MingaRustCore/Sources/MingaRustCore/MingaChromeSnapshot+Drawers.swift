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

    // MARK: StructuredList

    /// The last structured list command that landed for `(surfaceID, instanceID)`, without its rows, or `nil` when none landed since the last keyframe.
    public func structuredList(for surfaceID: UInt8, instanceID: UInt64 = 0) -> MingaStructuredList? {
        var raw = CMingaMacosCore.MingaStructuredList()
        guard minga_chrome_snapshot_structured_list_instance(handle, surfaceID, instanceID, &raw) else { return nil }
        let hints = (0..<raw.hint_count).compactMap { index -> MingaStructuredListHint? in
            var hint = CMingaMacosCore.MingaStructuredListHint()
            guard minga_chrome_snapshot_structured_list_instance_hint(handle, surfaceID, instanceID, index, &hint) else { return nil }
            return MingaStructuredListHint(
                key: MingaText.string(hint.key),
                label: MingaText.string(hint.label),
                actionID: MingaText.string(hint.action_id),
                accessibilityLabel: MingaText.string(hint.accessibility_label)
            )
        }
        let controls = (0..<raw.control_count).compactMap { index -> MingaStructuredListControl? in
            var control = CMingaMacosCore.MingaStructuredListControl()
            guard minga_chrome_snapshot_structured_list_instance_control(handle, surfaceID, instanceID, index, &control) else { return nil }
            return MingaStructuredListControl(
                kind: control.kind,
                key: MingaText.string(control.key),
                label: MingaText.string(control.label),
                value: MingaText.string(control.value),
                actionID: MingaText.string(control.action_id),
                accessibilityLabel: MingaText.string(control.accessibility_label),
                tone: control.tone,
                flags: control.flags
            )
        }
        var bannerRaw = CMingaMacosCore.MingaStructuredListBanner()
        let banner: MingaStructuredListBanner? = raw.has_banner != 0
            && minga_chrome_snapshot_structured_list_instance_banner(handle, surfaceID, instanceID, &bannerRaw)
            ? MingaStructuredListBanner(
                id: bannerRaw.id,
                tone: bannerRaw.tone,
                message: MingaText.string(bannerRaw.message),
                actionID: MingaText.string(bannerRaw.action_id),
                actionLabel: MingaText.string(bannerRaw.action_label)
            )
            : nil
        let empty = emptyList(
            { snapshot, out in minga_chrome_snapshot_structured_list_empty(snapshot, surfaceID, out) },
            action: { snapshot, index, out in minga_chrome_snapshot_structured_list_empty_action(snapshot, surfaceID, index, out) }
        ) ?? MingaEmptyList(glyph: "", title: "", why: "", selected: 0, actions: [])
        return MingaStructuredList(
            surfaceID: raw.surface_id, instanceID: raw.instance_id, placement: raw.placement,
            offer: raw.offer, focused: raw.focused, flags: raw.flags, status: raw.status,
            statusLabel: MingaText.string(raw.status_label), heightPercent: raw.height_percent,
            selectedID: raw.selected_id, currentID: raw.current_id, markedID: raw.marked_id,
            anchorID: raw.anchor_id, resumeGeneration: raw.resume_generation,
            scrollSequence: raw.scroll_sequence, title: MingaText.string(raw.title),
            subtitle: MingaText.string(raw.subtitle),
            footerCaption: MingaText.string(raw.footer_caption), hints: hints, controls: controls,
            banner: banner, empty: empty, firstRetainedID: raw.first_retained_id,
            rowCount: raw.row_count
        )
    }

    /// The rows of the held structured list offer for `surfaceID`, read lazily from this snapshot.
    public func structuredListLazyRows(for surfaceID: UInt8) -> MingaStructuredListRows {
        var raw = CMingaMacosCore.MingaStructuredList()
        let count = minga_chrome_snapshot_structured_list(handle, surfaceID, &raw) ? raw.row_count : 0
        return MingaStructuredListRows(snapshot: self, surfaceID: surfaceID, count: count)
    }

    /// The rows of the held structured list offer for `(surfaceID, instanceID)`, in strictly ascending non-zero id order.
    public func structuredListRows(for surfaceID: UInt8, instanceID: UInt64 = 0) -> [MingaStructuredListRow] {
        var raw = CMingaMacosCore.MingaStructuredList()
        guard minga_chrome_snapshot_structured_list_instance(handle, surfaceID, instanceID, &raw) else { return [] }
        return (0..<raw.row_count).compactMap { index in
            var row = CMingaMacosCore.MingaStructuredListRow()
            guard minga_chrome_snapshot_structured_list_instance_row(handle, surfaceID, instanceID, index, &row) else { return nil }
            return MingaStructuredListRow(
                id: row.id, glyph: row.glyph, tone: row.tone, flags: row.flags,
                title: MingaText.string(row.title), subtitle: MingaText.string(row.subtitle),
                badge: MingaText.string(row.badge), meta: MingaText.string(row.meta)
            )
        }
    }

    /// Whether this snapshot holds the very structured list command `previous` holds for `surfaceID`.
    public func hasSameStructuredList(for surfaceID: UInt8, as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_structured_list(handle, previous?.handle, surfaceID)
    }

    /// Whether this snapshot holds the very structured list rows `previous` holds for `surfaceID`.
    public func hasSameStructuredListRows(for surfaceID: UInt8, as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_structured_list_rows(handle, previous?.handle, surfaceID)
    }

    /// Whether this snapshot derives from the same replacement `previous` holds for `surfaceID`.
    public func hasSameStructuredListRowGeneration(for surfaceID: UInt8, as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_structured_list_row_generation(handle, previous?.handle, surfaceID)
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

/// The last structured list command that landed for one surface, without its rows.
public struct MingaStructuredList: Sendable, Equatable {
    public let surfaceID: UInt8
    public let instanceID: UInt64
    public let placement: UInt8
    public let offer: UInt64
    public let focused: UInt8
    public let flags: UInt8
    public let status: UInt8
    public let statusLabel: String
    public let heightPercent: UInt8
    public let selectedID: UInt64
    public let currentID: UInt64
    public let markedID: UInt64
    public let anchorID: UInt64
    public let resumeGeneration: UInt32
    public let scrollSequence: UInt32
    public let title: String
    public let subtitle: String
    public let footerCaption: String
    public let hints: [MingaStructuredListHint]
    public let controls: [MingaStructuredListControl]
    public let banner: MingaStructuredListBanner?
    public let empty: MingaEmptyList
    public let firstRetainedID: UInt64
    public let rowCount: Int
}

/// One interactive control on a structured list surface.
public struct MingaStructuredListControl: Sendable, Equatable {
    public let kind: UInt8
    public let key: String
    public let label: String
    public let value: String
    public let actionID: String
    public let accessibilityLabel: String
    public let tone: UInt8
    public let flags: UInt8
}

/// Optional inline banner above a structured list surface.
public struct MingaStructuredListBanner: Sendable, Equatable {
    public let id: UInt64
    public let tone: UInt8
    public let message: String
    public let actionID: String
    public let actionLabel: String
}

/// One structured list surface's rows as one snapshot holds them, read in place on demand so large append-only drawers avoid copying unchanged rows into Swift.
public struct MingaStructuredListRows: RandomAccessCollection, Sendable {
    public let snapshot: MingaChromeSnapshot?
    public let surfaceID: UInt8
    public let count: Int

    init(snapshot: MingaChromeSnapshot?, surfaceID: UInt8, count: Int) {
        self.snapshot = snapshot
        self.surfaceID = surfaceID
        self.count = count
    }

    public static let empty = MingaStructuredListRows(snapshot: nil, surfaceID: 0, count: 0)

    public var startIndex: Int { 0 }
    public var endIndex: Int { count }

    public subscript(position: Int) -> MingaStructuredListRow {
        var row = CMingaMacosCore.MingaStructuredListRow()
        guard let snapshot, minga_chrome_snapshot_structured_list_row(snapshot.handle, surfaceID, position, &row) else {
            preconditionFailure("structured list row \(position) is out of range")
        }
        return MingaStructuredListRow(
            id: row.id, glyph: row.glyph, tone: row.tone, flags: row.flags,
            title: MingaText.display(row.title), subtitle: MingaText.display(row.subtitle),
            badge: MingaText.display(row.badge), meta: MingaText.display(row.meta)
        )
    }

    /// The id of row `position`, without reading its strings.
    public func id(at position: Int) -> UInt64 {
        var id: UInt64 = 0
        guard let snapshot, minga_chrome_snapshot_structured_list_row_id(snapshot.handle, surfaceID, position, &id) else {
            preconditionFailure("structured list row \(position) is out of range")
        }
        return id
    }
}

/// One header hint on a structured list surface.
public struct MingaStructuredListHint: Sendable, Equatable {
    public let key: String
    public let label: String
    public let actionID: String
    public let accessibilityLabel: String
}

/// One row of a structured list surface, ordered by strictly ascending non-zero id.
public struct MingaStructuredListRow: Sendable, Equatable {
    public let id: UInt64
    public let glyph: UInt8
    public let tone: UInt8
    public let flags: UInt8
    public let title: String
    public let subtitle: String
    public let badge: String
    public let meta: String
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
