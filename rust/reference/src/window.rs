//! What each of the four window commands does to the windows a frame is building.
//!
//! Every function takes the candidate windows, which are the frame's own copy, and either changes one window or returns the fault that stops the frame. The committed state is never touched here.

use minga_wire::generated::enums::FrameRejectionReason;
use minga_wire::generated::messages::{GuiWindowContentScrollPresentation, HiddenRowRange};
use minga_wire::hand::gui_window_content::GuiWindowContent;
use minga_wire::hand::gui_window_overlay_delta::{
    CURSOR_VISIBLE as OVERLAY_CURSOR_VISIBLE, GuiWindowOverlayDelta,
};
use minga_wire::hand::gui_window_rows_delta::GuiWindowRowsDelta;
use minga_wire::hand::gui_window_viewport_delta::GuiWindowViewportDelta;
use minga_wire::hand::window_rows::WindowSections;

use crate::rows::{
    RowsError, apply_splices, hidden_rows_are_well_formed, renumber_resident_rows,
    resolve_snapshot, rows_are_valid, rows_from_list,
};
use crate::state::{Cursor, Cursorline, HiddenRange, Row, StoreMode, Window};

/// `gui_window_content` header flag bit 1: the cursor is visible.
pub const FLAG_CURSOR_VISIBLE: u8 = 0x02;
/// `gui_window_content` header flag bit 2: an unwrapped resident store.
pub const FLAG_RESIDENT: u8 = 0x04;
/// `gui_window_content` header flag bit 3: a wrapped resident store.
pub const FLAG_RESIDENT_WRAPPED: u8 = 0x08;
/// Delta header flag bit 0: the cursor is visible.
pub const DELTA_FLAG_CURSOR_VISIBLE: u8 = 0x01;

/// Why a command stops its frame.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Fault {
    /// The frame is rejected with this reason.
    Reject(FrameRejectionReason),
    /// The command needs a window, or a row of a window, that the frame does not hold.
    MissingReference { window_id: u16 },
}

const INVALID_ROWS: Fault = Fault::Reject(FrameRejectionReason::InvalidRetainedRows);
const INVALID_SPLICE: Fault = Fault::Reject(FrameRejectionReason::InvalidRowSplice);
const EPOCH_MISMATCH: Fault = Fault::Reject(FrameRejectionReason::WindowEpochMismatch);

fn position(windows: &[Window], window_id: u16) -> Option<usize> {
    windows
        .iter()
        .position(|window| window.window_id == window_id)
}

/// Puts `window` in place of the window with its id, or adds it, keeping the list in ascending id order.
fn install(windows: &mut Vec<Window>, window: Window) {
    match position(windows, window.window_id) {
        Some(index) => windows[index] = window,
        None => {
            windows.push(window);
            windows.sort_by_key(|window| window.window_id);
        }
    }
}

fn hidden_ranges(ranges: &[HiddenRowRange]) -> Vec<HiddenRange> {
    ranges
        .iter()
        .map(|range| HiddenRange {
            start_row: range.start_row,
            row_count: range.row_count,
        })
        .collect()
}

/// Whether a scroll presentation names the window and content epoch of the command that carries it.
fn scroll_belongs(
    scroll: &Option<GuiWindowContentScrollPresentation>,
    window_id: u16,
    content_epoch: u32,
) -> bool {
    match scroll {
        Some(scroll) => scroll.window_id == window_id && scroll.content_epoch == content_epoch,
        None => true,
    }
}

/// Checks the rows and the hidden-row section a command leaves a window with, and returns the hidden ranges to keep.
///
/// The section is allowed only on an unwrapped resident store, even when it lists nothing, and its list must be well formed. An absent section means no row is hidden.
fn checked_store(
    rows: &[Row],
    mode: StoreMode,
    hidden_section: &Option<Vec<HiddenRowRange>>,
) -> Option<Vec<HiddenRange>> {
    if !rows_are_valid(rows, mode) {
        return None;
    }
    match hidden_section {
        None => Some(Vec::new()),
        Some(ranges) => {
            let ranges = hidden_ranges(ranges);
            if mode != StoreMode::Resident || !hidden_rows_are_well_formed(&ranges) {
                return None;
            }
            Some(ranges)
        }
    }
}

/// The sections a full window or a row delta sets outright: what the command carries replaces what the window had, and a section the command does not carry leaves that part empty. Pane geometry is the exception on a delta, and is handled by the caller.
fn set_replaced_sections(window: &mut Window, sections: &WindowSections) {
    window.selection = match &sections.selection {
        Some(selection) if selection.type_ != 0 => Some(selection.clone()),
        _ => None,
    };
    window.search_matches = sections.search_matches.clone().unwrap_or_default();
    window.diagnostic_ranges = sections.diagnostic_ranges.clone().unwrap_or_default();
    window.document_highlights = sections.document_highlights.clone().unwrap_or_default();
    window.annotations = sections.annotations.clone().unwrap_or_default();
    window.cursorline = sections.cursorline.as_ref().map(|cursorline| Cursorline {
        row: cursorline.row,
        bg: cursorline.bg,
    });
    window.scroll_presentation = sections.scroll_presentation.clone();
}

