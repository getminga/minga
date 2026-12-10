//! The semantics a resident window holds beside its rows (`gui_resident_semantics`, 0xA9): its header, cursor, cursorline, selection and guide configuration, and three per-row stores, one indent-guide level, the diagnostics that start on the row and the annotations on the row.
//!
//! The per-row stores are `imbl::Vector`s indexed by row, so a row splice is a vector splice: the entries after it move with their rows, and nothing is renumbered. A diagnostic is kept on its first row with the number of rows it spans, so moving it is free too. The one thing a splice must look for is a diagnostic that starts before it and reaches into it; the store keeps an upper bound on how many rows any diagnostic spans, and looks back no further than that.

use std::sync::Arc;

use imbl::Vector;
use minga_wire::hand::gui_resident_semantics::{
    AnnotationLayer, CURSOR_ELIGIBLE, DiagnosticLayer, GuiResidentSemantics, ResidentAnnotation,
    ResidentCursorline, ResidentDiagnostic, ResidentMode, ResidentSelection, Severity,
};

use crate::pure::rows::StoreMode;
use crate::pure::semantics::{
    MAX_SEMANTIC_ROWS, annotation_replacements_fit, annotations_fit, diagnostic_replacements_fit,
    diagnostics_fit, guide_replacements_fit, inserted_rows_covered, scalars_fit,
    semantic_splices_fit, spliced_diagnostic_end,
};
use crate::pure::seq::splice;
use crate::pure::text::text_or_empty;
use crate::store::RowStore;

/// One diagnostic, kept on its first row.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct StoredDiagnostic {
    pub start_col: u16,
    /// How many rows after its first row the diagnostic ends.
    pub end_row_offset: u32,
    pub end_col: u16,
    pub severity: Severity,
}

/// One annotation on a row, with checked text.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Annotation {
    /// 0 inline pill, 1 inline text, 2 gutter icon.
    pub kind: u8,
    pub fg: u32,
    pub bg: u32,
    pub text: Box<str>,
}

type Diagnostics = Option<Arc<[StoredDiagnostic]>>;
type Annotations = Option<Arc<[Annotation]>>;

/// What the last `gui_resident_semantics` left for one resident window.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ResidentSemantics {
    content_epoch: u32,
    revision: u32,
    row_revision: u32,
    row_count: u32,
    first_row_id: u64,
    last_row_id: u64,
    cursor_eligible: bool,
    cursor_row: u32,
    cursor_col: u16,
    cursorline: Option<ResidentCursorline>,
    selection: Option<ResidentSelection>,
    tab_width: u8,
    active_guide_col: u16,
    guide_cols: Arc<[u16]>,
    guide_levels: Vector<u16>,
    diagnostics: Vector<Diagnostics>,
    annotations: Vector<Annotations>,
    /// No diagnostic spans more rows after its first than this.
    max_diagnostic_offset: u32,
}

impl ResidentSemantics {
    pub fn content_epoch(&self) -> u32 {
        self.content_epoch
    }

    /// `result_semantic_revision` of the last update.
    pub fn revision(&self) -> u32 {
        self.revision
    }

    /// `target_row_revision` of the last update.
    pub fn row_revision(&self) -> u32 {
        self.row_revision
    }

    pub fn row_count(&self) -> u32 {
        self.row_count
    }

    pub fn first_row_id(&self) -> u64 {
        self.first_row_id
    }

    pub fn last_row_id(&self) -> u64 {
        self.last_row_id
    }

    pub fn cursor_eligible(&self) -> bool {
        self.cursor_eligible
    }

    pub fn cursor_row(&self) -> u32 {
        self.cursor_row
    }

    pub fn cursor_col(&self) -> u16 {
        self.cursor_col
    }

    pub fn cursorline(&self) -> Option<ResidentCursorline> {
        self.cursorline
    }

    pub fn selection(&self) -> Option<ResidentSelection> {
        self.selection
    }

    pub fn tab_width(&self) -> u8 {
        self.tab_width
    }

    pub fn active_guide_col(&self) -> u16 {
        self.active_guide_col
    }

    pub fn guide_cols(&self) -> &[u16] {
        &self.guide_cols
    }

    /// The indent-guide level of every row, by store index.
    pub fn guide_levels(&self) -> &Vector<u16> {
        &self.guide_levels
    }

