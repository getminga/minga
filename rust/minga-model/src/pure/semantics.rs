//! The checks of one `gui_resident_semantics` (0xA9) that need no store: the scalars, the row splices, the guide replacements, and the diagnostics and annotations layers.
//!
//! The header, cursor, splice and guide rules are the reference model's (`rust/reference/src/semantics.rs`). The diagnostics and annotations rules, which the reference does not model, are the macOS app's (`macos/Packages/MingaProtocol/Sources/MingaProtocol/ResidentRowStore.swift`, `ResidentSemanticStore.applying`, `validateDiagnostics`, `validateAnnotations` and `replaceDiagnosticRanges`), with two checks macOS makes while decoding (`ProtocolDecoder+Editor.swift` line 769): an annotation's kind is 0, 1 or 2, and its text is UTF-8.

use minga_wire::hand::gui_resident_semantics::{
    AnnotationReplacement, CURSOR_ELIGIBLE, DiagnosticReplacement, GuiResidentSemantics,
    GuideReplacement, ResidentAnnotation, ResidentCursorline, ResidentDiagnostic,
    ResidentSelection, RowSplice,
};

use super::text::checked_text;

/// The most rows a semantics store may describe.
pub const MAX_SEMANTIC_ROWS: u32 = 65_536;

/// The highest annotation kind: 0 inline pill, 1 inline text, 2 gutter icon (`GUILineAnnotationKind` on macOS).
pub const MAX_ANNOTATION_KIND: u8 = 2;

/// Whether the update's guide configuration and positions are valid: a tab width above 0, strictly ascending guide columns, and, with rows, a cursor row, cursorline row and selection rows inside them and a selection that does not end before it starts; with no rows, no eligible cursor, cursorline or selection.
pub fn scalars_fit(update: &GuiResidentSemantics) -> bool {
    update.tab_width > 0 && positions_fit(update) && guide_cols_ascend(&update.guide_cols)
}

fn positions_fit(update: &GuiResidentSemantics) -> bool {
    let rows = update.row_count;
    if rows == 0 {
        return update.flags & CURSOR_ELIGIBLE == 0
            && update.cursorline.is_none()
            && update.selection.is_none();
    }
    update.cursor_row < rows
        && cursorline_fits(update.cursorline, rows)
        && selection_fits(update.selection, rows)
}

fn cursorline_fits(cursorline: Option<ResidentCursorline>, rows: u32) -> bool {
    match cursorline {
        Some(cursorline) => cursorline.row < rows,
        None => true,
    }
}

fn selection_fits(selection: Option<ResidentSelection>, rows: u32) -> bool {
    match selection {
        Some(selection) => {
            selection.start_row < rows
                && selection.end_row < rows
                && selection.start_row <= selection.end_row
        }
        None => true,
    }
}

fn guide_cols_ascend(cols: &[u16]) -> bool {
    let mut index = 1;
    while index < cols.len() {
        if cols[index - 1] >= cols[index] {
            return false;
        }
        index += 1;
    }
    true
}

/// Whether the splices turn `base_count` described rows into `row_count`: each is inside the base, strictly after the start and at or after the end of the one before it, and deletes or inserts something, and the store never grows past `MAX_SEMANTIC_ROWS`.
///
/// The rows after the last splice are compared as `row_count - result` rather than added to `result`, so no sum can wrap however large `base_count` is.
pub fn semantic_splices_fit(base_count: u64, splices: &[RowSplice], row_count: u32) -> bool {
    match semantic_splice_walk(base_count, splices) {
        Some((result, copied)) => {
            let rows = row_count as u64;
            copied <= base_count && result <= rows && base_count - copied == rows - result
        }
        None => false,
    }
}

/// Walks the splices in order and returns the rows they leave up to the end of the last one, and the base rows that end covers, or `None` when one does not fit. `copied` is the end of the splice before, in base rows, so it is also where the next splice may start at the earliest.
fn semantic_splice_walk(base_count: u64, splices: &[RowSplice]) -> Option<(u64, u64)> {
    let mut previous_start: u64 = 0;
    let mut copied: u64 = 0;
    let mut result: u64 = 0;
    let mut index = 0;
    while index < splices.len() {
        let start = splices[index].start_row as u64;
        let deleted = splices[index].delete_count as u64;
        let inserted = splices[index].insert_count as u64;
        if start > base_count
            || deleted > base_count - start
            || (index > 0 && start <= previous_start)
            || start < copied
            || (deleted == 0 && inserted == 0)
            || result + (start - copied) + inserted > MAX_SEMANTIC_ROWS as u64
        {
            return None;
        }
        previous_start = start;
        result = result + (start - copied) + inserted;
        copied = start + deleted;
        index += 1;
    }
    Some((result, copied))
}

