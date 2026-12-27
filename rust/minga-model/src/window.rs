//! One retained window, and what each of the four window commands does to it.
//!
//! Every staging function takes the frame's own copy of the windows and either changes one window or returns the fault that stops the frame; the committed model is never touched here. The rules are the reference model's (`rust/reference/src/window.rs`).

use std::sync::Arc;

use imbl::OrdMap;
use minga_wire::generated::enums::FrameRejectionReason;
use minga_wire::generated::messages::{
    DiagnosticRange, DocumentHighlight, GuiWindowContentGeometry,
    GuiWindowContentScrollPresentation, GuiWindowContentSelection, HiddenRowRange, SearchMatch,
};
use minga_wire::hand::gui_window_content::GuiWindowContent;
use minga_wire::hand::gui_window_overlay_delta::{
    CURSOR_VISIBLE as OVERLAY_CURSOR_VISIBLE, GuiWindowOverlayDelta,
};
use minga_wire::hand::gui_window_rows_delta::GuiWindowRowsDelta;
use minga_wire::hand::gui_window_viewport_delta::GuiWindowViewportDelta;
use minga_wire::hand::window_rows::{RowEntryList, RowSplices, WindowSections};

use crate::pure::rows::{
    HiddenRange, StoreMode, hidden_ranges_are_well_formed, hidden_ranges_fit, is_hidden,
};
use crate::pure::text::text_or_empty;
use crate::semantics::ResidentSemantics;
use crate::store::{Moved, RowStore, RowsError, row_from_wire};

/// Source-line shift produced by an incremental rows delta (`0xA2`), used to rebase pending scroll lines across buffer edits (`Scroll.tla` `ShiftScrollLine`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct SourceLineShift {
    pub start_line: u32,
    pub deleted_lines: u32,
    pub inserted_lines: u32,
    pub previous_last_text_line: u32,
    pub new_last_text_line: u32,
}

impl SourceLineShift {
    /// Shifts a zero-based source line across this splice, clamping EOF contraction cleanly.
    pub fn shifted_line(self, line: u32, new_last_text_line: u32) -> u32 {
        let l = i64::from(line);
        let s = i64::from(self.start_line);
        let deleted = i64::from(self.deleted_lines);
        let inserted = i64::from(self.inserted_lines);
        let shifted = if deleted == inserted || l < s {
            l
        } else if l < s + deleted {
            l.min(s + (inserted - 1).max(0))
        } else {
            (l + inserted - deleted).max(0)
        };
        let max_text = i64::from(new_last_text_line);
        if line <= self.previous_last_text_line && shifted > max_text {
            return new_last_text_line;
        }
        u32::try_from(shifted.max(0)).unwrap_or(u32::MAX)
    }
}

/// `gui_window_content` header flag bit 1: the cursor is visible.
pub const FLAG_CURSOR_VISIBLE: u8 = 0x02;
/// `gui_window_content` header flag bit 2: an unwrapped resident store.
pub const FLAG_RESIDENT: u8 = 0x04;
/// `gui_window_content` header flag bit 3: a wrapped resident store.
pub const FLAG_RESIDENT_WRAPPED: u8 = 0x08;
/// Delta header flag bit 0: the cursor is visible.
pub const DELTA_FLAG_CURSOR_VISIBLE: u8 = 0x01;
/// Scroll presentation flag bit 1: wrapping is in effect.
pub const SCROLL_WRAPPED: u8 = 0x02;

/// Why a command stops its frame.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Fault {
    /// The frame is rejected with this reason.
    Reject(FrameRejectionReason),
    /// The command needs a window, or a row of a window, that the frame does not hold.
    MissingReference { window_id: u16 },
}

impl From<FrameRejectionReason> for Fault {
    fn from(reason: FrameRejectionReason) -> Self {
        Self::Reject(reason)
    }
}

