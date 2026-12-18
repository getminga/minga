//! The sidebar chrome of a [`MingaChromeSnapshot`]: the file tree (`gui_file_tree`, 0x93) with its selection (`gui_file_tree_selection`, 0x94), git status (`gui_git_status`, 0x85), the sidebar host (`gui_sidebars`, 0x9F) and the Observatory (`gui_observatory`, 0x9A).
//!
//! Each surface has a header accessor that writes its scalars and child counts, indexed child accessors for its rows, and a `same_*` check that says whether two snapshots hold the very command one frame sent (Arc identity), so the shell applies each command once. The file tree also has [`minga_chrome_snapshot_same_file_tree_selection`], which says whether two snapshots hold the very selection one frame sent, so the shell reconciles its local navigation preview with each selection once. Every byte pointer borrows from the snapshot and stays valid until `minga_chrome_snapshot_free`. Strings are the bytes the BEAM sent, unchecked.

use std::ptr;

use minga_frontend_core::Chrome;
use minga_wire::generated::messages::EmptyList;

use super::agent::{empty_action, empty_list};
use super::overlays::{NO_BYTES, bytes, read_into, same};
use super::{MingaBytes, MingaChromeSnapshot, MingaEmptyList, MingaEmptyListAction};

/// The last file tree command, hidden or not. `tree_flags` and `tree_state` are the wire bytes; `selected_id` and `focused` are the command's, replaced by a selection merged since. Its rows are read by index; its empty-folder list, when `has_empty`, with [`minga_chrome_snapshot_file_tree_empty`], and its close hint with [`minga_chrome_snapshot_file_tree_close_hint`].
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaFileTree {
    pub tree_flags: u8,
    pub tree_state: u8,
    pub generation: u32,
    pub selected_id: MingaBytes,
    pub focused: bool,
    pub root: MingaBytes,
    pub tree_width: u16,
    pub error_reason: MingaBytes,
    pub row_count: usize,
    pub has_empty: bool,
}

/// One file tree row. `row_flags`, `git_status` and `editing_type` are the wire bytes; `guides` holds one byte per ancestor level, nonzero where a guide line continues.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct MingaFileTreeRow {
    pub path_hash: u32,
    pub row_flags: u16,
    pub depth: u8,
    pub git_status: u8,
    pub diagnostic_error_count: u16,
    pub diagnostic_warning_count: u16,
    pub diagnostic_info_count: u16,
    pub diagnostic_hint_count: u16,
    pub guides: *const u8,
    pub guide_count: usize,
    pub id: MingaBytes,
    pub path: MingaBytes,
    pub rel_path: MingaBytes,
    pub name: MingaBytes,
    pub icon: MingaBytes,
    pub editing_type: u8,
    pub editing_token: u32,
    pub editing_text: MingaBytes,
    pub icon_color: u32,
    pub heat_level: u8,
}

impl Default for MingaFileTreeRow {
    fn default() -> Self {
        Self {
            path_hash: 0,
            row_flags: 0,
            depth: 0,
            git_status: 0,
            diagnostic_error_count: 0,
            diagnostic_warning_count: 0,
            diagnostic_info_count: 0,
            diagnostic_hint_count: 0,
            guides: ptr::null(),
            guide_count: 0,
            id: NO_BYTES,
            path: NO_BYTES,
            rel_path: NO_BYTES,
            name: NO_BYTES,
            icon: NO_BYTES,
            editing_type: 0,
            editing_token: 0,
            editing_text: NO_BYTES,
            icon_color: 0,
            heat_level: 0,
        }
    }
}

/// The `gui_file_tree_selection` sent since the last file tree command, as sent.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaFileTreeSelection {
    pub focused: bool,
    pub generation: u32,
    pub selected_id: MingaBytes,
}

/// The last git status command; a `panel_id` of 0 hides the panel while its toast and syncing state still apply. `repo_state`, `toast_level` and `toast_action` are the wire bytes; the toast fields are set when `has_toast`. Its entries and warnings are read by index; its clean-tree list, which is empty when its title is, with [`minga_chrome_snapshot_git_status_empty`].
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaGitStatus {
    pub repo_state: u8,
    pub syncing: bool,
    pub ahead: u16,
    pub behind: u16,
    pub branch: MingaBytes,
    pub entry_count: usize,
    pub has_toast: bool,
    pub toast_level: u8,
    pub toast_action: u8,
    pub toast_message: MingaBytes,
    pub toast_id: u64,
    pub entry_base_path: MingaBytes,
    pub last_commit_message: MingaBytes,
    pub stash_count: u16,
    pub panel_id: u64,
    pub commit_target_id: u64,
    pub warning_count: usize,
}

/// One git status entry, of a section the frontend draws. `section` and `status` are the wire bytes.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaGitStatusEntry {
    pub path_hash: u32,
    pub section: u8,
    pub status: u8,
    pub path: MingaBytes,
}

