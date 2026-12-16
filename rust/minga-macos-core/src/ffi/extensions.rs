//! The extension chrome of a [`MingaChromeSnapshot`]: extension overlays (`gui_extension_overlay`, 0x9C) and extension panels (`gui_extension_panel`, 0x9D) with their content blocks.
//!
//! Each surface has a header accessor that writes its child count, indexed child accessors, and a `same_*` check that says whether two snapshots hold the very command one frame sent (Arc identity), so the shell applies each command once. Every byte pointer borrows from the snapshot and stays valid until `minga_chrome_snapshot_free`. Strings are the bytes the BEAM sent, unchecked. Extension runtime messages (0xA3) are not chrome: they are effects (`minga_core_take_effect`, kind 11).

use minga_frontend_core::Chrome;
use minga_wire::hand::gui_extension_panel::{Block, ExtensionPanel, PanelSize, Table};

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

/// The last extension panel list since the last keyframe: how many panels it holds, visible or not, read by index.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaExtensionPanels {
    pub count: usize,
}

/// One extension panel. `position` is the wire byte (0 bottom, 1 right, 2 floating), `size_type` 0 for a percentage and 1 for lines, `visible` 1 when it shows. Its blocks are read by index.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaExtensionPanel {
    pub extension: MingaBytes,
    pub panel_id: MingaBytes,
    pub title: MingaBytes,
    pub position: u8,
    pub size_type: u8,
    pub size_value: u8,
    pub visible: u8,
    pub block_count: usize,
}

/// One content block of a panel. `kind` is the wire byte: 0 text (`text`), 1 styled text (`item_count` runs), 2 table (`item_count` columns, `row_count` rows of that many cells, `selected` 0xFFFF for none), 3 key-value (`item_count` pairs), 4 separator, 5 progress (`text` the label, `percent` hundredths of the fraction done), 6 tree (`item_count` nodes, whose content is not exposed), 255 unknown.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaExtensionPanelBlock {
    pub kind: u8,
    pub text: MingaBytes,
    pub percent: u16,
    pub item_count: usize,
    pub row_count: u16,
    pub selected: u16,
}

/// One styled run of a styled text block. `fg` is 0xRRGGBB; `bold` and `italic` are 1 when set.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaExtensionStyledRun {
    pub text: MingaBytes,
    pub fg: u32,
    pub bold: u8,
    pub italic: u8,
}

/// One pair of a key-value block.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaExtensionKeyValue {
    pub key: MingaBytes,
    pub value: MingaBytes,
}

fn panel(chrome: &Chrome, index: usize) -> Option<&ExtensionPanel> {
    chrome.extension_panel()?.panels.get(index)
}

fn block(chrome: &Chrome, panel_index: usize, index: usize) -> Option<&Block> {
    panel(chrome, panel_index)?.blocks.get(index)
}

fn table(chrome: &Chrome, panel_index: usize, index: usize) -> Option<&Table> {
    match block(chrome, panel_index, index)? {
        Block::Table(table) => Some(table),
        _ => None,
    }
}

fn block_header(block: &Block) -> MingaExtensionPanelBlock {
    match block {
        Block::Text(text) => MingaExtensionPanelBlock {
            kind: 0,
            text: bytes(text),
            ..MingaExtensionPanelBlock::default()
        },
        Block::StyledText(runs) => MingaExtensionPanelBlock {
            kind: 1,
            item_count: runs.len(),
            ..MingaExtensionPanelBlock::default()
        },
        Block::Table(table) => MingaExtensionPanelBlock {
            kind: 2,
            item_count: table.columns.len(),
            row_count: table.row_count,
            selected: table.selected,
            ..MingaExtensionPanelBlock::default()
        },
        Block::KeyValue(pairs) => MingaExtensionPanelBlock {
            kind: 3,
            item_count: pairs.len(),
            ..MingaExtensionPanelBlock::default()
        },
        Block::Separator => MingaExtensionPanelBlock {
            kind: 4,
            ..MingaExtensionPanelBlock::default()
        },
        Block::Progress { label, percent } => MingaExtensionPanelBlock {
            kind: 5,
            text: bytes(label),
            percent: *percent,
            ..MingaExtensionPanelBlock::default()
        },
        Block::Tree(nodes) => MingaExtensionPanelBlock {
            kind: 6,
            item_count: nodes.len(),
            ..MingaExtensionPanelBlock::default()
        },
        Block::Unknown => MingaExtensionPanelBlock {
            kind: 255,
            ..MingaExtensionPanelBlock::default()
        },
    }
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

// --- Panels ---

/// Writes the last extension panel list. Returns false when no frame since the last keyframe sent one.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_extension_panels(
    snapshot: *const MingaChromeSnapshot,
    out: *mut MingaExtensionPanels,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            Some(MingaExtensionPanels {
                count: c.extension_panel()?.panels.len(),
            })
        })
    }
}

