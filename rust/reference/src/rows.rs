//! The rules for a window's rows: copying rows out of a decoded command, resolving refs, applying splices, and deciding whether a finished store is valid.
//!
//! Every function works on plain `Vec<Row>` and builds its result as a new `Vec`. None of them is fast and none tries to be.

use minga_wire::hand::window_rows::{RowBuffer, RowEntry, RowList, RowRef, RowSplices};

use crate::state::{HiddenRange, InlineObject, Row, StoreMode, Window};

/// Row type 0: one buffer line.
pub const ROW_NORMAL: u8 = 0;
/// Row type 1: the header of a closed fold.
pub const ROW_FOLD_START: u8 = 1;
/// Row type 2: a virtual line.
pub const ROW_VIRTUAL_LINE: u8 = 2;
/// Row type 3: a block decoration.
pub const ROW_BLOCK_DECORATION: u8 = 3;
/// Row type 4: the continuation of a wrapped line.
pub const ROW_WRAP_CONTINUATION: u8 = 4;

/// The most buffer lines a fold header may stand for (`docs/GUI_PROTOCOL.md`, "source_lines").
pub const MAX_FOLD_SOURCE_LINES: u32 = 67_108_862;

/// Scroll presentation flag bit 1: wrapping is in effect.
pub const SCROLL_WRAPPED: u8 = 0x02;

/// Copies one decoded row out of its buffer.
///
/// Returns `None` when the row does not belong to `buffer`, which the wire crate's decoders never produce.
pub fn row_from_wire(buffer: &RowBuffer, row: &RowRef) -> Option<Row> {
    let text = buffer.text(row)?.to_vec();
    let mut spans = Vec::new();
    for index in 0..row.span_count {
        spans.push(buffer.span(row, index)?);
    }
    let mut inline_objects = Vec::new();
    for index in 0..row.inline_object_count {
        let object = buffer.inline_object(row, index)?;
        inline_objects.push(InlineObject {
            start_col: object.start_col,
            end_col: object.end_col,
            kind: object.kind,
            object_id: object.object_id,
            label: buffer.get(object.label)?.to_vec(),
            accessibility_label: buffer.get(object.accessibility_label)?.to_vec(),
        });
    }
    Some(Row {
        row_type: row.row_type,
        row_id: row.row_id,
        buf_line: row.buf_line,
        content_hash: row.content_hash,
        source_lines: row.source_lines,
        text,
        spans,
        inline_objects,
    })
}

/// Copies every row of a `gui_window_content` row section.
pub fn rows_from_list(list: &RowList) -> Option<Vec<Row>> {
    let mut rows = Vec::new();
    for row in &list.rows {
        rows.push(row_from_wire(&list.buffer, row)?);
    }
    Some(rows)
}

/// Why a row list could not be built from a delta.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RowsError {
    /// A ref named a row the base does not hold, or holds with another content hash.
    MissingRef,
    /// The splices do not fit the base, or the entries do not belong to their buffer.
    Invalid,
}

/// Turns one entry into a whole row: a ref is looked up in `base` by row id and must have the same content hash, and a full row is copied.
///
/// `base` is the window's rows as they stood before this command, and it is never changed while a command is resolved.
pub fn resolve_entry(base: &[Row], buffer: &RowBuffer, entry: &RowEntry) -> Result<Row, RowsError> {
    match entry {
        RowEntry::Ref {
            row_id,
            content_hash,
        } => {
            for row in base {
                if row.row_id == *row_id {
                    if row.content_hash == *content_hash {
                        return Ok(row.clone());
                    }
                    return Err(RowsError::MissingRef);
                }
            }
            Err(RowsError::MissingRef)
        }
        RowEntry::Full(row) => row_from_wire(buffer, row).ok_or(RowsError::Invalid),
    }
}

/// The rows of a complete snapshot (`gui_window_viewport_delta` section 0x02, or the legacy `gui_window_rows_delta` section 0x02): every entry resolved against `base`, in order.
pub fn resolve_snapshot(
    base: &[Row],
    buffer: &RowBuffer,
    entries: &[RowEntry],
) -> Result<Vec<Row>, RowsError> {
    let mut rows = Vec::new();
    for entry in entries {
        rows.push(resolve_entry(base, buffer, entry)?);
    }
    Ok(rows)
}

