import CMingaMacosCore
import Foundation

// The keyboard overlays of a chrome snapshot: which-key, the minibuffer, the act menu, and the picker with its selection and preview.
//
// Each accessor copies one surface out of the snapshot into Swift values, reading its rows through the core's indexed child accessors. Each `hasSame…(as:)` says whether this snapshot holds the very command `previous` holds, so no frame between them sent it again (even unchanged); the shell applies a surface only when it does not. `nil` stands for the empty chrome before any frame.

extension MingaChromeSnapshot {
    /// The open which-key panel, or `nil` while it is hidden. The BEAM sends it as `gui_which_key_panel` and `gui_which_key`; the panel, which carries each entry's icon, wins.
    public var whichKey: MingaWhichKeyPanel? {
        var raw = CMingaMacosCore.MingaWhichKey()
        guard minga_chrome_snapshot_which_key(handle, &raw) else { return nil }
        let crumbs = (0..<raw.crumb_count).compactMap { index -> MingaWhichKeyCrumb? in
            var crumb = CMingaMacosCore.MingaWhichKeyCrumb()
            guard minga_chrome_snapshot_which_key_crumb(handle, index, &crumb) else { return nil }
            return MingaWhichKeyCrumb(key: MingaText.string(crumb.key), label: MingaText.string(crumb.label), path: MingaText.string(crumb.path))
        }
        let hints = (0..<raw.hint_count).compactMap { index -> MingaWhichKeyHint? in
            var hint = CMingaMacosCore.MingaWhichKeyHint()
            guard minga_chrome_snapshot_which_key_hint(handle, index, &hint) else { return nil }
            return MingaWhichKeyHint(key: MingaText.string(hint.key), label: MingaText.string(hint.label))
        }
        let entries = (0..<raw.entry_count).compactMap { index -> MingaWhichKeyEntry? in
            var entry = CMingaMacosCore.MingaWhichKeyEntry()
            guard minga_chrome_snapshot_which_key_entry(handle, index, &entry) else { return nil }
            return MingaWhichKeyEntry(
                kind: entry.kind, key: MingaText.string(entry.key), codepoint: entry.codepoint, modifiers: entry.modifiers,
                label: MingaText.string(entry.label), section: MingaText.string(entry.section), count: MingaText.string(entry.count),
                countTone: entry.count_tone, platformKey: MingaText.string(entry.platform_key), icon: MingaText.string(entry.icon)
            )
        }
        return MingaWhichKeyPanel(
            path: MingaText.string(raw.path), crumbs: crumbs, count: MingaText.string(raw.count),
            countTone: raw.count_tone, hints: hints, entries: entries
        )
    }

    /// Whether this snapshot holds the very which-key commands `previous` holds.
    public func hasSameWhichKey(as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_which_key(handle, previous?.handle)
    }

    /// The open minibuffer, or `nil` while it is hidden.
    public var minibuffer: MingaMinibuffer? {
        var raw = CMingaMacosCore.MingaMinibuffer()
        guard minga_chrome_snapshot_minibuffer(handle, &raw) else { return nil }
        let candidates = (0..<raw.candidate_count).compactMap { index -> MingaMinibufferCandidate? in
            var candidate = CMingaMacosCore.MingaMinibufferCandidate()
            guard minga_chrome_snapshot_minibuffer_candidate(handle, index, &candidate) else { return nil }
            return MingaMinibufferCandidate(
                id: MingaText.string(candidate.id), matchScore: candidate.match_score,
                label: MingaText.string(candidate.label), description: MingaText.string(candidate.description),
                annotation: MingaText.string(candidate.annotation),
                matchPositions: MingaText.positions(candidate.match_positions, candidate.match_position_count)
            )
        }
        return MingaMinibuffer(
            mode: raw.mode, cursorPos: raw.cursor_pos, prompt: MingaText.string(raw.prompt),
            input: MingaText.string(raw.input), context: MingaText.string(raw.context),
            selectedIndex: raw.selected_index, totalCandidates: raw.total_candidates,
            candidates: candidates, generation: raw.generation
        )
    }

