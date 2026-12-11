//! The rules for a window's rows that need no store: what a row may be in each store mode, how a list of splices must fit its base, and the hidden-row ranges. `crate::store` applies them to the `imbl` rows; the rules are the reference model's (`rust/reference/src/rows.rs`).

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

/// How a window's rows relate to the document (`docs/GUI_PROTOCOL.md`, the `gui_window_content` header flags).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum StoreMode {
    /// The rows are the viewport and its overscan, and each carries its own buffer line.
    #[default]
    Windowed,
    /// The rows are the whole unwrapped document (header flag 0x04).
    Resident,
    /// The rows are the whole wrapped document (header flag 0x08).
    ResidentWrapped,
}

/// Whether `source_lines` is valid for `row_type`: 1 for normal rows, 1 to `MAX_FOLD_SOURCE_LINES` for fold headers, and 0 for the rest.
fn row_lines_fit(row_type: u8, source_lines: u32) -> bool {
    match row_type {
        ROW_NORMAL => source_lines == 1,
        ROW_FOLD_START => source_lines >= 1 && source_lines <= MAX_FOLD_SOURCE_LINES,
        ROW_VIRTUAL_LINE | ROW_BLOCK_DECORATION | ROW_WRAP_CONTINUATION => source_lines == 0,
        _ => false,
    }
}

/// Whether a row of `row_type` that stands for `source_lines` lines may be in a store of `mode`: a normal row stands for 1 line, a fold header for 1 to `MAX_FOLD_SOURCE_LINES`, and the other types for none; an unwrapped resident store has no wrap continuation and no fold header of more than one line.
pub fn row_fits(row_type: u8, source_lines: u32, mode: StoreMode) -> bool {
    let lines_fit = row_lines_fit(row_type, source_lines);
    match mode {
        StoreMode::Resident => {
            if !lines_fit || row_type == ROW_WRAP_CONTINUATION {
                return false;
            }
            if row_type == ROW_FOLD_START {
                return row_lines_fit(ROW_NORMAL, source_lines);
            }
            true
        }
        _ => lines_fit,
    }
}

/// Whether a row of `row_type` is a wrap continuation in a place a resident store forbids: first, or directly after a virtual line or a block decoration. `previous` is the type of the row before it, `None` for the first row.
pub fn continuation_is_misplaced(previous: Option<u8>, row_type: u8) -> bool {
    if row_type != ROW_WRAP_CONTINUATION {
        return false;
    }
    match previous {
        None => true,
        Some(before) => before == ROW_VIRTUAL_LINE || before == ROW_BLOCK_DECORATION,
    }
}

/// A run of store rows a closed fold hides.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct HiddenRange {
    pub start_row: u32,
    pub row_count: u32,
}

/// Whether a hidden-row list is well formed on its own: every range hides at least one row, row 0 is never hidden, and each range starts after the end of the one before it.
pub fn hidden_ranges_are_well_formed(ranges: &[HiddenRange]) -> bool {
    let mut previous_end: u64 = 0;
    let mut index = 0;
    while index < ranges.len() {
        let start = ranges[index].start_row as u64;
        if ranges[index].row_count == 0 || start == 0 || start <= previous_end {
            return false;
        }
        previous_end = start + ranges[index].row_count as u64;
        index += 1;
    }
    true
}

/// Whether every hidden range lies inside a store of `row_count` rows.
pub fn hidden_ranges_fit(ranges: &[HiddenRange], row_count: u64) -> bool {
    let mut index = 0;
    while index < ranges.len() {
        if ranges[index].start_row as u64 + ranges[index].row_count as u64 > row_count {
            return false;
        }
        index += 1;
    }
    true
}

/// Whether store row `row` is hidden.
pub fn is_hidden(ranges: &[HiddenRange], row: u64) -> bool {
    let mut index = 0;
    while index < ranges.len() {
        let start = ranges[index].start_row as u64;
        if row >= start && row < start + ranges[index].row_count as u64 {
            return true;
        }
        index += 1;
    }
    false
}

/// One splice of `gui_window_rows_delta` section 0x0B, as counts: it deletes `delete` base rows from `start` and inserts `insert` rows.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct SpliceShape {
    pub start: u32,
    pub delete: u32,
    pub insert: u64,
}