/// Applies the splices of `gui_window_rows_delta` section 0x0B to `base` and returns the new rows.
///
/// Every ref is resolved first, against the whole base, so a missing ref is reported as `MissingRef` even when the splices are also malformed, and a ref may name a row another splice deletes. Then the splice list is checked:
///
/// - `base_row_count` is the number of rows in `base`;
/// - each splice deletes rows that exist: `start_index + delete_count <= base_row_count`;
/// - each splice after the first starts after the start of the one before it, and at or after its end, so the list is strictly ascending and no two splices touch the same base row;
/// - the base count, less every deletion, plus every insertion, is `result_row_count`.
///
/// All coordinates are base coordinates: no splice sees the effect of another.
pub fn apply_splices(base: &[Row], splices: &RowSplices) -> Result<Vec<Row>, RowsError> {
    let mut inserted: Vec<Vec<Row>> = Vec::new();
    for splice in &splices.splices {
        let entries = splices.insert_entries(splice).ok_or(RowsError::Invalid)?;
        inserted.push(resolve_snapshot(base, &splices.buffer, entries)?);
    }

    // In `u64`, so no sum of wire `u32`s can wrap.
    let base_count = base.len() as u64;
    if u64::from(splices.base_row_count) != base_count {
        return Err(RowsError::Invalid);
    }
    let mut previous: Option<(u64, u64)> = None;
    let mut deleted: u64 = 0;
    let mut added: u64 = 0;
    for (splice, rows) in splices.splices.iter().zip(&inserted) {
        let start = u64::from(splice.start_index);
        let end = start + u64::from(splice.delete_count);
        if end > base_count {
            return Err(RowsError::Invalid);
        }
        if let Some((previous_start, previous_end)) = previous
            && (start <= previous_start || start < previous_end)
        {
            return Err(RowsError::Invalid);
        }
        previous = Some((start, end));
        deleted += u64::from(splice.delete_count);
        added += rows.len() as u64;
    }
    if base_count - deleted + added != u64::from(splices.result_row_count) {
        return Err(RowsError::Invalid);
    }

    let mut result = Vec::new();
    let mut next_base = 0;
    for (splice, rows) in splices.splices.iter().zip(inserted) {
        let start = splice.start_index as usize;
        result.extend_from_slice(&base[next_base..start]);
        result.extend(rows);
        next_base = start + splice.delete_count as usize;
    }
    result.extend_from_slice(&base[next_base..]);
    Ok(result)
}

/// Whether `rows` can be the rows of a store in `mode`.
///
/// - Every row has a known type, and a source-line count that fits it: a normal row stands for exactly 1 line, a fold header for 1 to `MAX_FOLD_SOURCE_LINES`, and a virtual line, a block decoration and a wrap continuation for 0.
/// - No two rows have the same row id.
/// - In a windowed store the buffer lines never go down from one row to the next.
/// - An unwrapped resident store holds a row for every line, so it has no wrap continuation, and a fold header in it stands for exactly 1 line.
pub fn rows_are_valid(rows: &[Row], mode: StoreMode) -> bool {
    for (index, row) in rows.iter().enumerate() {
        let lines_fit = match row.row_type {
            ROW_NORMAL => row.source_lines == 1,
            ROW_FOLD_START => row.source_lines >= 1 && row.source_lines <= MAX_FOLD_SOURCE_LINES,
            ROW_VIRTUAL_LINE | ROW_BLOCK_DECORATION | ROW_WRAP_CONTINUATION => {
                row.source_lines == 0
            }
            _ => false,
        };
        if !lines_fit {
            return false;
        }
        if mode == StoreMode::Resident
            && (row.row_type == ROW_WRAP_CONTINUATION
                || (row.row_type == ROW_FOLD_START && row.source_lines != 1))
        {
            return false;
        }
        if mode == StoreMode::Windowed && index > 0 && rows[index - 1].buf_line > row.buf_line {
            return false;
        }
        for earlier in &rows[..index] {
            if earlier.row_id == row.row_id {
                return false;
            }
        }
    }
    true
}

/// Whether a hidden-row list is well formed on its own: every range hides at least one row, the first row of the store is never hidden, and each range starts after the end of the one before it, so the list is ascending and at least one visible row separates two ranges.
///
/// Whether the ranges lie inside the store is `resident_geometry_is_valid`'s check, because it needs the finished rows.
pub fn hidden_rows_are_well_formed(ranges: &[HiddenRange]) -> bool {
    let mut previous_end: u64 = 0;
    for range in ranges {
        let start = u64::from(range.start_row);
        if range.row_count == 0 || start == 0 || start <= previous_end {
            return false;
        }
        previous_end = start + u64::from(range.row_count);
    }
    true
}

/// Whether the store row at `index` is hidden.
pub fn is_hidden(ranges: &[HiddenRange], index: u64) -> bool {
    for range in ranges {
        let start = u64::from(range.start_row);
        if index >= start && index < start + u64::from(range.row_count) {
            return true;
        }
    }
    false
}

/// The source line of every row of a resident store, by the rule of header flags 0x04 and 0x08: a row that stands for lines is on the line that is the sum of the counts before it, and a row that stands for none is on the line of the nearest counting row before it, or on line 0 when there is none.
pub fn source_lines(rows: &[Row]) -> Vec<u32> {
    let mut lines = Vec::new();
    let mut lines_before: u64 = 0;
    let mut current_line: u64 = 0;
    for row in rows {
        if row.source_lines > 0 {
            current_line = lines_before;
            lines_before += u64::from(row.source_lines);
        }
        lines.push(current_line.min(u64::from(u32::MAX)) as u32);
    }
    lines
}

