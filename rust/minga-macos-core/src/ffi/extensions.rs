//! The extension chrome of a [`MingaChromeSnapshot`]: extension overlays (`gui_extension_overlay`, 0x9C). Extension panels arrive as popover cards (`gui_popover_card`).
//!
//! The overlay surface has a header accessor that writes its child count, an indexed child accessor, and a `same_*` check that says whether two snapshots hold the very command one frame sent (Arc identity), so the shell applies each command once. Every byte pointer borrows from the snapshot and stays valid until `minga_chrome_snapshot_free`. Strings are the bytes the BEAM sent, unchecked. Extension runtime messages (0xA3) are not chrome: they are effects (`minga_core_take_effect`, kind 11).

use minga_frontend_core::Chrome;

use super::overlays::{bytes, read_into, same};
use super::{MingaBytes, MingaChromeSnapshot};

/// The last extension overlay list since the last keyframe: how many overlays it holds, read by index.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaExtensionOverlay {
    pub count: usize,
}

/// One extension overlay. `shape` is the wire byte (0 cursor, 1 cursor with label, 2 label, 3 indicator); `fg` is 0xRRGGBB.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaExtensionOverlayEntry {
    pub extension: MingaBytes,
    pub overlay_id: MingaBytes,
    pub window_id: u16,
    pub row: u16,
    pub col: u16,
    pub shape: u8,
    pub fg: u32,
    pub opacity: u8,
    pub content: MingaBytes,
}

// --- Overlays ---

/// Writes the last extension overlay list. Returns false when no frame since the last keyframe sent one.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_extension_overlay(
    snapshot: *const MingaChromeSnapshot,
    out: *mut MingaExtensionOverlay,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            Some(MingaExtensionOverlay {
                count: c.extension_overlay()?.entries.len(),
            })
        })
    }
}

/// Writes extension overlay `index`. Returns false when there is no such overlay.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_extension_overlay_entry(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaExtensionOverlayEntry,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let e = c.extension_overlay()?.entries.get(index)?;
            Some(MingaExtensionOverlayEntry {
                extension: bytes(&e.extension),
                overlay_id: bytes(&e.overlay_id),
                window_id: e.window_id,
                row: e.row,
                col: e.col,
                shape: e.shape.to_wire(),
                fg: e.fg,
                opacity: e.opacity,
                content: bytes(&e.content),
            })
        })
    }
}

/// Whether both hold the very extension overlay list one frame sent. NULL `previous` is the empty chrome.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_extension_overlay(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe { same(snapshot, previous, Chrome::same_extension_overlay_command) }
}