/// Whether the guide replacements are valid for `row_count` rows: ascending and apart, each inside the store and covered exactly by its runs in order. A keyframe carries exactly one, which covers every row.
pub fn guide_replacements_fit(
    replacements: &[GuideReplacement],
    row_count: u32,
    keyframe: bool,
) -> bool {
    if keyframe
        && !(replacements.len() == 1
            && replacements[0].start_row == 0
            && replacements[0].end_row == row_count)
    {
        return false;
    }
    let mut previous_end: u32 = 0;
    let mut index = 0;
    while index < replacements.len() {
        if !replacement_fits(&replacements[index], previous_end, row_count) {
            return false;
        }
        previous_end = replacements[index].end_row;
        index += 1;
    }
    true
}

fn replacement_fits(replacement: &GuideReplacement, previous_end: u32, row_count: u32) -> bool {
    replacement.start_row >= previous_end
        && replacement.start_row <= replacement.end_row
        && replacement.end_row <= row_count
        && runs_cover(replacement)
}

fn runs_cover(replacement: &GuideReplacement) -> bool {
    let runs = &replacement.runs;
    let mut next = replacement.start_row;
    let mut index = 0;
    while index < runs.len() {
        if runs[index].start_row != next
            || runs[index].end_row <= runs[index].start_row
            || runs[index].end_row > replacement.end_row
        {
            return false;
        }
        next = runs[index].end_row;
        index += 1;
    }
    next == replacement.end_row
}

/// Whether every row in `inserted` (ascending, apart, as `start..end`) is covered by a guide replacement, so every row of the store has a guide level. `replacements` have passed `guide_replacements_fit`.
pub fn inserted_rows_covered(inserted: &[(u64, u64)], replacements: &[GuideReplacement]) -> bool {
    let mut gap = 0;
    let mut replacement = 0;
    let mut covered_to: u64 = 0;
    while gap < inserted.len() {
        let (start, end) = inserted[gap];
        let next = if covered_to > start {
            covered_to
        } else {
            start
        };
        if next >= end {
            gap += 1;
        } else if replacement < replacements.len()
            && (replacements[replacement].end_row as u64) <= next
        {
            replacement += 1;
        } else if replacement < replacements.len()
            && (replacements[replacement].start_row as u64) <= next
        {
            covered_to = replacements[replacement].end_row as u64;
        } else {
            return false;
        }
    }
    true
}

/// Whether one diagnostic lies inside `row_count` rows and does not end before it starts.
pub fn diagnostic_fits(diagnostic: &ResidentDiagnostic, row_count: u32) -> bool {
    diagnostic.start_row < row_count
        && diagnostic.end_row < row_count
        && diagnostic.start_row <= diagnostic.end_row
        && (diagnostic.start_row != diagnostic.end_row
            || diagnostic.start_col <= diagnostic.end_col)
}

/// Whether every diagnostic of a whole replacement fits `row_count` rows.
pub fn diagnostics_fit(diagnostics: &[ResidentDiagnostic], row_count: u32) -> bool {
    let mut index = 0;
    while index < diagnostics.len() {
        if !diagnostic_fits(&diagnostics[index], row_count) {
            return false;
        }
        index += 1;
    }
    true
}

/// Whether range replacements of the diagnostics are valid: each range is inside the store and starts at or after the end of the one before it, and each diagnostic fits the store and starts inside its range.
pub fn diagnostic_replacements_fit(replacements: &[DiagnosticReplacement], row_count: u32) -> bool {
    let mut previous_end: u32 = 0;
    let mut index = 0;
    while index < replacements.len() {
        let replacement = &replacements[index];
        if replacement.start_row > replacement.end_row
            || replacement.end_row > row_count
            || (index > 0 && replacement.start_row < previous_end)
            || !diagnostics_start_inside(replacement, row_count)
        {
            return false;
        }
        previous_end = replacement.end_row;
        index += 1;
    }
    true
}

fn diagnostics_start_inside(replacement: &DiagnosticReplacement, row_count: u32) -> bool {
    let diagnostics = &replacement.diagnostics;
    let mut index = 0;
    while index < diagnostics.len() {
        let start = diagnostics[index].start_row;
        if !diagnostic_fits(&diagnostics[index], row_count)
            || start < replacement.start_row
            || start >= replacement.end_row
        {
            return false;
        }
        index += 1;
    }
    true
}

/// Whether one annotation is on a row in `start..end`, has a known kind, and has UTF-8 text.
pub fn annotation_fits(annotation: &ResidentAnnotation, start: u32, end: u32) -> bool {
    annotation.row >= start
        && annotation.row < end
        && annotation.kind <= MAX_ANNOTATION_KIND
        && checked_text(&annotation.text).is_some()
}

/// Whether every annotation fits `start..end`.
pub fn annotations_fit(annotations: &[ResidentAnnotation], start: u32, end: u32) -> bool {
    let mut index = 0;
    while index < annotations.len() {
        if !annotation_fits(&annotations[index], start, end) {
            return false;
        }
        index += 1;
    }
    true
}