    /// Whether this snapshot holds the very minibuffer command `previous` holds.
    public func hasSameMinibuffer(as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_minibuffer(handle, previous?.handle)
    }

    /// The open act menu, or `nil` while it is hidden.
    public var actMenu: MingaActMenu? {
        var raw = CMingaMacosCore.MingaActMenu()
        guard minga_chrome_snapshot_act_menu(handle, &raw) else { return nil }
        func rows(lead: Bool, count: Int) -> [MingaActMenuRow] {
            (0..<count).compactMap { index in
                var row = CMingaMacosCore.MingaActMenuRow()
                guard minga_chrome_snapshot_act_menu_row(handle, lead, index, &row) else { return nil }
                return MingaActMenuRow(
                    id: row.id, key: MingaText.string(row.key), label: MingaText.string(row.label),
                    hint: MingaText.string(row.hint), detail: MingaText.string(row.detail),
                    section: MingaText.string(row.section), destructive: row.destructive
                )
            }
        }
        return MingaActMenu(
            offerID: raw.offer_id, role: raw.role, boundKeys: raw.bound_keys,
            anchorRow: raw.anchor_row, anchorColumn: raw.anchor_column, selected: raw.selected,
            title: MingaText.string(raw.title), query: MingaText.string(raw.query),
            lead: rows(lead: true, count: raw.lead_count), rows: rows(lead: false, count: raw.row_count)
        )
    }

    /// Whether this snapshot holds the very act menu command `previous` holds.
    public func hasSameActMenu(as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_act_menu(handle, previous?.handle)
    }

