//! The shared popover card surfaces of a [`MingaChromeSnapshot`] (`gui_popover_card`, 0xBC): hover, signature help, float popup, and extension panels.
//!
//! Singleton surfaces (`128..=130`) use `card_id == 0`; `extension_panel` (`131`) uses non-zero `card_id` values ordered ascending by `card_id`. Every byte pointer borrows from the snapshot and stays valid until `minga_chrome_snapshot_free`. Strings are the bytes the BEAM sent, unchecked.

use minga_frontend_core::PopoverCardChrome;
use minga_wire::generated::enums::PopoverCardSurface;

use super::overlays::{bytes, read_into, same};
use super::{MingaBytes, MingaChromeSnapshot};

/// Header of one committed visible popover card surface. Enum fields carry wire bytes.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaPopoverCard {
    pub surface_id: u8,
    pub card_id: u64,
    pub offer: u64,
    pub placement: u8,
    pub size_hint: u8,
    pub extent_kind: u8,
    pub extent_value: u16,
    pub anchor_row: u16,
    pub anchor_col: u16,
    pub focused: u8,
    pub flags: u8,
    pub scroll_offset: u16,
    pub title: MingaBytes,
    pub subtitle: MingaBytes,
    pub badge: MingaBytes,
    pub chrome_anchor: u8,
    pub action_count: usize,
    pub block_count: usize,
}

/// One action offered by a popover card.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaPopoverAction {
    pub action_id: MingaBytes,
    pub label: MingaBytes,
    pub key: MingaBytes,
    pub accessibility_label: MingaBytes,
    pub tone: u8,
    pub has_payload: bool,
    pub payload_row_id: u64,
    pub payload_aux_id: u64,
    pub payload: MingaBytes,
}

/// One content block inside a popover card body.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaPopoverBlock {
    pub kind: u8,
    pub tone: u8,
    pub flags: u8,
    pub level: u8,
    pub value: u16,
    pub id: u64,
    pub label: MingaBytes,
    pub text: MingaBytes,
    pub span_count: usize,
    pub cell_count: usize,
}

/// One styled inline span inside a popover block.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaPopoverSpan {
    pub tone: u8,
    pub flags: u8,
    pub link_id: u64,
    pub text: MingaBytes,
}

fn card_header(held: &PopoverCardChrome) -> MingaPopoverCard {
    let c = &held.card;
    MingaPopoverCard {
        surface_id: c.surface_id.to_wire(),
        card_id: c.card_id,
        offer: c.offer,
        placement: c.placement.to_wire(),
        size_hint: c.size_hint.to_wire(),
        extent_kind: c.extent_kind.to_wire(),
        extent_value: c.extent_value,
        anchor_row: c.anchor_row,
        anchor_col: c.anchor_col,
        focused: c.focused,
        flags: c.flags,
        scroll_offset: c.scroll_offset,
        title: bytes(&c.title),
        subtitle: bytes(&c.subtitle),
        badge: bytes(&c.badge),
        chrome_anchor: c.chrome_anchor.to_wire(),
        action_count: c.actions.len(),
        block_count: c.blocks.len(),
    }
}

/// Returns the number of visible popover cards for `surface_id`.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_popover_card_count(
    snapshot: *const MingaChromeSnapshot,
    surface_id: u8,
) -> usize {
    if snapshot.is_null() {
        return 0;
    }
    let Some(surface) = PopoverCardSurface::from_wire(surface_id) else {
        return 0;
    };
    // SAFETY: caller guarantees `snapshot` is live when non-null.
    unsafe { &*snapshot }.0.popover_card_count(surface)
}

/// Writes popover card `index` for `surface_id` (ordered by ascending `card_id`).
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_popover_card_at(
    snapshot: *const MingaChromeSnapshot,
    surface_id: u8,
    index: usize,
    out: *mut MingaPopoverCard,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let surface = PopoverCardSurface::from_wire(surface_id)?;
            let held = c.popover_cards_for(surface).nth(index)?;
            Some(card_header(held))
        })
    }
}

/// Writes the visible popover card matching `(surface_id, card_id)`.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_popover_card(
    snapshot: *const MingaChromeSnapshot,
    surface_id: u8,
    card_id: u64,
    out: *mut MingaPopoverCard,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let surface = PopoverCardSurface::from_wire(surface_id)?;
            let held = c.popover_card(surface, card_id)?;
            Some(card_header(held))
        })
    }
}