const INVALID_ROWS: Fault = Fault::Reject(FrameRejectionReason::InvalidRetainedRows);
const INVALID_SPLICE: Fault = Fault::Reject(FrameRejectionReason::InvalidRowSplice);
const EPOCH_MISMATCH: Fault = Fault::Reject(FrameRejectionReason::WindowEpochMismatch);

/// A window's cursor.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Cursor {
    pub visible: bool,
    pub row: u16,
    pub col: u16,
    /// The wire byte: 0 block, 1 beam, 2 underline.
    pub shape: u8,
}

/// A window's cursorline.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Cursorline {
    pub row: u16,
    /// 0xRRGGBB.
    pub bg: u32,
}

/// One line annotation of section 0x07, with checked text.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct WindowAnnotation {
    pub row: u16,
    /// The wire byte, as sent. The BEAM sends only kinds 0 to 2; a surface decides how to show any other kind (GTK draws it as an inline pill, macOS skips it).
    pub kind: u8,
    pub fg: u32,
    pub bg: u32,
    /// UTF-8 without a leading byte order mark; empty when the bytes sent were not UTF-8 (`crate::pure::text`).
    pub text: Box<str>,
}

/// Where a resident window's committed anchor resolved.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Anchor {
    /// The store index of the anchor row, which is the top of the viewport.
    pub row: u64,
    /// The source line of the anchor row.
    pub line: u64,
}

/// One retained window. Every field is set by the commands that name the window; a surface reads it and cannot change it.
#[derive(Clone, Debug)]
pub struct Window {
    window_id: u16,
    content_epoch: u32,
    mode: StoreMode,
    cursor: Cursor,
    scroll_left: u16,
    store: RowStore,
    hidden_rows: Arc<[HiddenRange]>,
    selection: Option<GuiWindowContentSelection>,
    search_matches: Arc<[SearchMatch]>,
    diagnostic_ranges: Arc<[DiagnosticRange]>,
    document_highlights: Arc<[DocumentHighlight]>,
    annotations: Arc<[WindowAnnotation]>,
    geometry: Option<GuiWindowContentGeometry>,
    cursorline: Option<Cursorline>,
    scroll_presentation: Option<GuiWindowContentScrollPresentation>,
    semantics: Option<ResidentSemantics>,
    anchor: Option<Anchor>,
    /// Ordered source-line shifts produced by the latest `gui_window_rows_delta` splice frame.
    source_line_shifts: Arc<[SourceLineShift]>,
    /// Whether `source_line_shifts` reflects an exact `0xA2` splice transition (`true`) or a snapshot replacement (`false`).
    source_line_shifts_known: bool,
}

impl Window {
    pub fn window_id(&self) -> u16 {
        self.window_id
    }

    pub fn content_epoch(&self) -> u32 {
        self.content_epoch
    }

    pub fn mode(&self) -> StoreMode {
        self.mode
    }

    pub fn cursor(&self) -> Cursor {
        self.cursor
    }

    pub fn scroll_left(&self) -> u16 {
        self.scroll_left
    }

    /// The rows, hidden rows included, and the index by row id.
    pub fn store(&self) -> &RowStore {
        &self.store
    }

    /// The store rows closed folds hide, ascending. Always empty outside an unwrapped resident store.
    pub fn hidden_rows(&self) -> &[HiddenRange] {
        &self.hidden_rows
    }

    /// The visible rank of a store row, or `None` if a closed fold hides it.
    pub fn visible_rank(&self, store_index: usize) -> Option<usize> {
        let mut hidden = 0;
        for range in self.hidden_rows() {
            let start = range.start_row as usize;
            if store_index < start {
                break;
            }
            let count = range.row_count as usize;
            if store_index - start < count {
                return None;
            }
            hidden += count;
        }
        Some(store_index - hidden)
    }

