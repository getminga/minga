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
use minga_wire::hand::window_rows::{RowEntryList, WindowSections};

use crate::pure::anchor::{LinePosition, resolve_anchor};
use crate::pure::rows::{
    HiddenRange, StoreMode, hidden_ranges_are_well_formed, hidden_ranges_fit, is_hidden,
};
use crate::pure::text::text_or_empty;
use crate::semantics::ResidentSemantics;
use crate::store::{Moved, RowStore, RowsError, move_hint, row_from_wire};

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
    /// The wire byte, as sent. A surface must draw a kind it does not know as an inline pill, as macOS does (`macos/Packages/MingaProtocol/Sources/MingaProtocol/ProtocolDecoder+Editor.swift` line 874, `GUILineAnnotationKind(rawValue:) ?? .inlinePill`).
    pub kind: u8,
    pub fg: u32,
    pub bg: u32,
    /// UTF-8 without a leading byte order mark; empty when the bytes sent were not UTF-8, as on macOS (`ProtocolDecoder+Editor.swift` line 880).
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
    /// A counting row whose `lines_before` is exact, kept from the last anchor and moved by every splice, where the next anchor walk starts.
    hint: LinePosition,
    anchor: Option<Anchor>,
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
            self.hint = LinePosition::default();
            return true;
        }
        match resolve_anchor(self.store.rows(), self.hint, line, offset) {
            Some(resolved) => {
                if is_hidden(&self.hidden_rows, resolved.row) {
                    return false;
                }
                self.hint = resolved.group;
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
        hint: LinePosition::default(),
        anchor: None,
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

/// Finishes a row delta once its new store is known. The window keeps its id, epoch and store mode. The cursor, `scroll_left`, the hidden rows and the sections of `set_replaced_sections` come from the delta, so a section it does not carry is emptied; pane geometry alone is kept when the delta carries none. `moved` is what each splice moved, or `None` for a snapshot, which starts the anchor walk again from row 0.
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
    window.store = store;
    window.hidden_rows = hidden_rows;
    window.hint = match moved {
        Some(moved) => moved.iter().fold(window.hint, move_hint),
        None => LinePosition::default(),
    };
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
pub fn stage_viewport_delta(
    windows: &mut OrdMap<u16, Window>,
    delta: &GuiWindowViewportDelta,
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
    let store = snapshot_store(window, list)?;
    finish_rows_delta(window, &header, store, None, &delta.sections, INVALID_ROWS)
}

/// `gui_window_rows_delta` (0xA2): splices against the rows a window holds (section 0x0B), or the legacy complete snapshot (section 0x02).
///
/// No header, or both row sections or neither, is `invalid_row_splice`. The window must be held (else a missing reference) with the same content epoch (else `window_epoch_mismatch`). With splices, a missing ref is a missing reference and any other fault is `invalid_row_splice`; the legacy snapshot behaves as `gui_window_viewport_delta` does.
pub fn stage_rows_delta(
    windows: &mut OrdMap<u16, Window>,
    delta: &GuiWindowRowsDelta,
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
    if window.mode != StoreMode::Windowed {
        window.document_highlights = shared(&delta.hover_source);
    }
    Ok(())
}
