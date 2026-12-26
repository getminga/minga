import CMingaMacosCore
import Foundation

// The sidebar chrome of a chrome snapshot: the file tree (0x93) with its selection (0x94).
//
// Identifiers the BEAM makes (the close hint's id) are refused by the core unless they are UTF-8, so they read exactly. Filesystem paths (the file tree's root and selected id, each row's id, path and relative path, and a selection's id) are held as the filesystem's bytes, because refusing them would make the BEAM resend a keyframe the core refuses again; they read through `MingaText.string` and so stay "" when they are not UTF-8, as Swift's file tree decoder read them before the core owned these commands. Display text (row names, icons and rename text, the error reason, and the close hint's key and label) reads through `MingaText.display`, which shows each invalid byte as U+FFFD.
//
// Each property copies the committed command out of the snapshot into Swift values through the core's indexed child accessors, and is `nil` when no frame since the last keyframe sent it (the Observatory also while it is hidden). The file tree is held hidden too: a hidden tree keeps its project root. `hasSame…(as:)` says whether this snapshot holds the very command `previous` holds, so no frame between them sent it again; the shell applies a surface only when it does not. A file tree selection merges into the tree of its generation without making a new tree command, and `hasSameFileTreeSelection(as:)` says whether both hold the very selection one frame sent, so the shell reconciles its local navigation preview with each selection once. `nil` for `previous` stands for the empty chrome before any frame.

extension MingaChromeSnapshot {
    // MARK: File tree

    /// The last file tree command, hidden or not, with the selections merged into it since, or `nil` when no frame since the last keyframe sent one.
    public var fileTree: MingaFileTree? {
        var raw = CMingaMacosCore.MingaFileTree()
        guard minga_chrome_snapshot_file_tree(handle, &raw) else { return nil }
        let rows = (0..<raw.row_count).compactMap { index -> MingaFileTreeRow? in
            var row = CMingaMacosCore.MingaFileTreeRow()
            guard minga_chrome_snapshot_file_tree_row(handle, index, &row) else { return nil }
            let guides = row.guide_count > 0 && row.guides != nil
                ? Array(UnsafeBufferPointer(start: row.guides, count: row.guide_count)) : []
            return MingaFileTreeRow(
                pathHash: row.path_hash, rowFlags: row.row_flags, depth: row.depth, gitStatus: row.git_status,
                diagnosticErrorCount: row.diagnostic_error_count, diagnosticWarningCount: row.diagnostic_warning_count,
                diagnosticInfoCount: row.diagnostic_info_count, diagnosticHintCount: row.diagnostic_hint_count,
                guides: guides, id: MingaText.string(row.id), path: MingaText.string(row.path),
                relPath: MingaText.string(row.rel_path), name: MingaText.display(row.name), icon: MingaText.display(row.icon),
                editingType: row.editing_type, editingToken: row.editing_token, editingText: MingaText.display(row.editing_text),
                iconColor: row.icon_color, heatLevel: row.heat_level,
                editingTextIsLossy: MingaText.isLossy(row.editing_text),
                pathIsLossy: MingaText.isLossy(row.path) || MingaText.isLossy(row.rel_path)
            )
        }
        var hint = CMingaMacosCore.MingaEmptyListAction()
        let closeHint = minga_chrome_snapshot_file_tree_close_hint(handle, &hint)
            ? MingaEmptyListAction(id: MingaText.string(hint.id), key: MingaText.display(hint.key), label: MingaText.display(hint.label))
            : nil
        return MingaFileTree(
            treeFlags: raw.tree_flags, treeState: raw.tree_state, generation: raw.generation,
            selectedID: MingaText.string(raw.selected_id), focused: raw.focused, root: MingaText.string(raw.root),
            treeWidth: raw.tree_width, errorReason: MingaText.display(raw.error_reason), rows: rows, rootIsLossy: MingaText.isLossy(raw.root),
            empty: emptyList(minga_chrome_snapshot_file_tree_empty, action: minga_chrome_snapshot_file_tree_empty_action),
            closeHint: closeHint
        )
    }

    /// Whether this snapshot holds the tree of the very file tree command `previous` holds; a selection merged since does not count.
    public func hasSameFileTree(as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_file_tree(handle, previous?.handle)
    }

    /// The `gui_file_tree_selection` sent since the last file tree command, as sent, or `nil` when none was.
    public var fileTreeSelection: MingaFileTreeSelection? {
        var raw = CMingaMacosCore.MingaFileTreeSelection()
        guard minga_chrome_snapshot_file_tree_selection(handle, &raw) else { return nil }
        return MingaFileTreeSelection(focused: raw.focused, generation: raw.generation, selectedID: MingaText.string(raw.selected_id))
    }

    /// Whether this snapshot holds the very file tree selection `previous` holds.
    public func hasSameFileTreeSelection(as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_file_tree_selection(handle, previous?.handle)
    }
}

/// One file tree row. `rowFlags` bit 0 is a directory, 1 expanded, 2 selected, 3 focused, 4 active, 5 dirty, 6 editing, 7 last child; `gitStatus` and `editingType` are the wire bytes; `guides` holds one byte per ancestor level, nonzero where a guide line continues; `iconColor` is 24-bit RGB.
public struct MingaFileTreeRow: Sendable, Equatable {
    public let pathHash: UInt32
    public let rowFlags: UInt16
    public let depth: UInt8
    public let gitStatus: UInt8
    public let diagnosticErrorCount: UInt16
    public let diagnosticWarningCount: UInt16
    public let diagnosticInfoCount: UInt16
    public let diagnosticHintCount: UInt16
    public let guides: [UInt8]
    public let id: String
    public let path: String
    public let relPath: String
    public let name: String
    public let icon: String
    public let editingType: UInt8
    public let editingToken: UInt32
    public let editingText: String
    public let iconColor: UInt32
    public let heatLevel: UInt8
    /// Whether `editingText` was not valid UTF-8, so it shows U+FFFD and does not stand for the BEAM's bytes.
    public let editingTextIsLossy: Bool
    /// Whether `path` or `relPath` was not valid UTF-8, so it reads as "" and does not name the file.
    public let pathIsLossy: Bool
}

/// The last file tree command. `treeFlags` and `treeState` are the wire bytes (state 0 is hidden); `selectedID` and `focused` are the command's, replaced by a selection merged since.
public struct MingaFileTree: Sendable, Equatable {
    public let treeFlags: UInt8
    public let treeState: UInt8
    public let generation: UInt32
    public let selectedID: String
    public let focused: Bool
    public let root: String
    public let treeWidth: UInt16
    public let errorReason: String
    public let rows: [MingaFileTreeRow]
    /// Whether `root` was not valid UTF-8, so it reads as "" and does not name the folder.
    public let rootIsLossy: Bool
    public let empty: MingaEmptyList?
    public let closeHint: MingaEmptyListAction?
}

/// A `gui_file_tree_selection` as sent.
public struct MingaFileTreeSelection: Sendable, Equatable {
    public let focused: Bool
    public let generation: UInt32
    public let selectedID: String
}