/// Writes action `index` of popover card `(surface_id, card_id)`.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_popover_card_action(
    snapshot: *const MingaChromeSnapshot,
    surface_id: u8,
    card_id: u64,
    index: usize,
    out: *mut MingaPopoverAction,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let surface = PopoverCardSurface::from_wire(surface_id)?;
            let card = &c.popover_card(surface, card_id)?.card;
            let action = card.actions.get(index)?;
            let mut out = MingaPopoverAction {
                action_id: bytes(&action.action_id),
                label: bytes(&action.label),
                key: bytes(&action.key),
                accessibility_label: bytes(&action.accessibility_label),
                tone: action.tone.to_wire(),
                ..MingaPopoverAction::default()
            };
            if let Some(declaration) = card
                .payload_actions
                .iter()
                .find(|declaration| usize::from(declaration.action_index) == index)
            {
                out.has_payload = true;
                out.payload_row_id = declaration.row_id;
                out.payload_aux_id = declaration.aux_id;
                out.payload = bytes(&declaration.payload);
            }
            Some(out)
        })
    }
}

/// Writes block `index` of popover card `(surface_id, card_id)`.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_popover_card_block(
    snapshot: *const MingaChromeSnapshot,
    surface_id: u8,
    card_id: u64,
    index: usize,
    out: *mut MingaPopoverBlock,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let surface = PopoverCardSurface::from_wire(surface_id)?;
            let block = c.popover_card(surface, card_id)?.card.blocks.get(index)?;
            Some(MingaPopoverBlock {
                kind: block.kind.to_wire(),
                tone: block.tone.to_wire(),
                flags: block.flags,
                level: block.level,
                value: block.value,
                id: block.id,
                label: bytes(&block.label),
                text: bytes(&block.text),
                span_count: block.spans.len(),
                cell_count: block.cells.len(),
            })
        })
    }
}

/// Writes span `index` of block `block_index` in popover card `(surface_id, card_id)`.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_popover_card_span(
    snapshot: *const MingaChromeSnapshot,
    surface_id: u8,
    card_id: u64,
    block_index: usize,
    index: usize,
    out: *mut MingaPopoverSpan,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let surface = PopoverCardSurface::from_wire(surface_id)?;
            let span = c
                .popover_card(surface, card_id)?
                .card
                .blocks
                .get(block_index)?
                .spans
                .get(index)?;
            Some(MingaPopoverSpan {
                tone: span.tone.to_wire(),
                flags: span.flags,
                link_id: span.link_id,
                text: bytes(&span.text),
            })
        })
    }
}

/// Writes cell `index` of block `block_index` in popover card `(surface_id, card_id)`.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_popover_card_cell(
    snapshot: *const MingaChromeSnapshot,
    surface_id: u8,
    card_id: u64,
    block_index: usize,
    index: usize,
    out: *mut MingaBytes,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let surface = PopoverCardSurface::from_wire(surface_id)?;
            let cell = c
                .popover_card(surface, card_id)?
                .card
                .blocks
                .get(block_index)?
                .cells
                .get(index)?;
            Some(bytes(&cell.text))
        })
    }
}

/// Whether both hold the very popover card command one frame sent for `(surface_id, card_id)`. NULL `previous` is empty chrome.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_popover_card(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
    surface_id: u8,
    card_id: u64,
) -> bool {
    let Some(surface) = PopoverCardSurface::from_wire(surface_id) else {
        return false;
    };
    // SAFETY: forwarded from the caller.
    unsafe {
        same(snapshot, previous, |left, right| {
            left.same_popover_card_command(right, surface, card_id)
        })
    }
}

/// Whether both hold the exact same sequence of popover card commands for `surface_id`. NULL `previous` is empty chrome.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_popover_cards(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
    surface_id: u8,
) -> bool {
    let Some(surface) = PopoverCardSurface::from_wire(surface_id) else {
        return false;
    };
    // SAFETY: forwarded from the caller.
    unsafe {
        same(snapshot, previous, |left, right| {
            left.same_popover_cards_surface(right, surface)
        })
    }
}