    /// Projects a requested anchor onto the committed resident store. Lines past EOF
    /// use the last source group. Wrapped offsets and offsets in the first group
    /// (which can include leading virtual rows) stop at the group's last row.
    /// A windowed or empty store, a hidden counting row, or a hidden target returns `None`.
    pub fn resident_clamped_rank(&self, line: u32, offset: u16) -> Option<usize> {
        if self.mode == StoreMode::Windowed {
            return None;
        }
        let last_line = self.store.line_total().checked_sub(1)?;
        let group = self.store.group_of_line(u64::from(line).min(last_line))?;
        let count_row = group.index as usize;
        let first_row = if group.lines_before == 0 {
            0
        } else {
            count_row
        };
        let mut target = first_row;
        if offset != 0 && (self.mode == StoreMode::ResidentWrapped || group.lines_before == 0) {
            target = first_row + usize::from(offset);
            if target > count_row {
                let source_lines = u64::from(self.store.row(count_row)?.source_lines());
                let end = self
                    .store
                    .group_of_line(group.lines_before + source_lines)
                    .map_or(self.store.len(), |next| next.index as usize);
                target = target.min(end - 1);
            }
        }
        if target != count_row && is_hidden(self.hidden_rows(), group.index) {
            return None;
        }
        self.visible_rank(target)
    }

    /// Section 0x03. `None` when no selection is committed, which includes a section whose type is 0.
    pub fn selection(&self) -> Option<&GuiWindowContentSelection> {
        self.selection.as_ref()
    }

    pub fn search_matches(&self) -> &[SearchMatch] {
        &self.search_matches
    }

    pub fn diagnostic_ranges(&self) -> &[DiagnosticRange] {
        &self.diagnostic_ranges
    }

    /// Section 0x06, or the hover source of the last overlay delta on a resident window.
    pub fn document_highlights(&self) -> &[DocumentHighlight] {
        &self.document_highlights
    }

    pub fn annotations(&self) -> &[WindowAnnotation] {
        &self.annotations
    }

    pub fn geometry(&self) -> Option<&GuiWindowContentGeometry> {
        self.geometry.as_ref()
    }

    pub fn cursorline(&self) -> Option<Cursorline> {
        self.cursorline
    }

    pub fn scroll_presentation(&self) -> Option<&GuiWindowContentScrollPresentation> {
        self.scroll_presentation.as_ref()
    }

    /// What the last `gui_resident_semantics` left. Always `None` in a windowed store.
    pub fn semantics(&self) -> Option<&ResidentSemantics> {
        self.semantics.as_ref()
    }

    /// The anchor row of a resident window with rows, resolved when the frame was applied. A surface reads rows from here down, adding each row's source-line count to `line`, without summing the rows above it.
    pub fn anchor(&self) -> Option<Anchor> {
        self.anchor
    }

    /// Source-line shifts produced by the frame's splice delta, if any line counts changed.
    pub fn source_line_shifts(&self) -> &[SourceLineShift] {
        &self.source_line_shifts
    }

    /// Whether [`Self::source_line_shifts`] comes from an exact `0xA2` splice frame rather than a snapshot replacement.
    pub fn source_line_shifts_known(&self) -> bool {
        self.source_line_shifts_known
    }

    /// The document's last line of text, which a scroll may bring to the top: in a resident store the last source line, or the line before it when the last line's row is empty (a newline at the end of the document ends its last line); in a windowed store the viewport's last line. Logarithmic in the row count.
    pub fn last_text_line(&self) -> u32 {
        window_last_text_line(self)
    }

    pub(crate) fn set_semantics(&mut self, semantics: ResidentSemantics) {
        self.semantics = Some(semantics);
    }