    /// The open picker, or `nil` while it is closed. Its selection includes any `gui_picker_selection` merged since its command.
    public var picker: MingaPicker? {
        var raw = CMingaMacosCore.MingaPicker()
        guard minga_chrome_snapshot_picker(handle, &raw) else { return nil }
        let items = (0..<raw.item_count).compactMap { index -> MingaPickerItem? in
            var item = CMingaMacosCore.MingaPickerItem()
            guard minga_chrome_snapshot_picker_item(handle, index, &item) else { return nil }
            return MingaPickerItem(
                iconColor: item.icon_color, flags: item.flags, label: MingaText.string(item.label),
                description: MingaText.string(item.description), annotation: MingaText.string(item.annotation),
                matchPositions: MingaText.positions(item.match_positions, item.match_position_count),
                activationID: item.activation_id, status: MingaText.string(item.status), statusTone: item.status_tone,
                group: MingaText.string(item.group), subgroup: MingaText.string(item.subgroup)
            )
        }
        let itemColumns = (0..<raw.item_column_count).compactMap { index -> MingaPickerItemColumns? in
            var cols = CMingaMacosCore.MingaPickerItemColumns()
            guard minga_chrome_snapshot_picker_item_columns(handle, index, &cols) else { return nil }
            return MingaPickerItemColumns(
                itemIndex: cols.item_index,
                primary: MingaText.string(cols.primary),
                secondary: MingaText.string(cols.secondary),
                tertiary: MingaText.string(cols.tertiary)
            )
        }
        let groupNotices = (0..<raw.group_notice_count).compactMap { index -> MingaPickerGroupNotice? in
            var notice = CMingaMacosCore.MingaPickerGroupNotice()
            guard minga_chrome_snapshot_picker_group_notice(handle, index, &notice) else { return nil }
            return MingaPickerGroupNotice(
                group: MingaText.string(notice.group),
                status: MingaText.string(notice.status),
                statusTone: notice.status_tone,
                message: MingaText.string(notice.message)
            )
        }
        let keys = (0..<raw.key_count).compactMap { index -> MingaPickerKey? in
            var key = CMingaMacosCore.MingaPickerKey()
            guard minga_chrome_snapshot_picker_key(handle, index, &key) else { return nil }
            return MingaPickerKey(codepoint: key.codepoint, modifiers: key.modifiers, preview: key.preview)
        }
        let hints = (0..<raw.hint_count).compactMap { index -> MingaKeyHint? in
            var hint = CMingaMacosCore.MingaKeyHint()
            guard minga_chrome_snapshot_picker_hint(handle, index, &hint) else { return nil }
            return MingaKeyHint(keys: MingaText.string(hint.keys), word: MingaText.string(hint.word))
        }
        var empty: MingaEmptyList?
        var rawEmpty = CMingaMacosCore.MingaEmptyList()
        if raw.has_empty, minga_chrome_snapshot_picker_empty(handle, &rawEmpty) {
            let actions = (0..<rawEmpty.action_count).compactMap { index -> MingaEmptyListAction? in
                var action = CMingaMacosCore.MingaEmptyListAction()
                guard minga_chrome_snapshot_picker_empty_action(handle, index, &action) else { return nil }
                return MingaEmptyListAction(id: MingaText.string(action.id), key: MingaText.string(action.key), label: MingaText.string(action.label))
            }
            empty = MingaEmptyList(
                glyph: MingaText.string(rawEmpty.glyph), title: MingaText.string(rawEmpty.title),
                why: MingaText.string(rawEmpty.why), selected: rawEmpty.selected, actions: actions
            )
        }
        return MingaPicker(
            selectedIndex: raw.selected_index, filteredCount: raw.filtered_count, totalCount: raw.total_count,
            hasPreview: raw.has_preview, title: MingaText.string(raw.title),
            activationGeneration: raw.activation_generation, listRevision: raw.list_revision, presentation: raw.presentation,
            query: MingaText.string(raw.query), queryGeneration: raw.query_generation,
            acknowledgedQueryEditSeq: raw.acknowledged_query_edit_seq, modePrefix: MingaText.string(raw.mode_prefix),
            loadStatus: raw.load_status, loadMessage: MingaText.string(raw.load_message), empty: empty,
            listKeys: raw.list_keys, enterSelects: raw.enter_selects, items: items, keys: keys, hints: hints,
            selectedItemID: raw.selected_item_id, rowLayout: raw.row_layout, labelStyle: raw.label_style,
            placeholder: MingaText.string(raw.placeholder),
            itemColumns: itemColumns,
            groupNotices: groupNotices
        )
    }

    /// Whether this snapshot holds the picker of the very `gui_picker` command `previous` holds. A selection merged since does not make it a new command.
    public func hasSamePicker(as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_picker(handle, previous?.handle)
    }

    /// The `gui_picker_selection` the BEAM sent since the last picker command, as sent, whether or not it names a row the picker holds.
    public var pickerSelection: MingaPickerSelection? {
        var generation: UInt32 = 0
        var selectedItemID: UInt32 = 0
        guard minga_chrome_snapshot_picker_selection(handle, &generation, &selectedItemID) else { return nil }
        return MingaPickerSelection(generation: generation, selectedItemID: selectedItemID)
    }

    /// Whether this snapshot holds the very selection command `previous` holds.
    public func hasSamePickerSelection(as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_picker_selection(handle, previous?.handle)
    }

    /// The shown picker preview's lines, or `nil` while it is hidden.
    public var pickerPreview: [[MingaPreviewSegment]]? {
        var lineCount = 0
        guard minga_chrome_snapshot_picker_preview(handle, &lineCount) else { return nil }
        return (0..<lineCount).map { line in
            let count = minga_chrome_snapshot_picker_preview_segment_count(handle, line)
            return (0..<count).compactMap { index in
                var segment = CMingaMacosCore.MingaPreviewSegment()
                guard minga_chrome_snapshot_picker_preview_segment(handle, line, index, &segment) else { return nil }
                return MingaPreviewSegment(fg: segment.fg, flags: segment.flags, text: MingaText.string(segment.text))
            }
        }
    }

