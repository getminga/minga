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

    /// The number of committed structured list instances for `surfaceID`.
    public func structuredListCount(for surfaceID: UInt8) -> Int {
        minga_chrome_snapshot_structured_list_count(handle, surfaceID)
    }

    /// Structured list instance `index` (ordered by ascending `instanceID`) for `surfaceID`, without its rows.
    public func structuredList(for surfaceID: UInt8, at index: Int) -> MingaStructuredList? {
        var raw = CMingaMacosCore.MingaStructuredList()
        guard minga_chrome_snapshot_structured_list_at(handle, surfaceID, index, &raw) else { return nil }
        return buildStructuredList(raw, surfaceID: surfaceID, instanceID: raw.instance_id)
    }

    /// The last structured list command that landed for `(surfaceID, instanceID)`, without its rows, or `nil` when none landed since the last keyframe.
    public func structuredList(for surfaceID: UInt8, instanceID: UInt64 = 0) -> MingaStructuredList? {
        var raw = CMingaMacosCore.MingaStructuredList()
        guard minga_chrome_snapshot_structured_list_instance(handle, surfaceID, instanceID, &raw) else { return nil }
        return buildStructuredList(raw, surfaceID: surfaceID, instanceID: instanceID)
    }

    private func buildStructuredList(
        _ raw: CMingaMacosCore.MingaStructuredList, surfaceID: UInt8, instanceID: UInt64
    ) -> MingaStructuredList {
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
        let empty = (instanceID == 0
            ? emptyList(
                { snapshot, out in minga_chrome_snapshot_structured_list_empty(snapshot, surfaceID, out) },
                action: { snapshot, index, out in minga_chrome_snapshot_structured_list_empty_action(snapshot, surfaceID, index, out) }
            )
            : nil) ?? MingaEmptyList(glyph: "", title: "", why: "", selected: 0, actions: [])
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
            rowCount: raw.row_count,
            filterOffer: raw.filter_offer == 0 ? nil : raw.filter_offer
        )
    }

    /// The rows of the held structured list offer for `(surfaceID, instanceID)`, read lazily from this snapshot.
    public func structuredListLazyRows(for surfaceID: UInt8, instanceID: UInt64 = 0) -> MingaStructuredListRows {
        var raw = CMingaMacosCore.MingaStructuredList()
        let count = minga_chrome_snapshot_structured_list_instance(handle, surfaceID, instanceID, &raw) ? raw.row_count : 0
        return MingaStructuredListRows(snapshot: self, surfaceID: surfaceID, instanceID: instanceID, count: count)
    }

    /// The rows of the held structured list offer for `(surfaceID, instanceID)`, in strictly ascending non-zero id order.
    public func structuredListRows(for surfaceID: UInt8, instanceID: UInt64 = 0) -> [MingaStructuredListRow] {
        var raw = CMingaMacosCore.MingaStructuredList()
        guard minga_chrome_snapshot_structured_list_instance(handle, surfaceID, instanceID, &raw) else { return [] }
        return (0..<raw.row_count).compactMap { index in
            Self.readStructuredListRow(handle: handle, surfaceID: surfaceID, instanceID: instanceID, index: index, display: false)
        }
    }

    fileprivate static func readStructuredListRow(
        handle: OpaquePointer?, surfaceID: UInt8, instanceID: UInt64, index: Int, display: Bool
    ) -> MingaStructuredListRow? {
        var row = CMingaMacosCore.MingaStructuredListRow()
        guard minga_chrome_snapshot_structured_list_instance_row(handle, surfaceID, instanceID, index, &row) else { return nil }
        func decode(_ bytes: CMingaMacosCore.MingaBytes) -> String {
            display ? MingaText.display(bytes) : MingaText.string(bytes)
        }
        let samples: [UInt16] = (0..<row.sample_count).compactMap { sampleIndex in
            var value: UInt16 = 0
            guard minga_chrome_snapshot_structured_list_instance_row_sample(handle, surfaceID, instanceID, index, sampleIndex, &value) else { return nil }
            return value
        }
        let actions: [MingaStructuredListControl] = (0..<row.action_count).compactMap { actionIndex in
            var control = CMingaMacosCore.MingaStructuredListControl()
            guard minga_chrome_snapshot_structured_list_instance_row_action(handle, surfaceID, instanceID, index, actionIndex, &control) else { return nil }
            return MingaStructuredListControl(
                kind: control.kind,
                key: decode(control.key),
                label: decode(control.label),
                value: decode(control.value),
                actionID: decode(control.action_id),
                accessibilityLabel: decode(control.accessibility_label),
                tone: control.tone,
                flags: control.flags
            )
        }
        return MingaStructuredListRow(
            id: row.id, parentID: row.parent_id, depth: row.depth,
            glyph: row.glyph, tone: row.tone, flags: row.flags,
            icon: decode(row.icon), title: decode(row.title), subtitle: decode(row.subtitle),
            badge: decode(row.badge), meta: decode(row.meta),
            samples: samples, actions: actions
        )
    }

    /// Whether this snapshot holds the very structured list command `previous` holds for `(surfaceID, instanceID)`.
    public func hasSameStructuredList(for surfaceID: UInt8, instanceID: UInt64 = 0, as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_structured_list_instance(handle, previous?.handle, surfaceID, instanceID)
    }

    /// Whether this snapshot holds the exact same set of structured list instances `previous` holds for `surfaceID`.
    public func hasSameStructuredLists(for surfaceID: UInt8, as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_structured_lists(handle, previous?.handle, surfaceID)
    }

    /// Whether this snapshot holds the very structured list rows `previous` holds for `(surfaceID, instanceID)`.
    public func hasSameStructuredListRows(for surfaceID: UInt8, instanceID: UInt64 = 0, as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_structured_list_instance_rows(handle, previous?.handle, surfaceID, instanceID)
    }

    /// Whether this snapshot derives from the same replacement `previous` holds for `(surfaceID, instanceID)`.
    public func hasSameStructuredListRowGeneration(for surfaceID: UInt8, instanceID: UInt64 = 0, as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_structured_list_instance_row_generation(handle, previous?.handle, surfaceID, instanceID)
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
    public let filterOffer: UInt64?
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
    public let instanceID: UInt64
    public let count: Int

    init(snapshot: MingaChromeSnapshot?, surfaceID: UInt8, instanceID: UInt64 = 0, count: Int) {
        self.snapshot = snapshot
        self.surfaceID = surfaceID
        self.instanceID = instanceID
        self.count = count
    }

    public static let empty = MingaStructuredListRows(snapshot: nil, surfaceID: 0, instanceID: 0, count: 0)

    public var startIndex: Int { 0 }
    public var endIndex: Int { count }

    public subscript(position: Int) -> MingaStructuredListRow {
        guard let snapshot,
              let row = MingaChromeSnapshot.readStructuredListRow(
                handle: snapshot.handle, surfaceID: surfaceID, instanceID: instanceID, index: position, display: true
              )
        else {
            preconditionFailure("structured list row \(position) is out of range")
        }
        return row
    }

    /// The id of row `position`, without reading its strings.
    public func id(at position: Int) -> UInt64 {
        var id: UInt64 = 0
        guard let snapshot, minga_chrome_snapshot_structured_list_instance_row_id(snapshot.handle, surfaceID, instanceID, position, &id) else {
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
    public let parentID: UInt64
    public let depth: UInt8
    public let glyph: UInt8
    public let tone: UInt8
    public let flags: UInt8
    public let icon: String
    public let title: String
    public let subtitle: String
    public let badge: String
    public let meta: String
    public let samples: [UInt16]
    public let actions: [MingaStructuredListControl]
}
