//! The list drawers of a [`MingaChromeSnapshot`]: diagnostics (`gui_diagnostics_drawer`, 0xB3), output (`gui_output_drawer`, 0xB4), quickfix (`gui_quickfix_drawer`, 0xB5) and install output (`gui_install_output_drawer`, 0xBA).
//!
//! Each drawer has a header accessor that writes its scalars and child counts, indexed child accessors for its hints and rows, a `same_*` check that says whether two snapshots hold the very command one frame sent (Arc identity), so the shell applies each command once, and a `same_*_rows` (or `same_*_lines`) check that says whether they hold the very rows, so the shell reads the rows again only when a frame changed them. The core already merged each metadata update, output delta and install output append into the rows it holds. Every byte pointer borrows from the snapshot and stays valid until `minga_chrome_snapshot_free`. Strings are the bytes the BEAM sent, unchecked.

use minga_frontend_core::Chrome;
use minga_wire::generated::messages::EmptyList;

use super::agent::{MingaTasksDrawerHint, empty_action, empty_list, hint};
use super::overlays::{bytes, read_into, same};
use super::{MingaBytes, MingaChromeSnapshot, MingaEmptyList, MingaEmptyListAction};

/// The last diagnostics drawer command that landed; offer 0 is the hidden drawer. `focused` is the wire byte. Its hints and rows are read by index, and its empty state, which is empty when its title is, with [`minga_chrome_snapshot_diagnostics_drawer_empty`].
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaDiagnosticsDrawer {
    pub offer: u64,
    pub focused: u8,
    pub selected_id: u64,
    pub title: MingaBytes,
    pub hint_count: usize,
    pub row_count: usize,
}

/// One diagnostic, in document order. `severity` is 1 error to 4 hint.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaDiagnosticsDrawerRow {
    pub id: u64,
    pub severity: u8,
    pub message: MingaBytes,
    pub location: MingaBytes,
    pub producer: MingaBytes,
}

/// The last quickfix drawer command that landed; offer 0 is the hidden drawer. `focused` is the wire byte. Its hints and rows are read by index; a row's id is its index plus one.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaQuickfixDrawer {
    pub offer: u64,
    pub focused: u8,
    pub selected_id: u32,
    pub current_id: u32,
    pub title: MingaBytes,
    pub hint_count: usize,
    pub row_count: usize,
}

/// One quickfix entry: where it is and what was found there.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaQuickfixDrawerRow {
    pub location: MingaBytes,
    pub text: MingaBytes,
}

/// The visible output drawer's presentation. `focused`, `follow` and `filters_changed` are the wire bytes. Its rows, in ascending id order, are read by index.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaOutputDrawer {
    pub offer: u64,
    pub stream_instance: u32,
    pub focused: u8,
    pub title: MingaBytes,
    pub level_mask: u8,
    pub subsystem_mask: u8,
    pub query: MingaBytes,
    pub selected_id: u32,
    pub follow: u8,
    pub height_percent: u8,
    pub first_retained_id: u32,
    pub row_count: usize,
    pub anchor_id: u32,
    pub resume_generation: u32,
    pub scroll_sequence: u32,
    pub level_label: MingaBytes,
    pub subsystem_label: MingaBytes,
    pub filters_changed: u8,
}

/// One output message. `level` is 0 debug to 3 error, `subsystem` the wire byte, and `has_source` the wire byte.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaOutputDrawerRow {
    pub id: u32,
    pub level: u8,
    pub subsystem: u8,
    pub ts_secs: u32,
    pub has_source: u8,
    pub text: MingaBytes,
}

/// The visible install output drawer: one extension's install run. `focused` and `follow` are the wire bytes, and `stage` the `install_stage` byte. Its hints and lines, in ascending, consecutive id order, are read by index.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaInstallOutputDrawer {
    pub offer: u64,
    pub focused: u8,
    pub name: MingaBytes,
    pub stage: u8,
    pub stage_label: MingaBytes,
    pub caption: MingaBytes,
    pub hint_count: usize,
    pub follow: u8,
    pub selected_id: u32,
    pub marked_id: u32,
    pub first_retained_id: u32,
    pub line_count: usize,
}