    /// The diagnostics whose first row is `row`, in the order they were sent, with their rows in store coordinates.
    pub fn diagnostics_starting_at(&self, row: u32) -> Vec<ResidentDiagnostic> {
        match self.diagnostics.get(row as usize) {
            Some(Some(values)) => values
                .iter()
                .map(|value| ResidentDiagnostic {
                    start_row: row,
                    start_col: value.start_col,
                    end_row: row + value.end_row_offset,
                    end_col: value.end_col,
                    severity: value.severity,
                })
                .collect(),
            _ => Vec::new(),
        }
    }

    /// Every diagnostic that covers `row`, by first row and then in the order sent. Looks back at most as far as the longest diagnostic reaches.
    pub fn diagnostics_covering(&self, row: u32) -> Vec<ResidentDiagnostic> {
        let first = row.saturating_sub(self.max_diagnostic_offset);
        let mut covering = Vec::new();
        for start in first..=row {
            for diagnostic in self.diagnostics_starting_at(start) {
                if diagnostic.end_row >= row {
                    covering.push(diagnostic);
                }
            }
        }
        covering
    }

    /// The annotations on `row`, in the order sent.
    pub fn annotations_at(&self, row: u32) -> &[Annotation] {
        match self.annotations.get(row as usize) {
            Some(Some(values)) => values,
            _ => &[],
        }
    }
}

/// The semantics a resident window holds after `update`, or `None` when the update is invalid, which rejects the frame with `invalid_retained_rows`.
///
/// `mode`, `content_epoch` and `rows` are the window as the frame has staged it so far, and `held` the semantics it holds. The rules are `rust/reference/src/semantics.rs` (`apply_semantics`) for everything the reference models, and `ResidentSemanticStore.applying` on macOS for the diagnostics and annotations: a whole replacement must lie inside the rows, a range replacement must be ordered and inside the rows with every entry inside its range, retained entries move with their rows when rows are spliced, and a keyframe replaces both layers.
pub fn apply_semantics(
    mode: StoreMode,
    content_epoch: u32,
    rows: &RowStore,
    held: Option<&ResidentSemantics>,
    update: &GuiResidentSemantics,
) -> Option<ResidentSemantics> {
    let row_count = rows.len() as u64;
    if mode == StoreMode::Windowed
        || update.content_epoch != content_epoch
        || update.row_count > MAX_SEMANTIC_ROWS
        || u64::from(update.row_count) != row_count
        || update.result_semantic_revision == 0
        || !boundary_fits(rows, update)
    {
        return None;
    }
    let keyframe = update.mode == ResidentMode::Keyframe;
    let base = if keyframe {
        if update.base_semantic_revision != 0
            || update.target_row_revision == 0
            || !update.row_splices.is_empty()
        {
            return None;
        }
        Layers::empty(update.row_count)
    } else {
        let held = held?;
        let step = u32::from(!update.row_splices.is_empty());
        if held.content_epoch != update.content_epoch
            || held.revision != update.base_semantic_revision
            || update.result_semantic_revision <= update.base_semantic_revision
            || held.row_revision.checked_add(step) != Some(update.target_row_revision)
        {
            return None;
        }
        Layers::of(held)
    };
    if !scalars_fit(update)
        || !semantic_splices_fit(
            base.levels.len() as u64,
            &update.row_splices,
            update.row_count,
        )
        || !guide_replacements_fit(&update.guide_replacements, update.row_count, keyframe)
    {
        return None;
    }
    let (mut layers, inserted) = base.spliced(update)?;
    if !keyframe && !inserted_rows_covered(&inserted, &update.guide_replacements) {
        return None;
    }
    layers.replace_guides(update);
    layers.update_diagnostics(&update.diagnostics, update.row_count, keyframe)?;
    layers.update_annotations(&update.annotations, update.row_count, keyframe)?;

    Some(ResidentSemantics {
        content_epoch: update.content_epoch,
        revision: update.result_semantic_revision,
        row_revision: update.target_row_revision,
        row_count: update.row_count,
        first_row_id: update.first_row_id,
        last_row_id: update.last_row_id,
        cursor_eligible: update.flags & CURSOR_ELIGIBLE != 0,
        cursor_row: update.cursor_row,
        cursor_col: update.cursor_col,
        cursorline: update.cursorline,
        selection: update.selection,
        tab_width: update.tab_width,
        active_guide_col: update.active_guide_col,
        guide_cols: update.guide_cols.as_slice().into(),
        guide_levels: layers.levels,
        diagnostics: layers.diagnostics,
        annotations: layers.annotations,
        max_diagnostic_offset: layers.max_diagnostic_offset,
    })
}

