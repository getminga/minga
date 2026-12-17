import CMingaMacosCore
import Foundation

// The sidebar chrome of a chrome snapshot: the file tree (0x93) with its selection (0x94), git status (0x85), the sidebar host (0x9F) and the Observatory (0x9A).
//
// Identifiers the BEAM makes (the close hint's id, the sidebar ids and the Observatory pids) are refused by the core unless they are UTF-8, so they read exactly. Filesystem paths (the file tree's root and selected id, each row's id, path and relative path, a selection's id, and git status's entry paths and base path) are held as the filesystem's bytes, because refusing them would make the BEAM resend a keyframe the core refuses again; they read through `MingaText.string` and so stay "" when they are not UTF-8, as Swift's file tree decoder read them before the core owned these commands (its git status decoder refused the whole frame instead). Display text (row names, icons and rename text, the error reason, the close hint's key and label, sidebar names and icons, process names, and git status's branch, last commit message and toast) reads through `MingaText.display`, which shows each invalid byte as U+FFFD.
//
// Each property copies the committed command out of the snapshot into Swift values through the core's indexed child accessors, and is `nil` when no frame since the last keyframe sent it (the Observatory also while it is hidden). The file tree and git status are held hidden too: a hidden tree keeps its project root, and a git status with `panelID` 0 hides the panel while its toast and syncing state still apply. `hasSame…(as:)` says whether this snapshot holds the very command `previous` holds, so no frame between them sent it again; the shell applies a surface only when it does not. A file tree selection merges into the tree of its generation without making a new tree command, and `hasSameFileTreeSelection(as:)` says whether both hold the very selection one frame sent, so the shell reconciles its local navigation preview with each selection once. `nil` for `previous` stands for the empty chrome before any frame.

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

    // MARK: Git status

    /// The last git status command, or `nil` when no frame since the last keyframe sent one.
    public var gitStatus: MingaGitStatus? {
        var raw = CMingaMacosCore.MingaGitStatus()
        guard minga_chrome_snapshot_git_status(handle, &raw) else { return nil }
        let entries = (0..<raw.entry_count).compactMap { index -> MingaGitStatusEntry? in
            var entry = CMingaMacosCore.MingaGitStatusEntry()
            guard minga_chrome_snapshot_git_status_entry(handle, index, &entry) else { return nil }
            return MingaGitStatusEntry(
                pathHash: entry.path_hash, section: entry.section, status: entry.status, path: MingaText.string(entry.path),
                pathIsLossy: MingaText.isLossy(entry.path)
            )
        }
        let warnings = (0..<raw.warning_count).compactMap { index -> String? in
            var warning = CMingaMacosCore.MingaBytes()
            guard minga_chrome_snapshot_git_status_warning(handle, index, &warning) else { return nil }
            return MingaText.string(warning)
        }
        let toast = raw.has_toast
            ? MingaGitToast(level: raw.toast_level, action: raw.toast_action, message: MingaText.display(raw.toast_message), id: raw.toast_id)
            : nil
        return MingaGitStatus(
            repoState: raw.repo_state, syncing: raw.syncing, ahead: raw.ahead, behind: raw.behind,
            branch: MingaText.display(raw.branch), entries: entries, toast: toast,
            entryBasePath: MingaText.string(raw.entry_base_path), entryBasePathIsLossy: MingaText.isLossy(raw.entry_base_path),
            lastCommitMessage: MingaText.display(raw.last_commit_message), lastCommitMessageIsLossy: MingaText.isLossy(raw.last_commit_message),
            stashCount: raw.stash_count, panelID: raw.panel_id, commitTargetID: raw.commit_target_id,
            empty: emptyList(minga_chrome_snapshot_git_status_empty, action: minga_chrome_snapshot_git_status_empty_action)
                ?? MingaEmptyList(glyph: "", title: "", why: "", selected: 0, actions: []),
            warnings: warnings
        )
    }

    /// Whether this snapshot holds the very git status command `previous` holds.
    public func hasSameGitStatus(as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_git_status(handle, previous?.handle)
    }

    // MARK: Sidebar host

    /// The last sidebar host command, or `nil` when no frame since the last keyframe sent one.
    public var sidebars: MingaSidebars? {
        var raw = CMingaMacosCore.MingaSidebars()
        guard minga_chrome_snapshot_sidebars(handle, &raw) else { return nil }
        let sidebars = (0..<raw.sidebar_count).compactMap { index -> MingaSidebar? in
            var sidebar = CMingaMacosCore.MingaSidebar()
            guard minga_chrome_snapshot_sidebar(handle, index, &sidebar) else { return nil }
            return MingaSidebar(
                id: MingaText.string(sidebar.id), displayName: MingaText.display(sidebar.display_name),
                semanticKind: MingaText.string(sidebar.semantic_kind), icon: MingaText.display(sidebar.icon),
                order: sidebar.order, flags: sidebar.flags, preferredWidth: sidebar.preferred_width, badgeCount: sidebar.badge_count
            )
        }
        return MingaSidebars(activeID: MingaText.string(raw.active_id), sidebars: sidebars)
    }

    /// Whether this snapshot holds the very sidebar host command `previous` holds.
    public func hasSameSidebars(as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_sidebars(handle, previous?.handle)
    }

    // MARK: Observatory

    /// The processes of the visible Observatory, each with its sparkline, or `nil` while it is hidden.
    public var observatory: [MingaObservatoryNode]? {
        var count = 0
        guard minga_chrome_snapshot_observatory(handle, &count) else { return nil }
        return (0..<count).compactMap { index in
            var node = CMingaMacosCore.MingaObservatoryNode()
            guard minga_chrome_snapshot_observatory_node(handle, index, &node) else { return nil }
            return MingaObservatoryNode(
                pid: MingaText.string(node.pid), parentPID: MingaText.string(node.parent_pid), name: MingaText.display(node.name),
                processClass: node.process_class, depth: node.depth, memory: node.memory,
                messageQueueLength: node.message_queue_len, reductions: node.reductions,
                samples: MingaText.positions(node.samples, node.sample_count)
            )
        }
    }

    /// Whether this snapshot holds the very Observatory command `previous` holds.
    public func hasSameObservatory(as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_observatory(handle, previous?.handle)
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

/// One git status entry. `section` and `status` are the wire bytes.
public struct MingaGitStatusEntry: Sendable, Equatable {
    public let pathHash: UInt32
    public let section: UInt8
    public let status: UInt8
    public let path: String
    /// Whether `path` was not valid UTF-8, so it reads as "" and does not name the file.
    public let pathIsLossy: Bool
}

/// A git toast. `level` and `action` are the wire bytes.
public struct MingaGitToast: Sendable, Equatable {
    public let level: UInt8
    public let action: UInt8
    public let message: String
    public let id: UInt64
}

/// The last git status command. `repoState` is the wire byte; `panelID` 0 hides the panel. `entries` hold the sections the frontend draws, and `warnings` the lines the shell logs once for this command.
public struct MingaGitStatus: Sendable, Equatable {
    public let repoState: UInt8
    public let syncing: Bool
    public let ahead: UInt16
    public let behind: UInt16
    public let branch: String
    public let entries: [MingaGitStatusEntry]
    public let toast: MingaGitToast?
    public let entryBasePath: String
    /// Whether `entryBasePath` was not valid UTF-8, so it reads as "" and does not name the folder.
    public let entryBasePathIsLossy: Bool
    public let lastCommitMessage: String
    /// Whether `lastCommitMessage` was not valid UTF-8, so it shows U+FFFD and does not stand for the message.
    public let lastCommitMessageIsLossy: Bool
    public let stashCount: UInt16
    public let panelID: UInt64
    public let commitTargetID: UInt64
    /// The clean-tree list, which is empty when its title is.
    public let empty: MingaEmptyList
    public let warnings: [String]
}

/// One hosted sidebar. `flags` bit 0 is visible, bit 1 focused; `badgeCount` is 0xFFFF for no badge.
public struct MingaSidebar: Sendable, Equatable {
    public let id: String
    public let displayName: String
    public let semanticKind: String
    public let icon: String
    public let order: UInt16
    public let flags: UInt8
    public let preferredWidth: UInt16
    public let badgeCount: UInt16
}

/// The last sidebar host command.
public struct MingaSidebars: Sendable, Equatable {
    public let activeID: String
    public let sidebars: [MingaSidebar]
}

/// One Observatory process. `processClass` is the wire byte; `samples` is its sparkline, normalized to [0, 65535].
public struct MingaObservatoryNode: Sendable, Equatable {
    public let pid: String
    public let parentPID: String
    public let name: String
    public let processClass: UInt8
    public let depth: UInt8
    public let memory: UInt32
    public let messageQueueLength: UInt16
    public let reductions: UInt32
    public let samples: [UInt16]
}