/// The last sidebar host command. Its sidebars are read by index, in the order sent.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaSidebars {
    pub active_id: MingaBytes,
    pub sidebar_count: usize,
}

/// One hosted sidebar. `flags` bit 0 is visible, bit 1 focused; `badge_count` is 0xFFFF for no badge.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaSidebar {
    pub id: MingaBytes,
    pub display_name: MingaBytes,
    pub semantic_kind: MingaBytes,
    pub icon: MingaBytes,
    pub order: u16,
    pub flags: u8,
    pub preferred_width: u16,
    pub badge_count: u16,
}

/// One Observatory process. `process_class` is the wire byte; `samples` is the last sparkline sent for its pid, normalized to `[0, 65535]`, and empty when none was.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct MingaObservatoryNode {
    pub pid: MingaBytes,
    pub parent_pid: MingaBytes,
    pub name: MingaBytes,
    pub process_class: u8,
    pub depth: u8,
    pub memory: u32,
    pub message_queue_len: u16,
    pub reductions: u32,
    pub samples: *const u16,
    pub sample_count: usize,
}

impl Default for MingaObservatoryNode {
    fn default() -> Self {
        Self {
            pid: NO_BYTES,
            parent_pid: NO_BYTES,
            name: NO_BYTES,
            process_class: 0,
            depth: 0,
            memory: 0,
            message_queue_len: 0,
            reductions: 0,
            samples: ptr::null(),
            sample_count: 0,
        }
    }
}

fn file_tree_empty(chrome: &Chrome) -> Option<&EmptyList> {
    chrome.file_tree()?.tree.empty_list.as_ref()
}

// --- File tree ---

/// Writes the last file tree command, hidden or not. Returns false when no frame since the last keyframe sent one.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_file_tree(
    snapshot: *const MingaChromeSnapshot,
    out: *mut MingaFileTree,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let held = c.file_tree()?;
            let tree = &held.tree;
            Some(MingaFileTree {
                tree_flags: tree.tree_flags,
                tree_state: tree.tree_state.to_wire(),
                generation: tree.generation,
                selected_id: bytes(&held.selected_id),
                focused: held.focused,
                root: bytes(&tree.root),
                tree_width: tree.tree_width,
                error_reason: bytes(&tree.error_reason),
                row_count: tree.rows.len(),
                has_empty: tree.empty_list.is_some(),
            })
        })
    }
}

/// Writes row `index`. Returns false when there is no such row.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_file_tree_row(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaFileTreeRow,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let row = c.file_tree()?.tree.rows.get(index)?;
            Some(MingaFileTreeRow {
                path_hash: row.path_hash,
                row_flags: row.row_flags,
                depth: row.depth,
                git_status: row.git_status.to_wire(),
                diagnostic_error_count: row.diagnostic_error_count,
                diagnostic_warning_count: row.diagnostic_warning_count,
                diagnostic_info_count: row.diagnostic_info_count,
                diagnostic_hint_count: row.diagnostic_hint_count,
                guides: row.guides.as_ptr(),
                guide_count: row.guides.len(),
                id: bytes(&row.id),
                path: bytes(&row.path),
                rel_path: bytes(&row.rel_path),
                name: bytes(&row.name),
                icon: bytes(&row.icon),
                editing_type: row.editing_type.to_wire(),
                editing_token: row.editing_token,
                editing_text: bytes(&row.editing_text),
                icon_color: row.icon_color,
                heat_level: row.heat_level,
            })
        })
    }
}

/// Writes the empty folder's list. Returns false when the tree has none.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_file_tree_empty(
    snapshot: *const MingaChromeSnapshot,
    out: *mut MingaEmptyList,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe { read_into(snapshot, out, |c| file_tree_empty(c).map(empty_list)) }
}

/// Writes empty-list action `index`. Returns false when there is no such action.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_file_tree_empty_action(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaEmptyListAction,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe { read_into(snapshot, out, |c| empty_action(file_tree_empty(c)?, index)) }
}

/// Writes the close action an empty folder draws outside its rows. Returns false when the tree has none.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_file_tree_close_hint(
    snapshot: *const MingaChromeSnapshot,
    out: *mut MingaEmptyListAction,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let hint = c.file_tree()?.tree.close_hint.as_ref()?;
            Some(MingaEmptyListAction {
                id: bytes(&hint.id),
                key: bytes(&hint.key),
                label: bytes(&hint.label),
            })
        })
    }
}

/// Whether both hold the tree of the very same `gui_file_tree` command; a selection merged into it since does not count. NULL `previous` is the empty chrome.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_file_tree(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe { same(snapshot, previous, Chrome::same_file_tree_command) }
}

/// Writes the selection sent since the last file tree command, as sent. Returns false when none was.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_file_tree_selection(
    snapshot: *const MingaChromeSnapshot,
    out: *mut MingaFileTreeSelection,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let selection = c.file_tree_selection()?;
            Some(MingaFileTreeSelection {
                focused: selection.flags & 0x01 != 0,
                generation: selection.generation,
                selected_id: bytes(&selection.selected_id),
            })
        })
    }
}