/// One install output footer hint. `action` is the `install_output_action` byte a click sends.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaInstallOutputHint {
    pub action: u8,
    pub key: MingaBytes,
    pub label: MingaBytes,
}

/// One installer output line: the bytes the installer wrote, which may not be valid UTF-8.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaInstallOutputLine {
    pub id: u32,
    pub text: MingaBytes,
}

fn diagnostics_empty(chrome: &Chrome) -> Option<&EmptyList> {
    Some(&chrome.diagnostics_drawer()?.drawer.empty)
}

// --- Diagnostics ---

/// Writes the last diagnostics drawer command that landed. Returns false when no frame since the last keyframe sent one.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_diagnostics_drawer(
    snapshot: *const MingaChromeSnapshot,
    out: *mut MingaDiagnosticsDrawer,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let held = c.diagnostics_drawer()?;
            let d = &held.drawer;
            Some(MingaDiagnosticsDrawer {
                offer: d.offer,
                focused: d.focused,
                selected_id: d.selected_id,
                title: bytes(&d.title),
                hint_count: d.hints.len(),
                row_count: held.rows.len(),
            })
        })
    }
}

/// Writes diagnostics drawer hint `index`. Returns false when there is no such hint.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_diagnostics_drawer_hint(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaTasksDrawerHint,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            c.diagnostics_drawer()?.drawer.hints.get(index).map(hint)
        })
    }
}

/// Writes diagnostics row `index`. Returns false when there is no such row.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_diagnostics_drawer_row(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaDiagnosticsDrawerRow,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let row = c.diagnostics_drawer()?.rows.get(index)?;
            Some(MingaDiagnosticsDrawerRow {
                id: row.id,
                severity: row.severity,
                message: bytes(&row.message),
                location: bytes(&row.location),
                producer: bytes(&row.producer),
            })
        })
    }
}

/// Writes the diagnostics drawer's empty state, which is empty when its title is. Returns false when there is no drawer.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_diagnostics_drawer_empty(
    snapshot: *const MingaChromeSnapshot,
    out: *mut MingaEmptyList,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe { read_into(snapshot, out, |c| diagnostics_empty(c).map(empty_list)) }
}

/// Writes empty-state action `index`. Returns false when there is no such action.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_diagnostics_drawer_empty_action(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaEmptyListAction,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            empty_action(diagnostics_empty(c)?, index)
        })
    }
}

/// Whether both hold the diagnostics drawer of the very command one frame sent. NULL `previous` is the empty chrome.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_diagnostics_drawer(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe { same(snapshot, previous, Chrome::same_diagnostics_drawer_command) }
}

/// Whether both hold the very diagnostics rows one replacement sent. NULL `previous` is the empty chrome.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_diagnostics_drawer_rows(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe { same(snapshot, previous, Chrome::same_diagnostics_drawer_rows) }
}

// --- Quickfix ---

/// Writes the last quickfix drawer command that landed. Returns false when no frame since the last keyframe sent one.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_quickfix_drawer(
    snapshot: *const MingaChromeSnapshot,
    out: *mut MingaQuickfixDrawer,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let held = c.quickfix_drawer()?;
            let d = &held.drawer;
            Some(MingaQuickfixDrawer {
                offer: d.offer,
                focused: d.focused,
                selected_id: d.selected_id,
                current_id: d.current_id,
                title: bytes(&d.title),
                hint_count: d.hints.len(),
                row_count: held.rows.len(),
            })
        })
    }
}

/// Writes quickfix drawer hint `index`. Returns false when there is no such hint.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_quickfix_drawer_hint(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaTasksDrawerHint,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            c.quickfix_drawer()?.drawer.hints.get(index).map(hint)
        })
    }
}

/// Writes quickfix row `index`, whose id is `index + 1`. Returns false when there is no such row.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_quickfix_drawer_row(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaQuickfixDrawerRow,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let row = c.quickfix_drawer()?.rows.get(index)?;
            Some(MingaQuickfixDrawerRow {
                location: bytes(&row.location),
                text: bytes(&row.text),
            })
        })
    }
}

/// Whether both hold the quickfix drawer of the very command one frame sent. NULL `previous` is the empty chrome.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_quickfix_drawer(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe { same(snapshot, previous, Chrome::same_quickfix_drawer_command) }
}