/// `gui_window_content` (0x80): replaces the window whole, or adds it. Nothing of a window that had the same id survives, whatever its epoch or store mode was.
///
/// The command is invalid, and the frame is rejected with `invalid_retained_rows`, when it has no header or no row section, when its flags name both resident modes, when its scroll presentation is for another window or epoch, or when its rows or hidden-row section are not valid for its store mode (`checked_store`).
pub fn stage_window_content(
    windows: &mut Vec<Window>,
    content: &GuiWindowContent,
) -> Result<(), Fault> {
    let (Some(header), Some(list)) = (&content.header, &content.rows) else {
        return Err(INVALID_ROWS);
    };
    let both_resident = FLAG_RESIDENT | FLAG_RESIDENT_WRAPPED;
    if header.flags & both_resident == both_resident {
        return Err(INVALID_ROWS);
    }
    let mode = if header.flags & FLAG_RESIDENT_WRAPPED != 0 {
        StoreMode::ResidentWrapped
    } else if header.flags & FLAG_RESIDENT != 0 {
        StoreMode::Resident
    } else {
        StoreMode::Windowed
    };
    let sections = &content.sections;
    if !scroll_belongs(
        &sections.scroll_presentation,
        header.window_id,
        header.content_epoch,
    ) {
        return Err(INVALID_ROWS);
    }
    let mut rows = rows_from_list(list).ok_or(INVALID_ROWS)?;
    let hidden_rows = checked_store(&rows, mode, &sections.hidden_rows).ok_or(INVALID_ROWS)?;
    if mode != StoreMode::Windowed {
        renumber_resident_rows(&mut rows);
    }

    let mut window = Window {
        window_id: header.window_id,
        content_epoch: header.content_epoch,
        mode,
        cursor: Cursor {
            visible: header.flags & FLAG_CURSOR_VISIBLE != 0,
            row: header.cursor_row,
            col: header.cursor_col,
            shape: header.cursor_shape,
        },
        scroll_left: header.scroll_left,
        rows,
        hidden_rows,
        geometry: sections.geometry.clone(),
        ..Window::default()
    };
    // The semantics are a store of their own, beside the rows. A resident window that takes the place of a resident window keeps them until an 0xA9 replaces them, and `crate::reference` obliges the frame to carry one. A windowed window has none.
    if mode != StoreMode::Windowed
        && let Some(index) = position(windows, header.window_id)
    {
        window.semantics = windows[index].semantics.take();
    }
    set_replaced_sections(&mut window, sections);
    install(windows, window);
    Ok(())
}

/// The header fields the two row deltas share.
struct DeltaHeader {
    window_id: u16,
    content_epoch: u32,
    flags: u8,
    cursor_row: u16,
    cursor_col: u16,
    cursor_shape: u8,
    scroll_left: u16,
}

/// Finds the window a delta is for. A window the frame does not hold is a missing reference, and a window with another content epoch rejects the frame with `window_epoch_mismatch`.
fn delta_target(windows: &[Window], window_id: u16, content_epoch: u32) -> Result<usize, Fault> {
    let Some(index) = position(windows, window_id) else {
        return Err(Fault::MissingReference { window_id });
    };
    if windows[index].content_epoch != content_epoch {
        return Err(EPOCH_MISMATCH);
    }
    Ok(index)
}

/// Finishes a row delta once its new rows are known. The window keeps its id, epoch and store mode. The cursor, `scroll_left`, the hidden rows and the sections of `set_replaced_sections` are set from the delta, so a section the delta does not carry is emptied. Pane geometry alone is kept when the delta carries none.
fn finish_rows_delta(
    window: &mut Window,
    header: &DeltaHeader,
    mut rows: Vec<Row>,
    sections: &WindowSections,
    invalid: Fault,
) -> Result<(), Fault> {
    if !scroll_belongs(
        &sections.scroll_presentation,
        header.window_id,
        header.content_epoch,
    ) {
        return Err(invalid);
    }
    let hidden_rows = checked_store(&rows, window.mode, &sections.hidden_rows).ok_or(invalid)?;
    if window.mode != StoreMode::Windowed {
        renumber_resident_rows(&mut rows);
    }
    window.rows = rows;
    window.hidden_rows = hidden_rows;
    window.cursor = Cursor {
        visible: header.flags & DELTA_FLAG_CURSOR_VISIBLE != 0,
        row: header.cursor_row,
        col: header.cursor_col,
        shape: header.cursor_shape,
    };
    window.scroll_left = header.scroll_left;
    if let Some(geometry) = &sections.geometry {
        window.geometry = Some(geometry.clone());
    }
    set_replaced_sections(window, sections);
    Ok(())
}

