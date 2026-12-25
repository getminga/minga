import CMingaMacosCore
import Foundation

// The list drawers of a chrome snapshot: structured list surfaces (`gui_structured_list`, 0xBB).
//
// `hasSame…(as:)` says whether this snapshot holds the very command `previous` holds, so no frame between them sent it again, and `hasSame…Rows(as:)` whether it holds the very rows, so the shell reads them again only when a frame changed them. `nil` for `previous` stands for the empty chrome before any frame.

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
            let actions = Self.readRowActions(snapshot: self, surfaceID: surfaceID, instanceID: instanceID, rowIndex: index)
            return MingaStructuredListRow(
                id: row.id, glyph: row.glyph, tone: row.tone, flags: row.flags,
                title: MingaText.string(row.title), subtitle: MingaText.string(row.subtitle),
                badge: MingaText.string(row.badge), meta: MingaText.string(row.meta),
                actions: actions
            )
        }
    }

    static func readRowActions(
        snapshot: MingaChromeSnapshot, surfaceID: UInt8, instanceID: UInt64, rowIndex: Int
    ) -> [MingaStructuredListControl] {
        let count = minga_chrome_snapshot_structured_list_row_action_count(snapshot.handle, surfaceID, instanceID, rowIndex)
        guard count > 0 else { return [] }
        return (0..<count).compactMap { actionIndex in
            var action = CMingaMacosCore.MingaStructuredListControl()
            guard minga_chrome_snapshot_structured_list_row_action(snapshot.handle, surfaceID, instanceID, rowIndex, actionIndex, &action) else { return nil }
            return MingaStructuredListControl(
                kind: action.kind,
                key: MingaText.string(action.key),
                label: MingaText.string(action.label),
                value: MingaText.string(action.value),
                actionID: MingaText.string(action.action_id),
                accessibilityLabel: MingaText.string(action.accessibility_label),
                tone: action.tone,
                flags: action.flags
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
        let actions = MingaChromeSnapshot.readRowActions(snapshot: snapshot, surfaceID: surfaceID, instanceID: 0, rowIndex: position)
        return MingaStructuredListRow(
            id: row.id, glyph: row.glyph, tone: row.tone, flags: row.flags,
            title: MingaText.display(row.title), subtitle: MingaText.display(row.subtitle),
            badge: MingaText.display(row.badge), meta: MingaText.display(row.meta),
            actions: actions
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
    public let actions: [MingaStructuredListControl]

    public init(
        id: UInt64, glyph: UInt8, tone: UInt8, flags: UInt8,
        title: String, subtitle: String, badge: String, meta: String,
        actions: [MingaStructuredListControl] = []
    ) {
        self.id = id
        self.glyph = glyph
        self.tone = tone
        self.flags = flags
        self.title = title
        self.subtitle = subtitle
        self.badge = badge
        self.meta = meta
        self.actions = actions
    }
}
