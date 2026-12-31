//! The list drawers of a [`MingaChromeSnapshot`]: structured list surfaces (`gui_structured_list`, 0xBB).
//!
//! Each drawer has a header accessor that writes its scalars and child counts, indexed child accessors for its hints and rows, a `same_*` check that says whether two snapshots hold the very command one frame sent (Arc identity), so the shell applies each command once, and a `same_*_rows` check that says whether they hold the very rows, so the shell reads the rows again only when a frame changed them. The core already merged each metadata update and append into the rows it holds. Every byte pointer borrows from the snapshot and stays valid until `minga_chrome_snapshot_free`. Strings are the bytes the BEAM sent, unchecked.

use minga_frontend_core::Chrome;
use minga_wire::generated::enums::StructuredListSurface;
use minga_wire::generated::messages::EmptyList;

use super::agent::{empty_action, empty_list};
use super::overlays::{bytes, read_into, same};
use super::{MingaBytes, MingaChromeSnapshot, MingaEmptyList, MingaEmptyListAction};

/// The last structured list command that landed for one `surface_id`; offer 0 is hidden. `focused`, `placement`, `surface_id`, `status`, and `flags` are the wire bytes.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaStructuredList {
    pub surface_id: u8,
    pub instance_id: u64,
    pub placement: u8,
    pub offer: u64,
    pub focused: u8,
    pub flags: u8,
    pub status: u8,
    pub status_label: MingaBytes,
    pub height_percent: u8,
    pub selected_id: u64,
    pub current_id: u64,
    pub marked_id: u64,
    pub anchor_id: u64,
    pub resume_generation: u32,
    pub scroll_sequence: u32,
    pub title: MingaBytes,
    pub subtitle: MingaBytes,
    pub footer_caption: MingaBytes,
    pub hint_count: usize,
    pub control_count: usize,
    pub has_banner: u8,
    pub first_retained_id: u64,
    pub row_count: usize,
    pub filter_offer: u64,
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

/// One interactive control of a structured list surface.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaStructuredListControl {
    pub kind: u8,
    pub key: MingaBytes,
    pub label: MingaBytes,
    pub value: MingaBytes,
    pub action_id: MingaBytes,
    pub accessibility_label: MingaBytes,
    pub tone: u8,
    pub flags: u8,
}

/// Optional inline banner of a structured list surface (`id == 0` means absent).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaStructuredListBanner {
    pub id: u64,
    pub tone: u8,
    pub message: MingaBytes,
    pub action_id: MingaBytes,
    pub action_label: MingaBytes,
}

/// One row of a structured list surface, in strictly ascending non-zero id order.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaStructuredListRow {
    pub id: u64,
    pub parent_id: u64,
    pub depth: u8,
    pub glyph: u8,
    pub tone: u8,
    pub flags: u8,
    pub icon: MingaBytes,
    pub title: MingaBytes,
    pub subtitle: MingaBytes,
    pub badge: MingaBytes,
    pub meta: MingaBytes,
    pub sample_count: usize,
    pub action_count: usize,
}

fn structured_list_empty(chrome: &Chrome, surface_id: u8, instance_id: u64) -> Option<&EmptyList> {
    let surface = StructuredListSurface::from_wire(surface_id)?;
    Some(
        &chrome
            .structured_list_instance(surface, instance_id)?
            .drawer
            .empty,
    )
}

