//! The list drawers of a [`MingaChromeSnapshot`]: structured list surfaces (`gui_structured_list`, 0xBB), output (`gui_output_drawer`, 0xB4) and install output (`gui_install_output_drawer`, 0xBA).
//!
//! Each drawer has a header accessor that writes its scalars and child counts, indexed child accessors for its hints and rows, a `same_*` check that says whether two snapshots hold the very command one frame sent (Arc identity), so the shell applies each command once, and a `same_*_rows` (or `same_*_lines`) check that says whether they hold the very rows, so the shell reads the rows again only when a frame changed them. The core already merged each metadata update, output delta and install output append into the rows it holds. Every byte pointer borrows from the snapshot and stays valid until `minga_chrome_snapshot_free`. Strings are the bytes the BEAM sent, unchecked.

use minga_frontend_core::Chrome;
use minga_wire::generated::enums::StructuredListSurface;
use minga_wire::generated::messages::EmptyList;

use super::agent::{empty_action, empty_list};
use super::overlays::{bytes, read_into, same};
use super::{MingaBytes, MingaChromeSnapshot, MingaEmptyList, MingaEmptyListAction};

/// The last structured list command that landed for one `surface_id`; offer 0 is hidden. `focused`, `placement`, `surface_id` and `flags` are the wire bytes.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaStructuredList {
    pub surface_id: u8,
    pub placement: u8,
    pub offer: u64,
    pub focused: u8,
    pub flags: u8,
    pub selected_id: u64,
    pub current_id: u64,
    pub title: MingaBytes,
    pub hint_count: usize,
    pub row_count: usize,
}

/// One header hint of a structured list surface. Empty `action_id` means passive display hint.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaStructuredListHint {
    pub key: MingaBytes,
    pub label: MingaBytes,
    pub action_id: MingaBytes,
    pub accessibility_label: MingaBytes,
}

/// One row of a structured list surface, in strictly ascending non-zero id order.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaStructuredListRow {
    pub id: u64,
    pub glyph: u8,
    pub tone: u8,
    pub flags: u8,
    pub title: MingaBytes,
    pub subtitle: MingaBytes,
    pub badge: MingaBytes,
    pub meta: MingaBytes,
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

fn structured_list_empty(chrome: &Chrome, surface_id: u8) -> Option<&EmptyList> {
    let surface = StructuredListSurface::from_wire(surface_id)?;
    Some(&chrome.structured_list(surface)?.drawer.empty)
}

// --- StructuredList ---

/// Writes the last structured list command that landed for `surface_id`. Returns false when no frame since the last keyframe sent one or `surface_id` is unknown.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_structured_list(
    snapshot: *const MingaChromeSnapshot,
    surface_id: u8,
    out: *mut MingaStructuredList,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let surface = StructuredListSurface::from_wire(surface_id)?;
            let held = c.structured_list(surface)?;
            let d = &held.drawer;
            Some(MingaStructuredList {
                surface_id: d.surface_id as u8,
                placement: d.placement as u8,
                offer: d.offer,
                focused: d.focused,
                flags: d.flags,
                selected_id: d.selected_id,
                current_id: d.current_id,
                title: bytes(&d.title),
                hint_count: d.hints.len(),
                row_count: held.rows.len(),
            })
        })
    }
}

/// Writes structured list hint `index` for `surface_id`. Returns false when there is no such hint.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_structured_list_hint(
    snapshot: *const MingaChromeSnapshot,
    surface_id: u8,
    index: usize,
    out: *mut MingaStructuredListHint,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let surface = StructuredListSurface::from_wire(surface_id)?;
            let hint = c.structured_list(surface)?.drawer.hints.get(index)?;
            Some(MingaStructuredListHint {
                key: bytes(&hint.key),
                label: bytes(&hint.label),
                action_id: bytes(&hint.action_id),
                accessibility_label: bytes(&hint.accessibility_label),
            })
        })
    }
}

/// Writes structured list row `index` for `surface_id`. Returns false when there is no such row.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_structured_list_row(
    snapshot: *const MingaChromeSnapshot,
    surface_id: u8,
    index: usize,
    out: *mut MingaStructuredListRow,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let surface = StructuredListSurface::from_wire(surface_id)?;
            let row = c.structured_list(surface)?.rows.get(index)?;
            Some(MingaStructuredListRow {
                id: row.id,
                glyph: row.glyph as u8,
                tone: row.tone as u8,
                flags: row.flags,
                title: bytes(&row.title),
                subtitle: bytes(&row.subtitle),
                badge: bytes(&row.badge),
                meta: bytes(&row.meta),
            })
        })
    }
}

/// Writes the structured list's empty state for `surface_id`, which is empty when its title is.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_structured_list_empty(
    snapshot: *const MingaChromeSnapshot,
    surface_id: u8,
    out: *mut MingaEmptyList,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            structured_list_empty(c, surface_id).map(empty_list)
        })
    }
}

/// Writes empty-state action `index` for `surface_id`.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_structured_list_empty_action(
    snapshot: *const MingaChromeSnapshot,
    surface_id: u8,
    index: usize,
    out: *mut MingaEmptyListAction,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            empty_action(structured_list_empty(c, surface_id)?, index)
        })
    }
}

/// Whether both hold the structured list command of the very frame for `surface_id`. NULL `previous` is the empty chrome.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_structured_list(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
    surface_id: u8,
) -> bool {
    let Some(surface) = StructuredListSurface::from_wire(surface_id) else {
        return false;
    };
    // SAFETY: forwarded from the caller.
    unsafe {
        same(snapshot, previous, |left, right| {
            left.same_structured_list_command(right, surface)
        })
    }
}

/// Whether both hold the very structured list rows one replacement sent for `surface_id`. NULL `previous` is the empty chrome.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_structured_list_rows(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
    surface_id: u8,
) -> bool {
    let Some(surface) = StructuredListSurface::from_wire(surface_id) else {
        return false;
    };
    // SAFETY: forwarded from the caller.
    unsafe {
        same(snapshot, previous, |left, right| {
            left.same_structured_list_rows(right, surface)
        })
    }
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