    /// Whether this snapshot holds the very preview command `previous` holds.
    public func hasSamePickerPreview(as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_picker_preview(handle, previous?.handle)
    }
}

/// How core text reaches Swift. `string` reads the BEAM's bytes when they are UTF-8 and the empty string when they are not, as Swift's retired overlay decoders read them; ids the core refuses unless they are UTF-8 read the same either way. `display` reads display text lossily.
enum MingaText {
    static func string(_ bytes: CMingaMacosCore.MingaBytes) -> String {
        guard bytes.len > 0, let pointer = bytes.ptr else { return "" }
        return String(bytes: UnsafeBufferPointer(start: pointer, count: bytes.len), encoding: .utf8) ?? ""
    }

    /// Display text as the user sees it: the BEAM's bytes, with each invalid UTF-8 sequence shown as U+FFFD. The core keeps display text that is not UTF-8 as sent rather than refusing the frame, so this never drops it.
    static func display(_ bytes: CMingaMacosCore.MingaBytes) -> String {
        guard bytes.len > 0, let pointer = bytes.ptr else { return "" }
        return String(decoding: UnsafeBufferPointer(start: pointer, count: bytes.len), as: UTF8.self)
    }

    /// Whether `bytes` are not valid UTF-8, so `string` reads them as "" and `display` shows U+FFFD: either way the text does not stand for the BEAM's bytes.
    static func isLossy(_ bytes: CMingaMacosCore.MingaBytes) -> Bool {
        guard bytes.len > 0, let pointer = bytes.ptr else { return false }
        return String(bytes: UnsafeBufferPointer(start: pointer, count: bytes.len), encoding: .utf8) == nil
    }

    static func positions(_ pointer: UnsafePointer<UInt16>?, _ count: Int) -> [UInt16] {
        guard count > 0, let pointer else { return [] }
        return Array(UnsafeBufferPointer(start: pointer, count: count))
    }
}

/// The which-key panel as the BEAM sent it. `countTone` is the wire byte (0 muted, 1 needs you, 2 error).
public struct MingaWhichKeyPanel: Sendable, Equatable {
    public let path: String
    public let crumbs: [MingaWhichKeyCrumb]
    public let count: String
    public let countTone: UInt8
    public let hints: [MingaWhichKeyHint]
    public let entries: [MingaWhichKeyEntry]
}

public struct MingaWhichKeyCrumb: Sendable, Equatable {
    public let key: String
    public let label: String
    public let path: String
}

public struct MingaWhichKeyHint: Sendable, Equatable {
    public let key: String
    public let label: String
}

/// One which-key row. `kind` is 0 for a command and 1 for a group; `icon` is empty when only `gui_which_key` was sent.
public struct MingaWhichKeyEntry: Sendable, Equatable {
    public let kind: UInt8
    public let key: String
    public let codepoint: UInt32
    public let modifiers: UInt8
    public let label: String
    public let section: String
    public let count: String
    public let countTone: UInt8
    public let platformKey: String
    public let icon: String
}

/// The minibuffer as the BEAM sent it. `mode` is the wire byte.
public struct MingaMinibuffer: Sendable, Equatable {
    public let mode: UInt8
    public let cursorPos: UInt16
    public let prompt: String
    public let input: String
    public let context: String
    public let selectedIndex: UInt16
    public let totalCandidates: UInt16
    public let candidates: [MingaMinibufferCandidate]
    public let generation: UInt32
}

public struct MingaMinibufferCandidate: Sendable, Equatable {
    public let id: String
    public let matchScore: UInt8
    public let label: String
    public let description: String
    public let annotation: String
    public let matchPositions: [UInt16]
}