/// Writes extension panel `index`. Returns false when there is no such panel.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_extension_panel(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaExtensionPanel,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let p = panel(c, index)?;
            let (size_type, size_value) = match p.size {
                PanelSize::Percent(value) => (0, value),
                PanelSize::Lines(value) => (1, value),
            };
            Some(MingaExtensionPanel {
                extension: bytes(&p.extension),
                panel_id: bytes(&p.panel_id),
                title: bytes(&p.title),
                position: p.position.to_wire(),
                size_type,
                size_value,
                visible: p.visible,
                block_count: p.blocks.len(),
            })
        })
    }
}

/// Writes block `block` of extension panel `panel`. Returns false when there is no such block.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_extension_panel_block(
    snapshot: *const MingaChromeSnapshot,
    panel: usize,
    block_index: usize,
    out: *mut MingaExtensionPanelBlock,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            Some(block_header(block(c, panel, block_index)?))
        })
    }
}

/// Writes run `run` of styled text block `block` of panel `panel`. Returns false when there is no such run or the block is not styled text.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_extension_panel_styled_run(
    snapshot: *const MingaChromeSnapshot,
    panel: usize,
    block_index: usize,
    run: usize,
    out: *mut MingaExtensionStyledRun,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let Block::StyledText(runs) = block(c, panel, block_index)? else {
                return None;
            };
            let r = runs.get(run)?;
            Some(MingaExtensionStyledRun {
                text: bytes(&r.text),
                fg: r.fg,
                bold: r.bold,
                italic: r.italic,
            })
        })
    }
}

/// Writes the title of column `column` of table block `block` of panel `panel`. Returns false when there is no such column or the block is not a table.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_extension_panel_table_column(
    snapshot: *const MingaChromeSnapshot,
    panel: usize,
    block_index: usize,
    column: usize,
    out: *mut MingaBytes,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            Some(bytes(table(c, panel, block_index)?.columns.get(column)?))
        })
    }
}

/// Writes cell `cell` of table block `block` of panel `panel`, counting the rows one after another, each as many cells long as the table has columns. Returns false when there is no such cell or the block is not a table.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_extension_panel_table_cell(
    snapshot: *const MingaChromeSnapshot,
    panel: usize,
    block_index: usize,
    cell: usize,
    out: *mut MingaBytes,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            Some(bytes(table(c, panel, block_index)?.cells.get(cell)?))
        })
    }
}

/// Writes pair `pair` of key-value block `block` of panel `panel`. Returns false when there is no such pair or the block is not key-value.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_extension_panel_key_value(
    snapshot: *const MingaChromeSnapshot,
    panel: usize,
    block_index: usize,
    pair: usize,
    out: *mut MingaExtensionKeyValue,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let Block::KeyValue(pairs) = block(c, panel, block_index)? else {
                return None;
            };
            let p = pairs.get(pair)?;
            Some(MingaExtensionKeyValue {
                key: bytes(&p.key),
                value: bytes(&p.value),
            })
        })
    }
}

/// Whether both hold the very extension panel list one frame sent. NULL `previous` is the empty chrome.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_extension_panels(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe { same(snapshot, previous, Chrome::same_extension_panel_command) }
}