    /// Whether this is a valid final resident store, resolving and keeping its anchor. The rules of `rust/reference/src/rows.rs` (`resident_geometry_is_valid`), checked without walking the rows: the totals and the misplaced continuations are kept by the store, and the anchor is found by walking from the last one.
    pub(crate) fn settle_resident(&mut self) -> bool {
        let Some(geometry) = &self.geometry else {
            return false;
        };
        let row_count = self.store.len() as u64;
        if row_count != u64::from(geometry.viewport_total_visual_rows)
            || self.store.line_total() != u64::from(geometry.viewport_total_lines)
            || self.store.misplaced_continuations() != 0
            || !hidden_ranges_fit(&self.hidden_rows, row_count)
        {
            return false;
        }
        let (line, offset) = match (self.mode, &self.scroll_presentation) {
            (StoreMode::Windowed, _) => return self.hidden_rows.is_empty(),
            (StoreMode::Resident, Some(scroll)) => {
                if scroll.flags & SCROLL_WRAPPED != 0 {
                    return false;
                }
                (
                    scroll.anchor_top,
                    u32::from(scroll.anchor_visual_row_offset),
                )
            }
            (StoreMode::Resident, None) => {
                (geometry.viewport_top, geometry.viewport_visual_row_offset)
            }
            (StoreMode::ResidentWrapped, None) => return false,
            (StoreMode::ResidentWrapped, Some(scroll)) => {
                if !self.hidden_rows.is_empty()
                    || scroll.window_id != self.window_id
                    || scroll.content_epoch != self.content_epoch
                    || scroll.flags & SCROLL_WRAPPED == 0
                    || geometry.viewport_top != scroll.anchor_top
                    || geometry.viewport_visual_row_offset
                        != u32::from(scroll.anchor_visual_row_offset)
                {
                    return false;
                }
                if row_count == 0 {
                    return scroll.anchor_top == 0 && scroll.anchor_visual_row_offset == 0;
                }
                (
                    scroll.anchor_top,
                    u32::from(scroll.anchor_visual_row_offset),
                )
            }
        };
        if row_count == 0 {
            self.anchor = None;
            return true;
        }
        match self.store.resolve_anchor(line, offset) {
            Some(resolved) => {
                if is_hidden(&self.hidden_rows, resolved.row) {
                    return false;
                }
                self.anchor = Some(Anchor {
                    row: resolved.row,
                    line: resolved.group.lines_before,
                });
                true
            }
            None => false,
        }
    }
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

/// The hidden ranges a command leaves, or `None` when it carries a section a store of `mode` may not have or one that is not well formed. An absent section means no row is hidden.
fn checked_hidden(
    mode: StoreMode,
    section: &Option<Vec<HiddenRowRange>>,
) -> Option<Arc<[HiddenRange]>> {
    match section {
        None => Some(Arc::from([])),
        Some(ranges) => {
            let ranges: Vec<HiddenRange> = ranges
                .iter()
                .map(|range| HiddenRange {
                    start_row: range.start_row,
                    row_count: range.row_count,
                })
                .collect();
            if mode != StoreMode::Resident || !hidden_ranges_are_well_formed(&ranges) {
                return None;
            }
            Some(ranges.into())
        }
    }
}

/// The sections a full window or a row delta sets outright: what the command carries replaces what the window had, and a section it does not carry leaves that part empty. Pane geometry is the exception on a delta, and is handled by the caller.
fn set_replaced_sections(window: &mut Window, sections: &WindowSections) {
    window.selection = match &sections.selection {
        Some(selection) if selection.type_ != 0 => Some(selection.clone()),
        _ => None,
    };
    window.search_matches = shared(&sections.search_matches);
    window.diagnostic_ranges = shared(&sections.diagnostic_ranges);
    window.document_highlights = shared(&sections.document_highlights);
    window.annotations = match &sections.annotations {
        Some(annotations) => annotations
            .iter()
            .map(|annotation| WindowAnnotation {
                row: annotation.row,
                kind: annotation.kind,
                fg: annotation.fg,
                bg: annotation.bg,
                text: text_or_empty(&annotation.text).into(),
            })
            .collect(),
        None => Arc::from([]),
    };
    window.cursorline = sections.cursorline.as_ref().map(|cursorline| Cursorline {
        row: cursorline.row,
        bg: cursorline.bg,
    });
    window.scroll_presentation = sections.scroll_presentation.clone();
}

fn shared<T: Clone>(section: &Option<Vec<T>>) -> Arc<[T]> {
    match section {
        Some(values) => values.as_slice().into(),
        None => Arc::from([]),
    }
}

/// `gui_window_content` (0x80): replaces the window whole, or adds it. Nothing of a window with the same id survives except, on a resident window, the semantics, which are a store of their own until an 0xA9 replaces them (`crate::frame` obliges the frame to carry one).
///
/// It is `invalid_retained_rows` when it has no header or no row section, when its flags name both resident modes, when its scroll presentation is for another window or epoch, or when its rows or hidden-row section are not valid for its store mode.
pub fn stage_window_content(
    windows: &mut OrdMap<u16, Window>,
    content: &GuiWindowContent,
    max_window_rows: usize,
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
    if list.rows.len() > max_window_rows {
        return Err(Fault::Reject(FrameRejectionReason::ResourcePolicy));
    }
    let mut rows = Vec::with_capacity(list.rows.len());
    for row in &list.rows {
        rows.push(row_from_wire(&list.buffer, row).ok_or(INVALID_ROWS)?);
    }
    let store = RowStore::build(rows, mode).map_err(|_| INVALID_ROWS)?;
    let hidden_rows = checked_hidden(mode, &sections.hidden_rows).ok_or(INVALID_ROWS)?;
    let semantics = match (mode, windows.get(&header.window_id)) {
        (StoreMode::Windowed, _) | (_, None) => None,
        (_, Some(previous)) => previous.semantics.clone(),
    };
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
        store,
        hidden_rows,
        selection: None,
        search_matches: Arc::from([]),
        diagnostic_ranges: Arc::from([]),
        document_highlights: Arc::from([]),
        annotations: Arc::from([]),
        geometry: sections.geometry.clone(),
        cursorline: None,
        scroll_presentation: None,
        semantics,
        anchor: None,
        source_line_shifts: Arc::from([]),
        source_line_shifts_known: false,
    };
    set_replaced_sections(&mut window, sections);
    windows.insert(header.window_id, window);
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

/// The window a delta is for: a window the frame does not hold is a missing reference, and one with another content epoch rejects the frame with `window_epoch_mismatch`.
fn delta_target(
    windows: &mut OrdMap<u16, Window>,
    window_id: u16,
    content_epoch: u32,
) -> Result<&mut Window, Fault> {
    let Some(window) = windows.get_mut(&window_id) else {
        return Err(Fault::MissingReference { window_id });
    };
    if window.content_epoch != content_epoch {
        return Err(EPOCH_MISMATCH);
    }
    Ok(window)
}

/// The rows a store error stands for.
fn rows_fault(error: RowsError, window_id: u16, invalid: Fault) -> Fault {
    match error {
        RowsError::MissingRef => Fault::MissingReference { window_id },
        RowsError::Invalid => invalid,
    }
}

/// The new store of a complete snapshot: every entry resolved against the window's rows, then every row checked.
fn snapshot_store(window: &Window, list: &RowEntryList) -> Result<RowStore, Fault> {
    let rows = window
        .store
        .resolve_all(&list.buffer, &list.entries)
        .map_err(|error| rows_fault(error, window.window_id, INVALID_ROWS))?;
    RowStore::build(rows, window.mode).map_err(|_| INVALID_ROWS)
}

fn last_text_line_for_store(
    store: &RowStore,
    mode: StoreMode,
    geometry: Option<&GuiWindowContentGeometry>,
) -> u32 {
    if mode == StoreMode::Windowed {
        return geometry.map_or(0, |g| g.viewport_total_lines.saturating_sub(1));
    }
    let total = store.line_total();
    if total <= 1 {
        return 0;
    }
    let Ok(last) = u32::try_from(total - 1) else {
        // A line past `u32::MAX` cannot be named, so the anchor of `u32::MAX` itself is checked, as it always was.
        return match store.resolve_anchor(u32::MAX, 0) {
            Some(resolved) if row_is_empty(store, resolved.row as usize) => u32::MAX - 1,
            _ => u32::MAX,
        };
    };
    match last_line_first_row(store) {
        Some(row) if row_is_empty(store, row) => last.saturating_sub(1),
        _ => last,
    }
}

fn row_is_empty(store: &RowStore, index: usize) -> bool {
    store.row(index).is_some_and(|row| row.text().is_empty())
}

/// The row `resolve_anchor` names for the last source line with no offset: the last counting row, or row 0 when that row also starts the first line.
///
/// The line index finds the last counting row in time logarithmic in the row count, whatever rows follow it, so a rows delta never costs the document below the viewport (#5815).
fn last_line_first_row(store: &RowStore) -> Option<usize> {
    let last = store.line_total().checked_sub(1)?;
    let group = store.group_of_line(last)?;
    usize::try_from(if group.lines_before == 0 {
        0
    } else {
        group.index
    })
    .ok()
}

fn window_last_text_line(window: &Window) -> u32 {
    last_text_line_for_store(&window.store, window.mode, window.geometry.as_ref())
}

fn splice_start_line(
    store: &RowStore,
    mode: StoreMode,
    scroll: &Option<GuiWindowContentScrollPresentation>,
    start_row: u64,
    inserted: u64,
) -> u32 {
    if mode == StoreMode::Windowed {
        if inserted > 0
            && let Some(row) = store.row(start_row as usize)
        {
            return row.sent_buf_line();
        }
        if start_row > 0
            && let Some(row) = store.row((start_row - 1) as usize)
        {
            return row.sent_buf_line().saturating_add(row.source_lines());
        }
        return scroll.as_ref().map_or(0, |s| s.visible_start_line);
    }
    u32::try_from(store.lines_before(start_row)).unwrap_or(u32::MAX)
}

/// Finishes a row delta once its new store is known. The window keeps its id, epoch and store mode. The cursor, `scroll_left`, the hidden rows and the sections of `set_replaced_sections` come from the delta, so a section it does not carry is emptied; pane geometry alone is kept when the delta carries none. `moved` is what each splice moved, or `None` for a snapshot.
fn finish_rows_delta(
    window: &mut Window,
    header: &DeltaHeader,
    store: RowStore,
    moved: Option<&[Moved]>,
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
    let hidden_rows = checked_hidden(window.mode, &sections.hidden_rows).ok_or(invalid)?;
    let previous_last_text = window_last_text_line(window);
    let next_geometry = sections.geometry.as_ref().or(window.geometry.as_ref());
    let next_last_text = last_text_line_for_store(&store, window.mode, next_geometry);
    let shifts_known = moved.is_some() && window.mode != StoreMode::Windowed;
    let shifts: Arc<[SourceLineShift]> = match moved {
        Some(moved) if window.mode != StoreMode::Windowed => {
            let mut out: Vec<SourceLineShift> = Vec::with_capacity(moved.len());
            for m in moved {
                if m.deleted_lines != m.inserted_lines
                    || m.old_last_text_line != m.new_last_text_line
                {
                    out.push(SourceLineShift {
                        start_line: splice_start_line(
                            &store,
                            window.mode,
                            &sections.scroll_presentation,
                            m.start,
                            m.inserted,
                        ),
                        deleted_lines: u32::try_from(m.deleted_lines).unwrap_or(u32::MAX),
                        inserted_lines: u32::try_from(m.inserted_lines).unwrap_or(u32::MAX),
                        previous_last_text_line: m.old_last_text_line,
                        new_last_text_line: m.new_last_text_line,
                    });
                }
            }
            if out.is_empty() && previous_last_text != next_last_text {
                out.push(SourceLineShift {
                    start_line: previous_last_text,
                    deleted_lines: 1,
                    inserted_lines: 1,
                    previous_last_text_line: previous_last_text,
                    new_last_text_line: next_last_text,
                });
            }
            out.into()
        }
        _ => Arc::from([]),
    };
    window.store = store;
    window.hidden_rows = hidden_rows;
    window.source_line_shifts = shifts;
    window.source_line_shifts_known = shifts_known;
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

/// `gui_window_viewport_delta` (0xA1): a complete, ordered row snapshot of refs and full rows for a window the frame holds.
///
/// In order: no header or no row section is `invalid_retained_rows`; the window must be held (else a missing reference) with the same content epoch (else `window_epoch_mismatch`); a wrapped resident window takes no snapshot; every ref must resolve against the window's rows as they were before this command (else a missing reference); and the result must be a valid store.
fn splice_exceeds_row_limit(
    base_len: usize,
    splices: &RowSplices,
    max_window_rows: usize,
) -> Result<bool, Fault> {
    let mut deleted: usize = 0;
    let mut inserted: usize = 0;
    for wire in &splices.splices {
        let entries = splices.insert_entries(wire).ok_or(INVALID_SPLICE)?;
        deleted = deleted.saturating_add(wire.delete_count as usize);
        inserted = inserted.saturating_add(entries.len());
    }
    let resulting = base_len.saturating_sub(deleted).saturating_add(inserted);
    Ok(u64::from(splices.result_row_count) > max_window_rows as u64
        || inserted > base_len.saturating_add(max_window_rows)
        || resulting > max_window_rows)
}

pub fn stage_viewport_delta(
    windows: &mut OrdMap<u16, Window>,
    delta: &GuiWindowViewportDelta,
    max_window_rows: usize,
) -> Result<(), Fault> {
    let (Some(wire), Some(list)) = (&delta.header, &delta.rows) else {
        return Err(INVALID_ROWS);
    };
    let header = DeltaHeader {
        window_id: wire.window_id,
        content_epoch: wire.content_epoch,
        flags: wire.flags,
        cursor_row: wire.cursor_row,
        cursor_col: wire.cursor_col,
        cursor_shape: wire.cursor_shape,
        scroll_left: wire.scroll_left,
    };
    let window = delta_target(windows, header.window_id, header.content_epoch)?;
    if window.mode == StoreMode::ResidentWrapped {
        return Err(INVALID_ROWS);
    }
    if list.entries.len() > max_window_rows {
        return Err(Fault::Reject(FrameRejectionReason::ResourcePolicy));
    }
    let store = snapshot_store(window, list)?;
    finish_rows_delta(window, &header, store, None, &delta.sections, INVALID_ROWS)
}

/// `gui_window_rows_delta` (0xA2): splices against the rows a window holds (section 0x0B), or the legacy complete snapshot (section 0x02).
///
/// No header, or both row sections or neither, is `invalid_row_splice`. The window must be held (else a missing reference) with the same content epoch (else `window_epoch_mismatch`). With splices, a missing ref is a missing reference and any other fault is `invalid_row_splice`; the legacy snapshot behaves as `gui_window_viewport_delta` does.
pub fn stage_rows_delta(
    windows: &mut OrdMap<u16, Window>,
    delta: &GuiWindowRowsDelta,
    max_window_rows: usize,
) -> Result<(), Fault> {
    let Some(wire) = &delta.header else {
        return Err(INVALID_SPLICE);
    };
    let header = DeltaHeader {
        window_id: wire.window_id,
        content_epoch: wire.content_epoch,
        flags: wire.flags,
        cursor_row: wire.cursor_row,
        cursor_col: wire.cursor_col,
        cursor_shape: wire.cursor_shape,
        scroll_left: wire.scroll_left,
    };
    if delta.rows.is_some() == delta.row_splices.is_some() {
        return Err(INVALID_SPLICE);
    }
    let window = delta_target(windows, header.window_id, header.content_epoch)?;
    match (&delta.row_splices, &delta.rows) {
        (Some(splices), _) => {
            if splice_exceeds_row_limit(window.store.len(), splices, max_window_rows)? {
                return Err(Fault::Reject(FrameRejectionReason::ResourcePolicy));
            }
            let (store, moved) = window
                .store
                .splice(splices, window.mode)
                .map_err(|error| rows_fault(error, header.window_id, INVALID_SPLICE))?;
            finish_rows_delta(
                window,
                &header,
                store,
                Some(&moved),
                &delta.sections,
                INVALID_SPLICE,
            )
        }
        (None, Some(list)) => {
            if window.mode == StoreMode::ResidentWrapped {
                return Err(INVALID_ROWS);
            }
            if list.entries.len() > max_window_rows {
                return Err(Fault::Reject(FrameRejectionReason::ResourcePolicy));
            }
            let store = snapshot_store(window, list)?;
            finish_rows_delta(window, &header, store, None, &delta.sections, INVALID_ROWS)
        }
        (None, None) => Err(INVALID_SPLICE),
    }
}

/// `gui_window_overlay_delta` (0xA0): moves the cursor of a window the frame holds and leaves its rows alone.
///
/// The window must be held (else a missing reference) with the same content epoch (else `window_epoch_mismatch`). The cursor and cursorline come from the delta, so no cursorline clears it. On a resident window the document highlights become the delta's hover source, or empty; on a windowed window they are kept.
pub fn stage_overlay_delta(
    windows: &mut OrdMap<u16, Window>,
    delta: &GuiWindowOverlayDelta,
) -> Result<(), Fault> {
    let window = delta_target(windows, delta.window_id, delta.content_epoch)?;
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
    window.source_line_shifts = Arc::from([]);
    window.source_line_shifts_known = true;
    if window.mode != StoreMode::Windowed {
        window.document_highlights = shared(&delta.hover_source);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::pure::anchor::{LinePosition, resolve_anchor};
    use crate::store::test_row;

    /// The kinds of row a wrapped resident store may hold, as (row type, source lines, text): normal rows, fold headers of two lines, virtual lines and wrap continuations, each with and without text.
    const KINDS: [(u8, u32, &str); 8] = [
        (0, 1, "a"),
        (0, 1, ""),
        (1, 2, "f"),
        (1, 2, ""),
        (2, 0, "v"),
        (2, 0, ""),
        (4, 0, "w"),
        (4, 0, ""),
    ];

    /// What `last_text_line_for_store` returned before #5815: the anchor of the last line with no offset, resolved from row 0.
    fn by_anchor(store: &RowStore) -> u32 {
        let total = store.line_total();
        if total <= 1 {
            return 0;
        }
        let last = u32::try_from(total - 1).unwrap();
        match resolve_anchor(store.rows(), LinePosition::default(), last, 0) {
            Some(resolved) if row_is_empty(store, resolved.row as usize) => last - 1,
            _ => last,
        }
    }

    /// Walking back from the end finds the same last text line as resolving the last line's anchor, for every store of up to five rows, including a last line that is also the first, after rows that count for none.
    #[test]
    fn the_last_text_line_matches_the_anchor_of_the_last_line() {
        let mut stores = 0;
        for len in 0..=5u32 {
            for mut code in 0..KINDS.len().pow(len) {
                let mut rows = Vec::new();
                for row_id in 0..len {
                    let (row_type, source_lines, text) = KINDS[code % KINDS.len()];
                    code /= KINDS.len();
                    rows.push(test_row(u64::from(row_id), row_type, source_lines, text));
                }
                let Ok(store) = RowStore::build(rows, StoreMode::ResidentWrapped) else {
                    continue;
                };
                stores += 1;
                assert_eq!(
                    last_text_line_for_store(&store, StoreMode::ResidentWrapped, None),
                    by_anchor(&store),
                    "{:?}",
                    store.rows()
                );
            }
        }
        assert!(stores > 1000, "only {stores} stores were valid");
    }
}