/// The act menu as the BEAM sent it. `role` is the wire byte; the core refuses any role but 0 to 2.
public struct MingaActMenu: Sendable, Equatable {
    public let offerID: UInt64
    public let role: UInt8
    public let boundKeys: Bool
    public let anchorRow: UInt16
    public let anchorColumn: UInt16
    public let selected: UInt16
    public let title: String
    public let query: String
    public let lead: [MingaActMenuRow]
    public let rows: [MingaActMenuRow]
}

public struct MingaActMenuRow: Sendable, Equatable {
    public let id: UInt16
    public let key: String
    public let label: String
    public let hint: String
    public let detail: String
    public let section: String
    public let destructive: Bool
}

/// The picker as the core holds it: the last `gui_picker` command's sections, with absent sections at their zero value, and its selection after any `gui_picker_selection` merged since. `presentation`, `loadStatus` and each item's `statusTone` are wire bytes.
public struct MingaPicker: Sendable, Equatable {
    public let selectedIndex: UInt16
    public let filteredCount: UInt16
    public let totalCount: UInt16
    public let hasPreview: Bool
    public let title: String
    public let activationGeneration: UInt32
    public let listRevision: UInt32
    public let presentation: UInt8
    public let query: String
    public let queryGeneration: UInt32
    public let acknowledgedQueryEditSeq: UInt32
    public let modePrefix: String
    public let loadStatus: UInt8
    public let loadMessage: String
    public let empty: MingaEmptyList?
    public let listKeys: Bool
    public let enterSelects: Bool
    public let items: [MingaPickerItem]
    public let keys: [MingaPickerKey]
    public let hints: [MingaKeyHint]
    public let selectedItemID: UInt32
    public let rowLayout: UInt8
    public let labelStyle: UInt8
    public let placeholder: String
    public let itemColumns: [MingaPickerItemColumns]
    public let groupNotices: [MingaPickerGroupNotice]
}

public struct MingaPickerItemColumns: Sendable, Equatable {
    public let itemIndex: UInt16
    public let primary: String
    public let secondary: String
    public let tertiary: String
}

public struct MingaPickerGroupNotice: Sendable, Equatable {
    public let group: String
    public let status: String
    public let statusTone: UInt8
    public let message: String
}

public struct MingaPickerItem: Sendable, Equatable {
    public let iconColor: UInt32
    public let flags: UInt8
    public let label: String
    public let description: String
    public let annotation: String
    public let matchPositions: [UInt16]
    public let activationID: UInt32
    public let status: String
    public let statusTone: UInt8
    public let group: String
    public let subgroup: String
}

/// One key the BEAM resolved in the picker's scope. `preview` is the `picker_key_preview` byte: 0 none, 1 next, 2 previous, 3 completion.
public struct MingaPickerKey: Sendable, Equatable {
    public let codepoint: UInt32
    public let modifiers: UInt8
    public let preview: UInt8
}

public struct MingaKeyHint: Sendable, Equatable {
    public let keys: String
    public let word: String
}

public struct MingaEmptyList: Sendable, Equatable {
    public let glyph: String
    public let title: String
    public let why: String
    public let selected: UInt8
    public let actions: [MingaEmptyListAction]
}

public struct MingaEmptyListAction: Sendable, Equatable {
    public let id: String
    public let key: String
    public let label: String
}

/// A `gui_picker_selection` as sent.
public struct MingaPickerSelection: Sendable, Equatable {
    public let generation: UInt32
    public let selectedItemID: UInt32

    public init(generation: UInt32, selectedItemID: UInt32) {
        self.generation = generation
        self.selectedItemID = selectedItemID
    }
}

/// One styled segment of a picker preview line. `fg` is 24-bit RGB; `flags` bit 0 is bold.
public struct MingaPreviewSegment: Sendable, Equatable {
    public let fg: UInt32
    public let flags: UInt8
    public let text: String

    public var bold: Bool { flags & 0x01 != 0 }
}