/// Whether both hold the very `gui_file_tree_selection` one frame sent. NULL `previous` is the empty chrome.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_file_tree_selection(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe { same(snapshot, previous, Chrome::same_file_tree_selection_command) }
}

// --- Git status ---

/// Writes the last git status command. Returns false when no frame since the last keyframe sent one.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_git_status(
    snapshot: *const MingaChromeSnapshot,
    out: *mut MingaGitStatus,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let held = c.git_status()?;
            let s = &held.status;
            let has_toast = s.toast.present == 1;
            Some(MingaGitStatus {
                repo_state: s.repo_state.to_wire(),
                syncing: s.syncing != 0,
                ahead: s.ahead,
                behind: s.behind,
                branch: bytes(&s.branch),
                entry_count: s.entries.len(),
                has_toast,
                toast_level: s.toast.level.to_wire(),
                toast_action: s.toast.action.to_wire(),
                toast_message: bytes(&s.toast.message),
                toast_id: s.toast.id,
                entry_base_path: bytes(&s.entry_base_path),
                last_commit_message: bytes(&s.last_commit_message),
                stash_count: s.stash_count,
                panel_id: s.panel_id,
                commit_target_id: s.commit_target_id,
                warning_count: held.warnings.len(),
            })
        })
    }
}

/// Writes entry `index`. Returns false when there is no such entry.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_git_status_entry(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaGitStatusEntry,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let entry = c.git_status()?.status.entries.get(index)?;
            Some(MingaGitStatusEntry {
                path_hash: entry.path_hash,
                section: entry.section,
                status: entry.status.to_wire(),
                path: bytes(&entry.path),
            })
        })
    }
}

/// Writes warning `index`, a line the shell logs once for this command. Returns false when there is no such warning.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_git_status_warning(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaBytes,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            c.git_status()?
                .warnings
                .get(index)
                .map(|warning| bytes(warning.as_bytes()))
        })
    }
}

/// Writes the clean-tree list, which is empty when its title is. Returns false when no git status is held.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_git_status_empty(
    snapshot: *const MingaChromeSnapshot,
    out: *mut MingaEmptyList,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            Some(empty_list(&c.git_status()?.status.empty))
        })
    }
}

/// Writes clean-tree action `index`. Returns false when there is no such action.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_git_status_empty_action(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaEmptyListAction,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            empty_action(&c.git_status()?.status.empty, index)
        })
    }
}

/// Whether both hold the very git status one frame sent. NULL `previous` is the empty chrome.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_git_status(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe { same(snapshot, previous, Chrome::same_git_status_command) }
}

// --- Sidebar host ---

/// Writes the last sidebar host command. Returns false when no frame since the last keyframe sent one.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_sidebars(
    snapshot: *const MingaChromeSnapshot,
    out: *mut MingaSidebars,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let sidebars = c.sidebars()?;
            Some(MingaSidebars {
                active_id: bytes(&sidebars.active_id),
                sidebar_count: sidebars.sidebars.len(),
            })
        })
    }
}

/// Writes sidebar `index`. Returns false when there is no such sidebar.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_sidebar(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaSidebar,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let sidebar = c.sidebars()?.sidebars.get(index)?;
            Some(MingaSidebar {
                id: bytes(&sidebar.id),
                display_name: bytes(&sidebar.display_name),
                semantic_kind: bytes(&sidebar.semantic_kind),
                icon: bytes(&sidebar.icon),
                order: sidebar.order,
                flags: sidebar.flags,
                preferred_width: sidebar.preferred_width,
                badge_count: sidebar.badge_count,
            })
        })
    }
}

/// Whether both hold the very sidebar host one frame sent. NULL `previous` is the empty chrome.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_sidebars(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe { same(snapshot, previous, Chrome::same_sidebars_command) }
}

// --- Observatory ---

/// Writes how many processes the visible Observatory holds. Returns false while it is hidden.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_observatory(
    snapshot: *const MingaChromeSnapshot,
    out: *mut usize,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            Some(c.observatory()?.observatory.nodes.len())
        })
    }
}

/// Writes process `index` with its sparkline. Returns false when there is no such process.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_observatory_node(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaObservatoryNode,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let observatory = c.observatory()?;
            let node = observatory.observatory.nodes.get(index)?;
            let samples = observatory.samples(index);
            Some(MingaObservatoryNode {
                pid: bytes(&node.pid),
                parent_pid: bytes(&node.parent_pid),
                name: bytes(&node.name),
                process_class: node.class.to_wire(),
                depth: node.depth,
                memory: node.memory,
                message_queue_len: node.message_queue_len,
                reductions: node.reductions,
                samples: samples.as_ptr(),
                sample_count: samples.len(),
            })
        })
    }
}

/// Whether both hold the very Observatory one frame sent. NULL `previous` is the empty chrome.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_observatory(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe { same(snapshot, previous, Chrome::same_observatory_command) }
}