/// Whether range replacements of the annotations are valid: each range is inside the store and starts at or after the end of the one before it, and its annotations fit it.
pub fn annotation_replacements_fit(replacements: &[AnnotationReplacement], row_count: u32) -> bool {
    let mut previous_end: u32 = 0;
    let mut index = 0;
    while index < replacements.len() {
        let replacement = &replacements[index];
        if replacement.start_row < previous_end
            || replacement.start_row > replacement.end_row
            || replacement.end_row > row_count
            || !annotations_fit(
                &replacement.annotations,
                replacement.start_row,
                replacement.end_row,
            )
        {
            return false;
        }
        previous_end = replacement.end_row;
        index += 1;
    }
    true
}

/// The new last row of a diagnostic that starts before a splice at `start` and ends at or after it, when the splice deletes `deleted` rows and inserts `inserted`. A diagnostic that ends after the deleted rows moves with the rows after them; one that ends inside them ends at the last inserted row, or at the row before the splice when nothing is inserted. `start` is above 0 because the diagnostic starts before it.
///
/// `None` when the new end is not a `u64`: past `u64::MAX`, or before row 0 for a splice at row 0. Neither happens for a diagnostic of a store, whose rows are far fewer.
pub fn spliced_diagnostic_end(end: u64, start: u64, deleted: u64, inserted: u64) -> Option<u64> {
    if deleted == 0 || (end >= start && end - start >= deleted) {
        let kept = end - deleted;
        if inserted > u64::MAX - kept {
            None
        } else {
            Some(kept + inserted)
        }
    } else if inserted > 0 {
        if inserted - 1 > u64::MAX - start {
            None
        } else {
            Some(start + (inserted - 1))
        }
    } else if start > 0 {
        Some(start - 1)
    } else {
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use minga_wire::hand::gui_resident_semantics::GuideRun;

    fn replacement(start_row: u32, end_row: u32) -> GuideReplacement {
        GuideReplacement {
            start_row,
            end_row,
            runs: if start_row < end_row {
                vec![GuideRun {
                    start_row,
                    end_row,
                    level: 0,
                }]
            } else {
                Vec::new()
            },
        }
    }

    #[test]
    fn inserted_rows_need_a_replacement() {
        let replacements = [replacement(2, 4), replacement(4, 6), replacement(8, 9)];
        assert!(inserted_rows_covered(&[(2, 6), (8, 9)], &replacements));
        assert!(inserted_rows_covered(&[(3, 3)], &[]));
        assert!(!inserted_rows_covered(&[(2, 7)], &replacements));
        assert!(!inserted_rows_covered(&[(1, 3)], &replacements));
        assert!(!inserted_rows_covered(&[(7, 8)], &replacements));
    }

    #[test]
    fn splices_must_add_up() {
        let splice = |start_row, delete_count, insert_count| RowSplice {
            start_row,
            delete_count,
            insert_count,
        };
        assert!(semantic_splices_fit(
            4,
            &[splice(1, 1, 2), splice(3, 0, 1)],
            6
        ));
        assert!(!semantic_splices_fit(4, &[splice(1, 0, 0)], 4));
        assert!(!semantic_splices_fit(
            4,
            &[splice(2, 1, 0), splice(2, 0, 1)],
            4
        ));
        assert!(!semantic_splices_fit(4, &[splice(5, 0, 1)], 5));
        assert!(!semantic_splices_fit(0, &[splice(0, 0, 65_537)], 65_537));
    }

    /// A base of `u64::MAX` rows used to overflow adding the rows after the last splice to the rows before it; it now does not fit.
    #[test]
    fn a_base_whose_row_total_overflows_does_not_fit() {
        let splice = RowSplice {
            start_row: 0,
            delete_count: 0,
            insert_count: 1,
        };
        assert!(!semantic_splices_fit(u64::MAX, &[splice], u32::MAX));
        assert!(!semantic_splices_fit(u64::MAX, &[], u32::MAX));
    }

    #[test]
    fn a_diagnostic_that_crosses_a_splice_keeps_inside_the_rows() {
        // Rows 3..5 deleted, 2 inserted: an end after them moves, one inside them ends on the last inserted row.
        assert_eq!(spliced_diagnostic_end(9, 3, 2, 2), Some(9));
        assert_eq!(spliced_diagnostic_end(4, 3, 2, 2), Some(4));
        assert_eq!(spliced_diagnostic_end(4, 3, 2, 0), Some(2));
        assert_eq!(spliced_diagnostic_end(3, 3, 0, 4), Some(7));
    }

    /// An end past `u64::MAX` used to overflow the addition, and a splice at row 0 that inserts nothing used to underflow `start - 1`; both are now refused.
    #[test]
    fn a_diagnostic_end_that_is_not_a_row_is_refused() {
        assert_eq!(spliced_diagnostic_end(u64::MAX, 3, 2, 3), None);
        assert_eq!(spliced_diagnostic_end(u64::MAX, u64::MAX, 0, 1), None);
        assert_eq!(spliced_diagnostic_end(4, u64::MAX, 2, 2), None);
        assert_eq!(spliced_diagnostic_end(0, 0, 1, 0), None);
        assert_eq!(spliced_diagnostic_end(u64::MAX, 3, 2, 2), Some(u64::MAX));
        assert_eq!(spliced_diagnostic_end(4, u64::MAX, 2, 1), Some(u64::MAX));
    }
}