fn fill_structured_list(held: &minga_frontend_core::StructuredListChrome) -> MingaStructuredList {
    let d = &held.drawer;
    MingaStructuredList {
        surface_id: d.surface_id.to_wire(),
        instance_id: d.instance_id,
        placement: d.placement.to_wire(),
        offer: d.offer,
        focused: d.focused,
        flags: d.flags,
        status: d.status.to_wire(),
        status_label: bytes(&d.status_label),
        height_percent: d.height_percent,
        selected_id: d.selected_id,
        current_id: d.current_id,
        marked_id: d.marked_id,
        anchor_id: d.anchor_id,
        resume_generation: d.resume_generation,
        scroll_sequence: d.scroll_sequence,
        title: bytes(&d.title),
        subtitle: bytes(&d.subtitle),
        footer_caption: bytes(&d.footer_caption),
        hint_count: d.hints.len(),
        control_count: d.controls.len(),
        has_banner: u8::from(d.banner.id != 0),
        first_retained_id: d.first_retained_id,
        row_count: held.rows.len(),
        filter_offer: held.filter_offer.map_or(0, std::num::NonZeroU64::get),
    }
}

// --- StructuredList ---

/// Writes the last structured list command that landed for `(surface_id, instance_id)`. Returns false when none landed or `surface_id` is unknown.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_structured_list_instance(
    snapshot: *const MingaChromeSnapshot,
    surface_id: u8,
    instance_id: u64,
    out: *mut MingaStructuredList,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let surface = StructuredListSurface::from_wire(surface_id)?;
            Some(fill_structured_list(
                c.structured_list_instance(surface, instance_id)?,
            ))
        })
    }
}

/// Writes the last structured list command that landed for singleton `(surface_id, 0)`. Returns false when no frame since the last keyframe sent one or `surface_id` is unknown.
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
    unsafe { minga_chrome_snapshot_structured_list_instance(snapshot, surface_id, 0, out) }
}

/// Writes structured list hint `index` for `(surface_id, instance_id)`.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_structured_list_instance_hint(
    snapshot: *const MingaChromeSnapshot,
    surface_id: u8,
    instance_id: u64,
    index: usize,
    out: *mut MingaStructuredListHint,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let surface = StructuredListSurface::from_wire(surface_id)?;
            let hint = c
                .structured_list_instance(surface, instance_id)?
                .drawer
                .hints
                .get(index)?;
            Some(MingaStructuredListHint {
                key: bytes(&hint.key),
                label: bytes(&hint.label),
                action_id: bytes(&hint.action_id),
                accessibility_label: bytes(&hint.accessibility_label),
            })
        })
    }
}

/// Writes structured list hint `index` for singleton `(surface_id, 0)`. Returns false when there is no such hint.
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
        minga_chrome_snapshot_structured_list_instance_hint(snapshot, surface_id, 0, index, out)
    }
}

/// Writes structured list control `index` for `(surface_id, instance_id)`.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_structured_list_instance_control(
    snapshot: *const MingaChromeSnapshot,
    surface_id: u8,
    instance_id: u64,
    index: usize,
    out: *mut MingaStructuredListControl,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let surface = StructuredListSurface::from_wire(surface_id)?;
            let control = c
                .structured_list_instance(surface, instance_id)?
                .drawer
                .controls
                .get(index)?;
            Some(MingaStructuredListControl {
                kind: control.kind.to_wire(),
                key: bytes(&control.key),
                label: bytes(&control.label),
                value: bytes(&control.value),
                action_id: bytes(&control.action_id),
                accessibility_label: bytes(&control.accessibility_label),
                tone: control.tone.to_wire(),
                flags: control.flags,
            })
        })
    }
}

/// Writes structured list control `index` for singleton `(surface_id, 0)`. Returns false when there is no such control.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_structured_list_control(
    snapshot: *const MingaChromeSnapshot,
    surface_id: u8,
    index: usize,
    out: *mut MingaStructuredListControl,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        minga_chrome_snapshot_structured_list_instance_control(snapshot, surface_id, 0, index, out)
    }
}