/// `gui_window_viewport_delta` (0xA1): a complete, ordered row snapshot for a window the frame holds, where each entry is a full row or a ref to a row the window already has.
///
/// In order: a command with no header or no row section is `invalid_retained_rows`; the window must be held (else a missing reference) with the same content epoch (else `window_epoch_mismatch`); a wrapped resident window takes no snapshot (`invalid_retained_rows`); every ref must resolve by row id and content hash against the window's rows as they were before this command (else a missing reference); and the result must be a valid store (else `invalid_retained_rows`).
pub fn stage_viewport_delta(
    windows: &mut [Window],
    delta: &GuiWindowViewportDelta,
) -> Result<(), Fault> {
    let (Some(wire_header), Some(list)) = (&delta.header, &delta.rows) else {
        return Err(INVALID_ROWS);
    };
    let header = DeltaHeader {
        window_id: wire_header.window_id,
        content_epoch: wire_header.content_epoch,
        flags: wire_header.flags,
        cursor_row: wire_header.cursor_row,
        cursor_col: wire_header.cursor_col,
        cursor_shape: wire_header.cursor_shape,
        scroll_left: wire_header.scroll_left,
    };
    let index = delta_target(windows, header.window_id, header.content_epoch)?;
    if windows[index].mode == StoreMode::ResidentWrapped {
        return Err(INVALID_ROWS);
    }
    let rows = match resolve_snapshot(&windows[index].rows, &list.buffer, &list.entries) {
        Ok(rows) => rows,
        Err(RowsError::MissingRef) => {
            return Err(Fault::MissingReference {
                window_id: header.window_id,
            });
        }
        Err(RowsError::Invalid) => return Err(INVALID_ROWS),
    };
    finish_rows_delta(
        &mut windows[index],
        &header,
        rows,
        &delta.sections,
        INVALID_ROWS,
    )
}

/// `gui_window_rows_delta` (0xA2): splices against the rows a window holds (section 0x0B), or the legacy complete snapshot (section 0x02).
///
/// A command with no header, or with both row sections or neither, is `invalid_row_splice`. The window must be held (else a missing reference) with the same content epoch (else `window_epoch_mismatch`).
///
/// With splices, every ref is resolved against the window's rows as they were before this command (a miss is a missing reference), then the splices are checked and applied (`crate::rows::apply_splices`), and any fault in them or in the store they produce is `invalid_row_splice`. The legacy snapshot behaves exactly as `gui_window_viewport_delta` does, with `invalid_retained_rows` for its faults.
pub fn stage_rows_delta(windows: &mut [Window], delta: &GuiWindowRowsDelta) -> Result<(), Fault> {
    let Some(wire_header) = &delta.header else {
        return Err(INVALID_SPLICE);
    };
    let header = DeltaHeader {
        window_id: wire_header.window_id,
        content_epoch: wire_header.content_epoch,
        flags: wire_header.flags,
        cursor_row: wire_header.cursor_row,
        cursor_col: wire_header.cursor_col,
        cursor_shape: wire_header.cursor_shape,
        scroll_left: wire_header.scroll_left,
    };
    if delta.rows.is_some() == delta.row_splices.is_some() {
        return Err(INVALID_SPLICE);
    }
    let index = delta_target(windows, header.window_id, header.content_epoch)?;
    let base = &windows[index].rows;
    let (rows, invalid) = match (&delta.row_splices, &delta.rows) {
        (Some(splices), _) => (apply_splices(base, splices), INVALID_SPLICE),
        (None, Some(list)) => {
            if windows[index].mode == StoreMode::ResidentWrapped {
                return Err(INVALID_ROWS);
            }
            (
                resolve_snapshot(base, &list.buffer, &list.entries),
                INVALID_ROWS,
            )
        }
        (None, None) => return Err(INVALID_SPLICE),
    };
    let rows = match rows {
        Ok(rows) => rows,
        Err(RowsError::MissingRef) => {
            return Err(Fault::MissingReference {
                window_id: header.window_id,
            });
        }
        Err(RowsError::Invalid) => return Err(invalid),
    };
    finish_rows_delta(&mut windows[index], &header, rows, &delta.sections, invalid)
}

/// `gui_window_overlay_delta` (0xA0): moves the cursor of a window the frame holds and leaves its rows alone.
///
/// The window must be held (else a missing reference) with the same content epoch (else `window_epoch_mismatch`). The cursor and the cursorline are set from the delta, so a delta with no cursorline clears it. On a resident window, of either mode, the document highlights become the delta's hover source, or empty when it has none; on a windowed window they are kept. Everything else is kept, the hidden rows included.
pub fn stage_overlay_delta(
    windows: &mut [Window],
    delta: &GuiWindowOverlayDelta,
) -> Result<(), Fault> {
    let index = delta_target(windows, delta.window_id, delta.content_epoch)?;
    let window = &mut windows[index];
    window.cursor = Cursor {
        visible: delta.flags & OVERLAY_CURSOR_VISIBLE != 0,
        row: delta.cursor_row,
        col: delta.cursor_col,
        shape: delta.cursor_shape.to_wire(),
    };
    window.cursorline = delta.cursorline.map(|cursorline| Cursorline {
        row: cursorline.row,
        bg: cursorline.bg,
    });
    if window.mode != StoreMode::Windowed {
        window.document_highlights = delta.hover_source.clone().unwrap_or_default();
    }
    Ok(())
}