/// Whether both hold the very quickfix rows one replacement sent. NULL `previous` is the empty chrome.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_quickfix_drawer_rows(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe { same(snapshot, previous, Chrome::same_quickfix_drawer_rows) }
}

// --- Output ---

/// Writes the visible output drawer's presentation. Returns false while it is hidden.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_output_drawer(
    snapshot: *const MingaChromeSnapshot,
    out: *mut MingaOutputDrawer,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let held = c.output_drawer()?;
            let d = &held.presentation;
            Some(MingaOutputDrawer {
                offer: d.offer,
                stream_instance: d.stream_instance,
                focused: d.focused,
                title: bytes(&d.title),
                level_mask: d.level_mask,
                subsystem_mask: d.subsystem_mask,
                query: bytes(&d.query),
                selected_id: d.selected_id,
                follow: d.follow,
                height_percent: d.height_percent,
                first_retained_id: d.first_retained_id,
                row_count: held.rows.len(),
                anchor_id: d.anchor_id,
                resume_generation: d.resume_generation,
                scroll_sequence: d.scroll_sequence,
                level_label: bytes(&d.level_label),
                subsystem_label: bytes(&d.subsystem_label),
                filters_changed: d.filters_changed,
            })
        })
    }
}

/// Writes output row `index`, in ascending id order. Returns false when there is no such row.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_output_drawer_row(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaOutputDrawerRow,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let row = c.output_drawer()?.rows.get(index)?;
            Some(MingaOutputDrawerRow {
                id: row.id,
                level: row.level,
                subsystem: row.subsystem,
                ts_secs: row.ts_secs,
                has_source: row.has_source,
                text: bytes(&row.text),
            })
        })
    }
}

/// Whether both hold the output drawer of the very command one frame sent. NULL `previous` is the empty chrome.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_output_drawer(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe { same(snapshot, previous, Chrome::same_output_drawer_command) }
}

/// Whether both hold the very output rows: no command between them replaced, pruned or appended a row. NULL `previous` is the empty chrome.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_output_drawer_rows(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe { same(snapshot, previous, Chrome::same_output_drawer_rows) }
}

// --- Install output ---

/// Writes the visible install output drawer. Returns false while it is hidden.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_install_output_drawer(
    snapshot: *const MingaChromeSnapshot,
    out: *mut MingaInstallOutputDrawer,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let held = c.install_output_drawer()?;
            let d = &held.presentation;
            Some(MingaInstallOutputDrawer {
                offer: d.offer,
                focused: d.focused,
                name: bytes(&d.name),
                stage: d.stage.to_wire(),
                stage_label: bytes(&d.stage_label),
                caption: bytes(&d.caption),
                hint_count: d.hints.len(),
                follow: d.follow,
                selected_id: d.selected_id,
                marked_id: d.marked_id,
                first_retained_id: d.first_retained_id,
                line_count: held.lines.len(),
            })
        })
    }
}

/// Writes install output hint `index`. Returns false when there is no such hint.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_install_output_drawer_hint(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaInstallOutputHint,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let hint = c.install_output_drawer()?.presentation.hints.get(index)?;
            Some(MingaInstallOutputHint {
                action: hint.action.to_wire(),
                key: bytes(&hint.key),
                label: bytes(&hint.label),
            })
        })
    }
}

/// Writes install output line `index`, in ascending id order. Returns false when there is no such line.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_install_output_drawer_line(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaInstallOutputLine,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let line = c.install_output_drawer()?.lines.get(index)?;
            Some(MingaInstallOutputLine {
                id: line.id,
                text: bytes(&line.text),
            })
        })
    }
}

/// Whether both hold the install output drawer of the very command one frame sent. NULL `previous` is the empty chrome.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_install_output_drawer(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        same(
            snapshot,
            previous,
            Chrome::same_install_output_drawer_command,
        )
    }
}

/// Whether both hold the very install output lines: no command between them replaced, pruned or appended a line. NULL `previous` is the empty chrome.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_install_output_drawer_lines(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe { same(snapshot, previous, Chrome::same_install_output_drawer_lines) }
}