/// Writes the inline banner for `(surface_id, instance_id)`.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_structured_list_instance_banner(
    snapshot: *const MingaChromeSnapshot,
    surface_id: u8,
    instance_id: u64,
    out: *mut MingaStructuredListBanner,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let surface = StructuredListSurface::from_wire(surface_id)?;
            let banner = &c
                .structured_list_instance(surface, instance_id)?
                .drawer
                .banner;
            if banner.id == 0 {
                return None;
            }
            Some(MingaStructuredListBanner {
                id: banner.id,
                tone: banner.tone.to_wire(),
                message: bytes(&banner.message),
                action_id: bytes(&banner.action_id),
                action_label: bytes(&banner.action_label),
            })
        })
    }
}

/// Writes the inline banner for singleton `(surface_id, 0)`. Returns false when absent (`id == 0`) or unknown.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_structured_list_banner(
    snapshot: *const MingaChromeSnapshot,
    surface_id: u8,
    out: *mut MingaStructuredListBanner,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe { minga_chrome_snapshot_structured_list_instance_banner(snapshot, surface_id, 0, out) }
}

/// Returns the number of committed structured list instances for `surface_id`.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_structured_list_count(
    snapshot: *const MingaChromeSnapshot,
    surface_id: u8,
) -> usize {
    let Some(surface) = StructuredListSurface::from_wire(surface_id) else {
        return 0;
    };
    if snapshot.is_null() {
        return 0;
    }
    // SAFETY: caller guarantees `snapshot` is valid when non-NULL.
    unsafe { (*snapshot).0.structured_list_count(surface) }
}

/// Writes structured list instance `index` (ascending `instance_id`) for `surface_id`.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_structured_list_at(
    snapshot: *const MingaChromeSnapshot,
    surface_id: u8,
    index: usize,
    out: *mut MingaStructuredList,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let surface = StructuredListSurface::from_wire(surface_id)?;
            Some(fill_structured_list(
                c.structured_lists_for(surface).nth(index)?,
            ))
        })
    }
}

/// Writes the id of structured list row `index` for `(surface_id, instance_id)` without decoding its strings.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_structured_list_instance_row_id(
    snapshot: *const MingaChromeSnapshot,
    surface_id: u8,
    instance_id: u64,
    index: usize,
    out: *mut u64,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let surface = StructuredListSurface::from_wire(surface_id)?;
            Some(
                c.structured_list_instance(surface, instance_id)?
                    .rows
                    .get(index)?
                    .id,
            )
        })
    }
}

/// Writes the id of structured list row `index` for `surface_id` without decoding its strings.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_structured_list_row_id(
    snapshot: *const MingaChromeSnapshot,
    surface_id: u8,
    index: usize,
    out: *mut u64,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        minga_chrome_snapshot_structured_list_instance_row_id(snapshot, surface_id, 0, index, out)
    }
}

/// Writes sparkline sample `sample_index` (0..=65535) of row `row_index` for `(surface_id, instance_id)`.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_structured_list_instance_row_sample(
    snapshot: *const MingaChromeSnapshot,
    surface_id: u8,
    instance_id: u64,
    row_index: usize,
    sample_index: usize,
    out: *mut u16,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let surface = StructuredListSurface::from_wire(surface_id)?;
            let sample = c
                .structured_list_instance(surface, instance_id)?
                .rows
                .get(row_index)?
                .samples
                .get(sample_index)?;
            Some(sample.value)
        })
    }
}

/// Writes row action control `action_index` of row `row_index` for `(surface_id, instance_id)`.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_structured_list_instance_row_action(
    snapshot: *const MingaChromeSnapshot,
    surface_id: u8,
    instance_id: u64,
    row_index: usize,
    action_index: usize,
    out: *mut MingaStructuredListControl,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let surface = StructuredListSurface::from_wire(surface_id)?;
            let control = c
                .structured_list_instance(surface, instance_id)?
                .rows
                .get(row_index)?
                .actions
                .get(action_index)?;
            Some(MingaStructuredListControl {
                kind: control.kind.to_wire(),
                key: bytes(&control.key),
                label: bytes(&control.label),
                value: bytes(&control.value),
                action_id: bytes(&control.action_id),
                accessibility_label: bytes(&control.accessibility_label),
                tone: control.tone.to_wire(),
                flags: control.flags,
            })
        })
    }
}

