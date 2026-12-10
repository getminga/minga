//! `gui_resident_semantics` (0xA9): the semantics a resident window holds beside its rows, and the rules that pair them with the rows.
//!
//! The rows of a resident window and its semantics are two stores that must describe the same rows when a frame commits. This module holds what one 0xA9 command does to a window's semantics (`apply_semantics`). `crate::reference` holds the pairing: which row commands oblige the frame to carry an 0xA9 for the same window, and the check of the finished state.
//!
//! The reference keeps the header of the semantics (epoch, revisions, row count, boundary row ids), the cursor, cursorline and selection, the guide configuration, and one indent-guide level per row. It does not keep diagnostics or annotations (`README.md`, "Not modelled").

use minga_wire::hand::gui_resident_semantics::{
    AnnotationLayer, CURSOR_ELIGIBLE, DiagnosticLayer, GuiResidentSemantics, ResidentMode,
};

use crate::state::{Semantics, StoreMode, Window};

/// The most rows a semantics store may describe.
pub const MAX_SEMANTIC_ROWS: u32 = 65_536;

/// The semantics `window` holds after `update`, or `None` when the update is invalid, which rejects the frame with `invalid_retained_rows`. `window` is the window as the frame has staged it so far, so its rows are the rows the update must describe.
///
/// For every update:
/// - the window is resident, of either mode, and the update names its content epoch;
/// - `row_count` is the number of rows the window holds, and at most `MAX_SEMANTIC_ROWS`;
/// - `first_row_id` and `last_row_id` are the row ids of the window's first and last rows, neither of them 0, or both are 0 when the window has no rows;
/// - `result_semantic_revision` is greater than 0;
/// - `tab_width` is greater than 0 and `guide_cols` is strictly ascending;
/// - with no rows, the cursor is not eligible and there is no cursorline and no selection; with rows, the cursor row, the cursorline row and both selection rows are inside the store and the selection does not end before it starts.
///
/// A keyframe (mode 0) starts from nothing: `base_semantic_revision` is 0, `target_row_revision` is greater than 0, it has no row splices, it carries exactly one guide replacement, which covers every row, and it replaces the diagnostics and the annotations whole.
///
/// A delta (mode 1) changes the semantics the window holds, so the window must hold some, for the same content epoch. `base_semantic_revision` is the held revision and `result_semantic_revision` is greater. `target_row_revision` is the held row revision, plus 1 when the update has row splices. The splices are in the coordinates of the held rows, strictly ascending, not overlapping, each deleting or inserting something, and they turn the held row count into `row_count`. They delete and insert guide levels as they delete and insert rows.
///
/// Guide replacements, for both modes, are ascending and do not overlap, lie inside the store, and each is covered exactly by its runs, in order with no gap. When the update is applied every row has a guide level: an inserted row that no replacement covers makes the update invalid.
pub fn apply_semantics(window: &Window, update: &GuiResidentSemantics) -> Option<Semantics> {
    let row_count = window.rows.len() as u64;
    if window.mode == StoreMode::Windowed
        || update.content_epoch != window.content_epoch
        || update.row_count > MAX_SEMANTIC_ROWS
        || u64::from(update.row_count) != row_count
        || update.result_semantic_revision == 0
    {
        return None;
    }
    match (window.rows.first(), window.rows.last()) {
        (Some(first), Some(last)) => {
            if first.row_id == 0
                || last.row_id == 0
                || first.row_id != update.first_row_id
                || last.row_id != update.last_row_id
            {
                return None;
            }
        }
        _ => {
            if update.first_row_id != 0 || update.last_row_id != 0 {
                return None;
            }
        }
    }

    let is_keyframe = update.mode == ResidentMode::Keyframe;
    let levels: Vec<Option<u16>> = if is_keyframe {
        if update.base_semantic_revision != 0
            || update.target_row_revision == 0
            || !update.row_splices.is_empty()
        {
            return None;
        }
        vec![None; update.row_count as usize]
    } else {
        let held = window.semantics.as_ref()?;
        let row_revision_step = u32::from(!update.row_splices.is_empty());
        if held.content_epoch != update.content_epoch
            || held.revision != update.base_semantic_revision
            || update.result_semantic_revision <= update.base_semantic_revision
            || held.row_revision.checked_add(row_revision_step) != Some(update.target_row_revision)
        {
            return None;
        }
        held.guide_levels.iter().map(|level| Some(*level)).collect()
    };

    let eligible = update.flags & CURSOR_ELIGIBLE != 0;
    if update.tab_width == 0 {
        return None;
    }
    for pair in update.guide_cols.windows(2) {
        if pair[0] >= pair[1] {
            return None;
        }
    }
    if update.row_count == 0 {
        if eligible || update.cursorline.is_some() || update.selection.is_some() {
            return None;
        }
    } else {
        if update.cursor_row >= update.row_count {
            return None;
        }
        if let Some(cursorline) = &update.cursorline
            && cursorline.row >= update.row_count
        {
            return None;
        }
        if let Some(selection) = &update.selection
            && (selection.start_row >= update.row_count
                || selection.end_row >= update.row_count
                || selection.start_row > selection.end_row)
        {
            return None;
        }
    }

    // The splices, in the coordinates of the rows the semantics described before this update.
    let base_count = levels.len() as u64;
    let mut previous_start: Option<u64> = None;
    let mut previous_end: u64 = 0;
    let mut result: Vec<Option<u16>> = Vec::new();
    let mut copied: u64 = 0;
    for splice in &update.row_splices {
        let start = u64::from(splice.start_row);
        let deleted = u64::from(splice.delete_count);
        let inserted = u64::from(splice.insert_count);
        if start > base_count
            || deleted > base_count - start
            || previous_start.is_some_and(|previous| start <= previous)
            || start < previous_end
            || (deleted == 0 && inserted == 0)
        {
            return None;
        }
        previous_start = Some(start);
        previous_end = start + deleted;
        result.extend_from_slice(&levels[copied as usize..start as usize]);
        if result.len() as u64 + inserted > u64::from(MAX_SEMANTIC_ROWS) {
            return None;
        }
        for _ in 0..inserted {
            result.push(None);
        }
        copied = start + deleted;
    }
    result.extend_from_slice(&levels[copied as usize..]);
    if result.len() as u64 != u64::from(update.row_count) {
        return None;
    }

    if is_keyframe {
        let covers_all = update.guide_replacements.len() == 1
            && update.guide_replacements[0].start_row == 0
            && update.guide_replacements[0].end_row == update.row_count;
        if !covers_all {
            return None;
        }
    }
    let mut previous_end: u32 = 0;
    for replacement in &update.guide_replacements {
        if replacement.start_row < previous_end
            || replacement.start_row > replacement.end_row
            || replacement.end_row > update.row_count
        {
            return None;
        }
        let mut next = replacement.start_row;
        for run in &replacement.runs {
            if run.start_row != next
                || run.end_row <= run.start_row
                || run.end_row > replacement.end_row
            {
                return None;
            }
            for level in &mut result[run.start_row as usize..run.end_row as usize] {
                *level = Some(run.level);
            }
            next = run.end_row;
        }
        if next != replacement.end_row {
            return None;
        }
        previous_end = replacement.end_row;
    }
    let mut guide_levels = Vec::new();
    for level in result {
        guide_levels.push(level?);
    }

    if is_keyframe
        && (update.diagnostics == DiagnosticLayer::Retain
            || update.annotations == AnnotationLayer::Retain)
    {
        return None;
    }

    Some(Semantics {
        content_epoch: update.content_epoch,
        revision: update.result_semantic_revision,
        row_revision: update.target_row_revision,
        row_count: update.row_count,
        first_row_id: update.first_row_id,
        last_row_id: update.last_row_id,
        cursor_eligible: eligible,
        cursor_row: update.cursor_row,
        cursor_col: update.cursor_col,
        cursorline: update.cursorline,
        selection: update.selection,
        tab_width: update.tab_width,
        active_guide_col: update.active_guide_col,
        guide_cols: update.guide_cols.clone(),
        guide_levels,
    })
}

/// Whether the semantics a window holds describe the rows it holds: the same content epoch, the same number of rows, and the same first and last row ids (both 0 for no rows). A window with no semantics passes; a windowed window never has any.
pub fn semantics_fit(window: &Window) -> bool {
    let Some(semantics) = &window.semantics else {
        return true;
    };
    if window.mode == StoreMode::Windowed
        || semantics.content_epoch != window.content_epoch
        || u64::from(semantics.row_count) != window.rows.len() as u64
    {
        return false;
    }
    match (window.rows.first(), window.rows.last()) {
        (Some(first), Some(last)) => {
            first.row_id == semantics.first_row_id && last.row_id == semantics.last_row_id
        }
        _ => semantics.first_row_id == 0 && semantics.last_row_id == 0,
    }
}