/// Whether `first_row_id` and `last_row_id` are the ids of the window's first and last rows, neither 0, or both 0 when it has no rows.
fn boundary_fits(rows: &RowStore, update: &GuiResidentSemantics) -> bool {
    match (rows.rows().front(), rows.rows().back()) {
        (Some(first), Some(last)) => {
            first.row_id() != 0
                && last.row_id() != 0
                && first.row_id() == update.first_row_id
                && last.row_id() == update.last_row_id
        }
        _ => update.first_row_id == 0 && update.last_row_id == 0,
    }
}

/// Whether the semantics a window holds describe the rows it holds: the same content epoch, row count, and first and last row ids.
pub fn semantics_fit(semantics: &ResidentSemantics, content_epoch: u32, rows: &RowStore) -> bool {
    if semantics.content_epoch != content_epoch
        || u64::from(semantics.row_count) != rows.len() as u64
    {
        return false;
    }
    match (rows.rows().front(), rows.rows().back()) {
        (Some(first), Some(last)) => {
            first.row_id() == semantics.first_row_id && last.row_id() == semantics.last_row_id
        }
        _ => semantics.first_row_id == 0 && semantics.last_row_id == 0,
    }
}

/// The three per-row stores while an update is applied.
struct Layers {
    levels: Vector<u16>,
    diagnostics: Vector<Diagnostics>,
    annotations: Vector<Annotations>,
    max_diagnostic_offset: u32,
}

impl Layers {
    fn empty(row_count: u32) -> Layers {
        let count = row_count as usize;
        Layers {
            levels: Vector::from(vec![0; count]),
            diagnostics: Vector::from(vec![None; count]),
            annotations: Vector::from(vec![None; count]),
            max_diagnostic_offset: 0,
        }
    }

    fn of(held: &ResidentSemantics) -> Layers {
        Layers {
            levels: held.guide_levels.clone(),
            diagnostics: held.diagnostics.clone(),
            annotations: held.annotations.clone(),
            max_diagnostic_offset: held.max_diagnostic_offset,
        }
    }

    /// Applies the update's row splices to all three stores, in the coordinates the splices before each left, and returns the rows they inserted as `start..end` in the final coordinates. Inserted rows have no guide level until a replacement covers them.
    fn spliced(mut self, update: &GuiResidentSemantics) -> Option<(Layers, Vec<(u64, u64)>)> {
        let mut inserted = Vec::with_capacity(update.row_splices.len());
        let mut offset: i64 = 0;
        for wire in &update.row_splices {
            let start = (i64::from(wire.start_row) + offset) as usize;
            let deleted = wire.delete_count as usize;
            let count = wire.insert_count as usize;
            self.move_crossing_diagnostics(start as u64, deleted as u64, count as u64);
            self.levels = splice(self.levels, start, deleted, Vector::from(vec![0; count]))?.0;
            self.diagnostics = splice(
                self.diagnostics,
                start,
                deleted,
                Vector::from(vec![None; count]),
            )?
            .0;
            self.annotations = splice(
                self.annotations,
                start,
                deleted,
                Vector::from(vec![None; count]),
            )?
            .0;
            inserted.push((start as u64, (start + count) as u64));
            offset += count as i64 - deleted as i64;
        }
        Some((self, inserted))
    }

    /// Ends of diagnostics that start before a splice at `start` and reach it, moved by `spliced_diagnostic_end`. Only rows within the longest diagnostic's reach of the splice are read.
    fn move_crossing_diagnostics(&mut self, start: u64, deleted: u64, inserted: u64) {
        let first = start.saturating_sub(u64::from(self.max_diagnostic_offset));
        for row in first..start {
            let Some(Some(values)) = self.diagnostics.get(row as usize) else {
                continue;
            };
            if !values
                .iter()
                .any(|value| row + u64::from(value.end_row_offset) >= start)
            {
                continue;
            }
            let moved: Vec<StoredDiagnostic> = values
                .iter()
                .map(|value| {
                    let end = row + u64::from(value.end_row_offset);
                    if end < start {
                        return *value;
                    }
                    // A store's rows are far fewer than `u64::MAX` and `start` is above `row`, so the new end is always a row; `end` is a fallback that is never taken.
                    let moved =
                        spliced_diagnostic_end(end, start, deleted, inserted).unwrap_or(end);
                    let offset = moved - row;
                    let offset = u32::try_from(offset).unwrap_or(u32::MAX);
                    self.max_diagnostic_offset = self.max_diagnostic_offset.max(offset);
                    StoredDiagnostic {
                        end_row_offset: offset,
                        ..*value
                    }
                })
                .collect();
            self.diagnostics.set(row as usize, Some(moved.into()));
        }
    }