/// Sets every row's `buf_line` to its source line. A resident store calls this once its rows are final, so the neutral form does not depend on the stale value a retained row was first sent with.
pub fn renumber_resident_rows(rows: &mut [Row]) {
    let lines = source_lines(rows);
    for (row, line) in rows.iter_mut().zip(lines) {
        row.buf_line = line;
    }
}

/// The store index a resident scroll anchor names: the first row of the group that holds source line `line`, plus `offset` rows, as long as that row is still on the group's first line.
///
/// A group is a counting row and the rows after it that count for nothing. Line 0's group also holds any rows before the first counting row. Returns `None` when the store has no such line or the offset leaves the group's first line.
pub fn anchor_index(rows: &[Row], line: u32, offset: u32) -> Option<u64> {
    let lines = source_lines(rows);
    let mut lines_before: u64 = 0;
    for (index, row) in rows.iter().enumerate() {
        let count = u64::from(row.source_lines);
        if count > 0 && u64::from(line) < lines_before + count {
            let first_line = lines_before;
            let first_index = if first_line == 0 { 0 } else { index as u64 };
            let anchor = first_index + u64::from(offset);
            if anchor < rows.len() as u64 && u64::from(lines[anchor as usize]) == first_line {
                return Some(anchor);
            }
            return None;
        }
        lines_before += count;
    }
    None
}

/// Whether a resident window is a valid final store. A frame is checked against this for every resident window it leaves committed, after all its commands have been staged.
///
/// For both resident modes:
/// - the window has pane geometry (section 0x08), whose `viewport_total_visual_rows` is the number of rows and whose `viewport_total_lines` is the sum of the rows' source-line counts;
/// - a wrap continuation is never the first row and never directly follows a virtual line or a block decoration;
/// - every hidden range lies inside the store.
///
/// For an unwrapped resident store (`StoreMode::Resident`):
/// - a scroll presentation, if there is one, does not have its wrapped flag set;
/// - when the store has rows, the committed anchor names a row and that row is not hidden. The anchor is the scroll presentation's `anchor_top` and `anchor_visual_row_offset`, or the geometry's `viewport_top` and `viewport_visual_row_offset` when there is no scroll presentation.
///
/// For a wrapped resident store (`StoreMode::ResidentWrapped`):
/// - no row is hidden;
/// - there is a scroll presentation, it is for this window and content epoch, and its wrapped flag is set;
/// - the geometry's `viewport_top` and `viewport_visual_row_offset` equal the scroll presentation's anchor;
/// - the anchor names a row, or the store is empty and the anchor is line 0, offset 0.
pub fn resident_geometry_is_valid(window: &Window) -> bool {
    let Some(geometry) = &window.geometry else {
        return false;
    };
    let rows = &window.rows;
    let row_count = rows.len() as u64;
    let mut line_count: u64 = 0;
    for row in rows {
        line_count += u64::from(row.source_lines);
    }
    if row_count != u64::from(geometry.viewport_total_visual_rows)
        || line_count != u64::from(geometry.viewport_total_lines)
    {
        return false;
    }
    for (index, row) in rows.iter().enumerate() {
        if row.row_type == ROW_WRAP_CONTINUATION {
            if index == 0 {
                return false;
            }
            let before = rows[index - 1].row_type;
            if before == ROW_VIRTUAL_LINE || before == ROW_BLOCK_DECORATION {
                return false;
            }
        }
    }
    for range in &window.hidden_rows {
        if u64::from(range.start_row) + u64::from(range.row_count) > row_count {
            return false;
        }
    }

    match window.mode {
        StoreMode::Windowed => window.hidden_rows.is_empty(),
        StoreMode::Resident => {
            let (line, offset) = match &window.scroll_presentation {
                Some(scroll) => {
                    if scroll.flags & SCROLL_WRAPPED != 0 {
                        return false;
                    }
                    (
                        scroll.anchor_top,
                        u32::from(scroll.anchor_visual_row_offset),
                    )
                }
                None => (geometry.viewport_top, geometry.viewport_visual_row_offset),
            };
            if rows.is_empty() {
                return true;
            }
            match anchor_index(rows, line, offset) {
                Some(anchor) => !is_hidden(&window.hidden_rows, anchor),
                None => false,
            }
        }
        StoreMode::ResidentWrapped => {
            let Some(scroll) = &window.scroll_presentation else {
                return false;
            };
            if !window.hidden_rows.is_empty()
                || scroll.window_id != window.window_id
                || scroll.content_epoch != window.content_epoch
                || scroll.flags & SCROLL_WRAPPED == 0
                || geometry.viewport_top != scroll.anchor_top
                || geometry.viewport_visual_row_offset != u32::from(scroll.anchor_visual_row_offset)
            {
                return false;
            }
            if rows.is_empty() {
                return scroll.anchor_top == 0 && scroll.anchor_visual_row_offset == 0;
            }
            anchor_index(
                rows,
                scroll.anchor_top,
                u32::from(scroll.anchor_visual_row_offset),
            )
            .is_some()
        }
    }
}