/// Whether a list of splices fits a base of `base_len` rows: `base_row_count` is the base's length, each splice deletes rows that exist, each starts after the start and at or after the end of the one before it, and the base less every deletion plus every insertion is `result_row_count`. All coordinates are base coordinates.
///
/// No sum can wrap: the result is compared as `result_row_count - added` rather than `base_len - deleted + added`, and insertions whose total does not fit a `u64` do not fit.
pub fn splices_fit(
    base_len: u64,
    base_row_count: u32,
    result_row_count: u32,
    splices: &[SpliceShape],
) -> bool {
    if base_row_count as u64 != base_len {
        return false;
    }
    match splice_totals(base_len, splices) {
        Some((deleted, added)) => {
            let result = result_row_count as u64;
            deleted <= base_len && added <= result && base_len - deleted == result - added
        }
        None => false,
    }
}

/// The rows the splices delete and add in all, or `None` when one is out of range or out of order, or the insertions add up to more than a `u64` holds. The deletions never exceed `base_len`, because the deleted ranges are inside the base and do not overlap.
fn splice_totals(base_len: u64, splices: &[SpliceShape]) -> Option<(u64, u64)> {
    let mut previous_start: u64 = 0;
    let mut previous_end: u64 = 0;
    let mut deleted: u64 = 0;
    let mut added: u64 = 0;
    let mut index = 0;
    while index < splices.len() {
        let start = splices[index].start as u64;
        let end = start + splices[index].delete as u64;
        if end > base_len
            || (index > 0 && (start <= previous_start || start < previous_end))
            || splices[index].insert > u64::MAX - added
        {
            return None;
        }
        previous_start = start;
        previous_end = end;
        deleted += splices[index].delete as u64;
        added += splices[index].insert;
        index += 1;
    }
    Some((deleted, added))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn shape(start: u32, delete: u32, insert: u64) -> SpliceShape {
        SpliceShape {
            start,
            delete,
            insert,
        }
    }

    #[test]
    fn splices_must_be_ordered_apart_and_add_up() {
        assert!(splices_fit(5, 5, 6, &[shape(0, 1, 1), shape(1, 0, 1)]));
        assert!(!splices_fit(5, 4, 5, &[]));
        assert!(!splices_fit(5, 5, 5, &[shape(1, 1, 1), shape(1, 0, 0)]));
        assert!(!splices_fit(5, 5, 5, &[shape(0, 2, 2), shape(1, 1, 1)]));
        assert!(!splices_fit(5, 5, 4, &[shape(4, 2, 1)]));
        assert!(!splices_fit(5, 5, 7, &[shape(0, 1, 1)]));
    }

    /// Insertions that add up past `u64::MAX` used to overflow `added`, and an insertion near it used to overflow `base_len - deleted + added`; both now do not fit.
    #[test]
    fn splices_whose_totals_overflow_do_not_fit() {
        assert!(!splices_fit(
            5,
            5,
            5,
            &[shape(0, 0, u64::MAX), shape(1, 0, 1)]
        ));
        assert!(!splices_fit(5, 5, 4, &[shape(0, 1, u64::MAX)]));
        assert!(!splices_fit(
            u32::MAX as u64,
            u32::MAX,
            u32::MAX,
            &[shape(0, 0, u64::MAX)]
        ));
    }

    #[test]
    fn rows_fit_their_store() {
        assert!(row_fits(ROW_FOLD_START, 3, StoreMode::ResidentWrapped));
        assert!(!row_fits(ROW_FOLD_START, 3, StoreMode::Resident));
        assert!(!row_fits(ROW_WRAP_CONTINUATION, 0, StoreMode::Resident));
        assert!(!row_fits(ROW_NORMAL, 0, StoreMode::Windowed));
        assert!(!row_fits(9, 1, StoreMode::Windowed));
    }

    #[test]
    fn hidden_ranges() {
        let ranges = [
            HiddenRange {
                start_row: 1,
                row_count: 2,
            },
            HiddenRange {
                start_row: 4,
                row_count: 1,
            },
        ];
        assert!(hidden_ranges_are_well_formed(&ranges));
        assert!(hidden_ranges_fit(&ranges, 5));
        assert!(!hidden_ranges_fit(&ranges, 4));
        assert!(is_hidden(&ranges, 2) && !is_hidden(&ranges, 3));
        let touching = [
            ranges[0],
            HiddenRange {
                start_row: 3,
                ..ranges[1]
            },
        ];
        assert!(!hidden_ranges_are_well_formed(&touching));
    }
}