    /// Sets the guide level of every row each replacement covers. The replacements have passed `guide_replacements_fit`.
    fn replace_guides(&mut self, update: &GuiResidentSemantics) {
        for replacement in &update.guide_replacements {
            for run in &replacement.runs {
                for row in run.start_row..run.end_row {
                    self.levels.set(row as usize, run.level);
                }
            }
        }
    }

    fn update_diagnostics(
        &mut self,
        layer: &DiagnosticLayer,
        row_count: u32,
        keyframe: bool,
    ) -> Option<()> {
        match layer {
            DiagnosticLayer::Retain => {
                if keyframe {
                    return None;
                }
            }
            DiagnosticLayer::Replace(values) => {
                if !diagnostics_fit(values, row_count) {
                    return None;
                }
                self.diagnostics = Vector::from(vec![None; row_count as usize]);
                self.max_diagnostic_offset = 0;
                self.put_diagnostics(values);
            }
            DiagnosticLayer::ReplaceRanges(replacements) => {
                if !diagnostic_replacements_fit(replacements, row_count) {
                    return None;
                }
                for replacement in replacements {
                    for row in replacement.start_row..replacement.end_row {
                        self.diagnostics.set(row as usize, None);
                    }
                    self.put_diagnostics(&replacement.diagnostics);
                }
            }
        }
        Some(())
    }

    /// Adds `values` to the rows they start on, after the ones a row already has, keeping the order they were sent in.
    fn put_diagnostics(&mut self, values: &[ResidentDiagnostic]) {
        let mut sorted: Vec<(u32, StoredDiagnostic)> = Vec::with_capacity(values.len());
        for value in values {
            let offset = value.end_row - value.start_row;
            self.max_diagnostic_offset = self.max_diagnostic_offset.max(offset);
            sorted.push((
                value.start_row,
                StoredDiagnostic {
                    start_col: value.start_col,
                    end_row_offset: offset,
                    end_col: value.end_col,
                    severity: value.severity,
                },
            ));
        }
        // Stable, so the values of one row stay in the order sent.
        sorted.sort_by_key(|(row, _)| *row);
        for group in sorted.chunk_by(|a, b| a.0 == b.0) {
            let row = group[0].0 as usize;
            let mut all: Vec<StoredDiagnostic> = match self.diagnostics.get(row) {
                Some(Some(existing)) => existing.to_vec(),
                _ => Vec::new(),
            };
            all.extend(group.iter().map(|(_, value)| *value));
            self.diagnostics.set(row, Some(all.into()));
        }
    }

    fn update_annotations(
        &mut self,
        layer: &AnnotationLayer,
        row_count: u32,
        keyframe: bool,
    ) -> Option<()> {
        match layer {
            AnnotationLayer::Retain => {
                if keyframe {
                    return None;
                }
            }
            AnnotationLayer::Replace(values) => {
                if !annotations_fit(values, 0, row_count) {
                    return None;
                }
                self.annotations = Vector::from(vec![None; row_count as usize]);
                self.put_annotations(values);
            }
            AnnotationLayer::ReplaceRanges(replacements) => {
                if !annotation_replacements_fit(replacements, row_count) {
                    return None;
                }
                for replacement in replacements {
                    for row in replacement.start_row..replacement.end_row {
                        self.annotations.set(row as usize, None);
                    }
                    self.put_annotations(&replacement.annotations);
                }
            }
        }
        Some(())
    }

    /// Adds `values` to their rows, after the ones a row already has, keeping the order they were sent in. Their text has passed `annotations_fit`, so it is UTF-8.
    fn put_annotations(&mut self, values: &[ResidentAnnotation]) {
        let mut sorted: Vec<(u32, Annotation)> = Vec::with_capacity(values.len());
        for value in values {
            sorted.push((
                value.row,
                Annotation {
                    kind: value.kind,
                    fg: value.fg,
                    bg: value.bg,
                    text: text_or_empty(&value.text).into(),
                },
            ));
        }
        sorted.sort_by_key(|(row, _)| *row);
        for group in sorted.chunk_by(|a, b| a.0 == b.0) {
            let row = group[0].0 as usize;
            let mut all: Vec<Annotation> = match self.annotations.get(row) {
                Some(Some(existing)) => existing.to_vec(),
                _ => Vec::new(),
            };
            all.extend(group.iter().map(|(_, value)| value.clone()));
            self.annotations.set(row, Some(all.into()));
        }
    }
}