/// Whether both derive from the same replacement for `(surface_id, instance_id)`, including after an append or prune. NULL `previous` is the empty chrome.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_structured_list_instance_row_generation(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
    surface_id: u8,
    instance_id: u64,
) -> bool {
    let Some(surface) = StructuredListSurface::from_wire(surface_id) else {
        return false;
    };
    // SAFETY: forwarded from the caller.
    unsafe {
        same(snapshot, previous, |left, right| {
            left.same_structured_list_row_generation(right, surface, instance_id)
        })
    }
}

/// Whether both derive from the same replacement for `surface_id`, including after an append or prune. NULL `previous` is the empty chrome.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_structured_list_row_generation(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
    surface_id: u8,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        minga_chrome_snapshot_same_structured_list_instance_row_generation(
            snapshot, previous, surface_id, 0,
        )
    }
}

/// Writes structured list row `index` for `(surface_id, instance_id)`.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_structured_list_instance_row(
    snapshot: *const MingaChromeSnapshot,
    surface_id: u8,
    instance_id: u64,
    index: usize,
    out: *mut MingaStructuredListRow,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let surface = StructuredListSurface::from_wire(surface_id)?;
            let row = c
                .structured_list_instance(surface, instance_id)?
                .rows
                .get(index)?;
            Some(MingaStructuredListRow {
                id: row.id,
                parent_id: row.parent_id,
                depth: row.depth,
                glyph: row.glyph.to_wire(),
                tone: row.tone.to_wire(),
                flags: row.flags,
                icon: bytes(&row.icon),
                title: bytes(&row.title),
                subtitle: bytes(&row.subtitle),
                badge: bytes(&row.badge),
                meta: bytes(&row.meta),
                sample_count: row.samples.len(),
                action_count: row.actions.len(),
            })
        })
    }
}

/// Writes structured list row `index` for singleton `(surface_id, 0)`. Returns false when there is no such row.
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
        minga_chrome_snapshot_structured_list_instance_row(snapshot, surface_id, 0, index, out)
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
            structured_list_empty(c, surface_id, 0).map(empty_list)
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
            empty_action(structured_list_empty(c, surface_id, 0)?, index)
        })
    }
}

/// Whether both hold the structured list command of the very frame for `(surface_id, instance_id)`. NULL `previous` is the empty chrome.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_structured_list_instance(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
    surface_id: u8,
    instance_id: u64,
) -> bool {
    let Some(surface) = StructuredListSurface::from_wire(surface_id) else {
        return false;
    };
    // SAFETY: forwarded from the caller.
    unsafe {
        same(snapshot, previous, |left, right| {
            left.same_structured_list_instance_command(right, surface, instance_id)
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
    // SAFETY: forwarded from the caller.
    unsafe {
        minga_chrome_snapshot_same_structured_list_instance(snapshot, previous, surface_id, 0)
    }
}

/// Whether both hold the exact same set of structured list instances for `surface_id`. NULL `previous` is the empty chrome.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_structured_lists(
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
            left.same_structured_lists_surface(right, surface)
        })
    }
}

/// Whether both hold the very structured list rows one replacement sent for `(surface_id, instance_id)`. NULL `previous` is the empty chrome.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_structured_list_instance_rows(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
    surface_id: u8,
    instance_id: u64,
) -> bool {
    let Some(surface) = StructuredListSurface::from_wire(surface_id) else {
        return false;
    };
    // SAFETY: forwarded from the caller.
    unsafe {
        same(snapshot, previous, |left, right| {
            left.same_structured_list_instance_rows(right, surface, instance_id)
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
    // SAFETY: forwarded from the caller.
    unsafe {
        minga_chrome_snapshot_same_structured_list_instance_rows(snapshot, previous, surface_id, 0)
    }
}
