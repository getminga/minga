//! The committed editor panes of one published frame, as an immutable [`MingaEditorSnapshot`]: every window's rows, cursor, overlays, geometry, scroll presentation and resident semantics from `minga_model::Committed`, and what the chrome keeps beside each window (its gutter with its marks, indent guides, text presentation identity, pane labels, accessibility and task cursors) together with the editor-wide facts (cursor shape, gutter separator, split separators, the frame's presentation target).
//!
//! A snapshot shares the committed model's windows and the chrome's `Arc`; taking one copies no row. It never changes, so the shell can read it on any thread, and a later frame replaces the session's model, not the snapshot. Every accessor is keyed by window id and returns false (or NULL, or 0) for a window the snapshot does not hold. Every byte pointer borrows from the snapshot and stays valid until `minga_editor_snapshot_free`. Row text is the model's checked UTF-8; every other string is the bytes the BEAM sent, unchecked.

use std::collections::HashMap;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::ptr;
use std::sync::Arc;

use crate::state::Settled;
use minga_frontend_core::Chrome;
use minga_frontend_core::authorship::Authorship;
use minga_frontend_core::chrome::{Gutter, WindowChrome};
use minga_frontend_core::scroll::ScrollEditHistory;
use minga_model::Committed;
use minga_model::pure::rows::StoreMode;
use minga_model::semantics::ResidentSemantics;
use minga_model::store::Row;
use minga_model::window::Window;
use minga_wire::generated::messages::{GutterEntry, Rect};

use super::overlays::{NO_BYTES, bytes};
use super::{MingaBytes, MingaCoreHandle, MingaRect, MingaRowSpan, MingaWindowRowView};
use crate::facts::FrameFacts;

/// The committed editor panes of one published frame. See the module documentation.
pub struct MingaEditorSnapshot {
    committed: Committed,
    chrome: Arc<Chrome>,
    /// What the frame that committed `committed` changed.
    facts: Arc<FrameFacts>,
    active_window_id: Option<u16>,
    /// The committed window ids, ascending, so reading them by index is O(1).
    window_ids: Box<[u16]>,
}

// Swift marks its wrapper `@unchecked Sendable` and reads a snapshot from any thread, so a field that is not `Send + Sync` (a `Cell`, an `Rc`) must break the build here rather than race there.
const _: () = {
    const fn assert_send_sync<T: Send + Sync>() {}
    assert_send_sync::<MingaEditorSnapshot>();
};

impl MingaEditorSnapshot {
    fn window(&self, window_id: u16) -> Option<&Window> {
        self.committed.window(window_id)
    }

    fn chrome(&self, window_id: u16) -> Option<&WindowChrome> {
        self.chrome.window(window_id)
    }

    fn gutter(&self, window_id: u16) -> Option<&Gutter> {
        self.chrome(window_id)?.gutter.as_deref()
    }

    fn row(&self, window_id: u16, index: usize) -> Option<&Row> {
        self.window(window_id)?.store().row(index)
    }

    fn semantics(&self, window_id: u16) -> Option<&ResidentSemantics> {
        self.window(window_id)?.semantics()
    }
}

/// Runs `read` on a live snapshot, or returns `fallback` for NULL or a panic.
///
/// # Safety
/// `snapshot` must be NULL or a live snapshot from `minga_core_editor_snapshot`.
unsafe fn with<T: Copy>(
    snapshot: *const MingaEditorSnapshot,
    fallback: T,
    read: impl FnOnce(&MingaEditorSnapshot) -> T,
) -> T {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: the caller guarantees a live snapshot or NULL.
        match unsafe { snapshot.as_ref() } {
            Some(snapshot) => read(snapshot),
            None => fallback,
        }
    }))
    .unwrap_or(fallback)
}

/// Writes what `read` finds to `out`. Returns whether it wrote.
///
/// # Safety
/// `snapshot` must be NULL or live; `out` must be writable or NULL.
unsafe fn read_into<T>(
    snapshot: *const MingaEditorSnapshot,
    out: *mut T,
    read: impl FnOnce(&MingaEditorSnapshot) -> Option<T>,
) -> bool {
    if out.is_null() {
        return false;
    }
    // SAFETY: forwarded from the caller.
    unsafe {
        with(snapshot, false, |snapshot| match read(snapshot) {
            Some(value) => {
                // SAFETY: `out` is non-null and writable.
                *out = value;
                true
            }
            None => false,
        })
    }
}

fn rect(value: &Rect) -> MingaRect {
    MingaRect::from(value)
}

fn optional_bytes(value: Option<&[u8]>) -> (bool, MingaBytes) {
    match value {
        Some(value) => (true, bytes(value)),
        None => (false, NO_BYTES),
    }
}

// --- The snapshot ---

/// Returns the editor panes the session's last published frame left, as a new snapshot the caller owns and frees with `minga_editor_snapshot_free`. NULL when `handle` is NULL. Take it at the same settlement as `minga_core_chrome_snapshot`, so both describe one frame.
///
/// # Safety
/// If `handle` is non-null, it must be a valid handle from `minga_core_new`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_core_editor_snapshot(
    handle: *const MingaCoreHandle,
) -> *mut MingaEditorSnapshot {
    catch_unwind(AssertUnwindSafe(|| {
        if handle.is_null() {
            return ptr::null_mut();
        }
        // SAFETY: `handle` is non-null and shared for the duration of this call.
        let core = &unsafe { &*handle }.0;
        Box::into_raw(Box::new(MingaEditorSnapshot::of(core.settled())))
    }))
    .unwrap_or(ptr::null_mut())
}

impl MingaEditorSnapshot {
    /// The editor panes `settled` holds: the session's, or a prepared step's (`minga_prepared_packet_editor_snapshot`).
    pub(crate) fn of(settled: &Settled) -> Self {
        let committed = settled.committed().clone();
        let window_ids = committed.windows().keys().copied().collect();
        MingaEditorSnapshot {
            committed,
            chrome: settled.chrome_snapshot(),
            facts: settled.facts_snapshot(),
            active_window_id: settled.active_window_id(),
            window_ids,
        }
    }
}

/// Frees a snapshot. Safe with NULL.
///
/// # Safety
/// If `snapshot` is non-null, it must come from `minga_core_editor_snapshot` and not yet be freed. No pointer borrowed from it may be used afterwards.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_editor_snapshot_free(snapshot: *mut MingaEditorSnapshot) {
    if snapshot.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: the caller transfers ownership of a live snapshot.
        drop(unsafe { Box::from_raw(snapshot) });
    }));
}

/// The number of committed windows.
///
/// # Safety
/// `snapshot` must be NULL or live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_editor_snapshot_window_count(
    snapshot: *const MingaEditorSnapshot,
) -> usize {
    // SAFETY: forwarded from the caller.
    unsafe { with(snapshot, 0, |s| s.window_ids.len()) }
}

/// Writes the id of the window at `index`, in ascending id order.
///
/// # Safety
/// `snapshot` must be NULL or live; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_editor_snapshot_window_id(
    snapshot: *const MingaEditorSnapshot,
    index: usize,
    out: *mut u16,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe { read_into(snapshot, out, |s| s.window_ids.get(index).copied()) }
}

/// Writes the active editor window: the focus owner's window when the snapshot holds it, else the window whose gutter is active. Returns false when neither names one.
///
/// # Safety
/// `snapshot` must be NULL or live; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_editor_snapshot_active_window_id(
    snapshot: *const MingaEditorSnapshot,
    out: *mut u16,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe { read_into(snapshot, out, |s| s.active_window_id) }
}

// --- Local scroll edit history ---

/// One dispatcher's histories, keyed by pane. All access to a handle is serialized by the caller.
pub struct MingaScrollEditHistory {
    panes: HashMap<u16, ScrollEditHistory>,
}

/// Creates an empty history the caller owns and frees with `minga_scroll_edit_history_free`.
#[unsafe(no_mangle)]
pub extern "C" fn minga_scroll_edit_history_new() -> *mut MingaScrollEditHistory {
    catch_unwind(|| {
        Box::into_raw(Box::new(MingaScrollEditHistory {
            panes: HashMap::new(),
        }))
    })
    .unwrap_or(ptr::null_mut())
}

/// Frees a history. Safe with NULL.
///
/// # Safety
/// If non-null, `history` must be owned by the caller, live and not in use.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_scroll_edit_history_free(history: *mut MingaScrollEditHistory) {
    if !history.is_null() {
        // SAFETY: the caller transfers ownership of the live handle.
        drop(unsafe { Box::from_raw(history) });
    }
}

/// Discards all history for a pane that reset or closed.
///
/// # Safety
/// `history` must be NULL or a live, exclusively borrowed history.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_scroll_edit_history_reset(
    history: *mut MingaScrollEditHistory,
    window_id: u16,
) {
    // SAFETY: the caller guarantees exclusive access to the live handle or NULL.
    if let Some(history) = unsafe { history.as_mut() } {
        history.panes.remove(&window_id);
    }
}

/// Records a transition to `window_id`'s sequence in this committed snapshot.
/// Only resident exact splices carry known shifts. The snapshot is not retained.
///
/// # Safety
/// `history` must be NULL or live and exclusively borrowed; `snapshot` must be NULL or live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_scroll_edit_history_record(
    history: *mut MingaScrollEditHistory,
    snapshot: *const MingaEditorSnapshot,
    window_id: u16,
    from_seq: u64,
) {
    // SAFETY: the caller guarantees live handles or NULL, and only this call writes the history.
    unsafe {
        with(snapshot, (), |snapshot| {
            let Some((history, window, scroll)) = history.as_mut().and_then(|history| {
                let window = snapshot.window(window_id)?;
                Some((history, window, window.scroll_presentation()?))
            }) else {
                return;
            };
            let to_seq = scroll.buffer_sequence;
            let pane = if to_seq > from_seq {
                history
                    .panes
                    .entry(window_id)
                    .or_insert_with(|| ScrollEditHistory::new(128))
            } else if let Some(pane) = history.panes.get_mut(&window_id) {
                pane
            } else {
                return;
            };
            let shifts = (window.mode() != StoreMode::Windowed
                && window.source_line_shifts_known())
            .then(|| window.source_line_shifts());
            pane.record(from_seq, to_seq, shifts);
        });
    }
}

/// Rebases a pending line through committed edits, or clamps the original line when
/// an exact chain is unavailable. An unchanged sequence returns the original line.
///
/// # Safety
/// `history` must be NULL or live and not concurrently mutated or freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_scroll_edit_history_rebase(
    history: *const MingaScrollEditHistory,
    window_id: u16,
    line: u32,
    from_seq: u64,
    to_seq: u64,
    max_fallback_line: u32,
) -> u32 {
    if from_seq == to_seq {
        return line;
    }
    let fallback = line.min(max_fallback_line);
    catch_unwind(|| {
        // SAFETY: the caller guarantees the handle is NULL or live and immutable during the call.
        unsafe { history.as_ref() }
            .and_then(|history| history.panes.get(&window_id))
            .map_or(fallback, |pane| {
                pane.rebase(line, from_seq, to_seq, max_fallback_line)
            })
    })
    .unwrap_or(fallback)
}

// --- Editor-wide facts ---

/// What no single window owns. `cursor_shape` is the wire byte (0 block, 1 beam, 2 underline); a `has_*` flag false means no frame since the last keyframe sent the command (the cursor shape: since the connection began). The presentation target is the published frame's own, or none.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaEditorChrome {
    pub has_cursor_shape: bool,
    pub cursor_shape: u8,
    pub has_gutter_separator: bool,
    pub gutter_separator_col: u16,
    pub gutter_separator_rgb: u32,
    pub has_split_separators: bool,
    pub split_separator_rgb: u32,
    pub vertical_separator_count: usize,
    pub horizontal_separator_count: usize,
    pub has_presentation_target: bool,
    pub presentation_target_token: u64,
    pub presentation_target_window_id: u16,
    pub presentation_target_revision: u32,
    pub presentation_target_focus_required: bool,
    pub line_spacing_x100: u16,
    pub has_cursor_animation: bool,
    pub cursor_animation_enabled: bool,
}

/// One vertical split line at `col`, from `start_row` to `end_row`.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaVerticalSeparator {
    pub col: u16,
    pub start_row: u16,
    pub end_row: u16,
}

/// One horizontal split line on `row`, from `col`, `width` cells long.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaHorizontalSeparator {
    pub row: u16,
    pub col: u16,
    pub width: u16,
}

/// Writes the editor-wide facts. Returns false only for NULL.
///
/// # Safety
/// `snapshot` must be NULL or live; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_editor_snapshot_chrome(
    snapshot: *const MingaEditorSnapshot,
    out: *mut MingaEditorChrome,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |s| {
            let chrome = &s.chrome;
            let mut value = MingaEditorChrome {
                line_spacing_x100: chrome.line_spacing_x100(),
                has_cursor_animation: chrome.cursor_animation().is_some(),
                cursor_animation_enabled: chrome.cursor_animation().unwrap_or(true),
                ..MingaEditorChrome::default()
            };
            if let Some(shape) = chrome.cursor_shape() {
                value.has_cursor_shape = true;
                value.cursor_shape = shape.to_wire();
            }
            if let Some(separator) = chrome.gutter_separator() {
                value.has_gutter_separator = true;
                value.gutter_separator_col = separator.col;
                value.gutter_separator_rgb = separator.bg;
            }
            if let Some(separators) = chrome.split_separators() {
                value.has_split_separators = true;
                value.split_separator_rgb = separators.bg;
                value.vertical_separator_count = separators.verticals.len();
                value.horizontal_separator_count = separators.horizontals.len();
            }
            if let Some(target) = chrome.presentation_target() {
                value.has_presentation_target = true;
                value.presentation_target_token = target.token;
                value.presentation_target_window_id = target.window_id;
                value.presentation_target_revision = target.revision;
                value.presentation_target_focus_required = target.focus_required;
            }
            Some(value)
        })
    }
}

/// Writes vertical split separator `index`.
///
/// # Safety
/// `snapshot` must be NULL or live; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_editor_snapshot_vertical_separator(
    snapshot: *const MingaEditorSnapshot,
    index: usize,
    out: *mut MingaVerticalSeparator,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |s| {
            let separator = s.chrome.split_separators()?.verticals.get(index)?;
            Some(MingaVerticalSeparator {
                col: separator.col,
                start_row: separator.start_row,
                end_row: separator.end_row,
            })
        })
    }
}

/// Writes horizontal split separator `index`.
///
/// # Safety
/// `snapshot` must be NULL or live; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_editor_snapshot_horizontal_separator(
    snapshot: *const MingaEditorSnapshot,
    index: usize,
    out: *mut MingaHorizontalSeparator,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |s| {
            let separator = s.chrome.split_separators()?.horizontals.get(index)?;
            Some(MingaHorizontalSeparator {
                row: separator.row,
                col: separator.col,
                width: separator.width,
            })
        })
    }
}

// --- What the frame changed ---

/// A list of window ids, ascending, borrowed from the snapshot.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct MingaWindowIds {
    pub ptr: *const u16,
    pub len: usize,
}

impl Default for MingaWindowIds {
    fn default() -> Self {
        MingaWindowIds {
            ptr: ptr::null(),
            len: 0,
        }
    }
}

fn window_ids(ids: &[u16]) -> MingaWindowIds {
    MingaWindowIds {
        ptr: if ids.is_empty() {
            ptr::null()
        } else {
            ids.as_ptr()
        },
        len: ids.len(),
    }
}

/// What the frame the snapshot publishes changed (`crate::facts::FrameFacts`): on a keyframe every window counts as changed whatever the lists hold. A `has_*` flag false means the frame did not send that command.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaFrameFacts {
    pub keyframe: bool,
    pub editor_changed: bool,
    pub text_metrics_changed: bool,
    pub has_line_spacing: bool,
    pub line_spacing_x100: u16,
    pub has_cursor_animation: bool,
    pub cursor_animation_enabled: bool,
    pub content_changed: MingaWindowIds,
    pub chrome_changed: MingaWindowIds,
    pub full_refresh: MingaWindowIds,
    pub rows_changed: MingaWindowIds,
    pub state_changed: MingaWindowIds,
}

/// Writes what the snapshot's frame changed. The window id lists borrow from the snapshot. Returns false only for NULL.
///
/// # Safety
/// `snapshot` must be NULL or live; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_editor_snapshot_frame_facts(
    snapshot: *const MingaEditorSnapshot,
    out: *mut MingaFrameFacts,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |s| {
            let facts = &s.facts;
            Some(MingaFrameFacts {
                keyframe: facts.keyframe,
                editor_changed: facts.editor_changed,
                text_metrics_changed: facts.text_metrics_changed,
                has_line_spacing: facts.line_spacing_x100.is_some(),
                line_spacing_x100: facts.line_spacing_x100.unwrap_or(0),
                has_cursor_animation: facts.cursor_animation.is_some(),
                cursor_animation_enabled: facts.cursor_animation.unwrap_or(false),
                content_changed: window_ids(&facts.content_changed),
                chrome_changed: window_ids(&facts.chrome_changed),
                full_refresh: window_ids(&facts.full_refresh),
                rows_changed: window_ids(&facts.rows_changed),
                state_changed: window_ids(&facts.state_changed),
            })
        })
    }
}

// --- One window ---

/// A committed window's scalars and the counts of its lists. `store_mode` is 0 windowed, 1 resident, 2 wrapped resident; `cursor_shape` the wire byte. A `has_*` flag false means the window holds no such section. The anchor is where a resident window's committed top resolved, and `last_text_line` the document's last line of text, which a scroll may bring to the top.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaEditorWindow {
    pub window_id: u16,
    pub content_epoch: u32,
    pub store_mode: u8,
    pub cursor_visible: bool,
    pub cursor_row: u16,
    pub cursor_col: u16,
    pub cursor_shape: u8,
    pub scroll_left: u16,
    pub row_count: usize,
    pub line_total: u64,
    pub hidden_range_count: usize,
    pub has_selection: bool,
    pub selection_type: u8,
    pub selection_start_row: u16,
    pub selection_start_col: u16,
    pub selection_end_row: u16,
    pub selection_end_col: u16,
    pub search_match_count: usize,
    pub diagnostic_count: usize,
    pub document_highlight_count: usize,
    pub annotation_count: usize,
    pub has_cursorline: bool,
    pub cursorline_row: u16,
    pub cursorline_rgb: u32,
    pub has_anchor: bool,
    pub anchor_row: u64,
    pub anchor_line: u64,
    pub last_text_line: u32,
    pub source_line_shifts_known: bool,
    pub has_semantics: bool,
    /// The accepted publication that supplied or removed the scroll presentation. Compare only for equality.
    pub scroll_presentation_revision: u64,
}

/// A window's pane geometry (section 0x08). Its hit regions are read by index.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaPaneGeometry {
    pub window_id: u16,
    pub total_rect: MingaRect,
    pub content_rect: MingaRect,
    pub text_rect: MingaRect,
    pub gutter_rect: MingaRect,
    pub clip_rect: MingaRect,
    pub viewport_top: u32,
    pub viewport_left: u16,
    pub viewport_rows: u16,
    pub viewport_cols: u16,
    pub viewport_total_lines: u32,
    pub viewport_visual_row_offset: u32,
    pub viewport_total_visual_rows: u32,
    pub line_number_width: u16,
    pub sign_col_width: u16,
    pub hit_region_count: usize,
}

/// One pointer hit region of a pane: `kind` is the wire byte, `id` the window it belongs to.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaHitRegion {
    pub kind: u8,
    pub rect: MingaRect,
    pub id: u16,
}

/// A window's scroll presentation (section 0x0A), as sent.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaScrollPresentation {
    pub window_id: u16,
    pub flags: u8,
    pub anchor_top: u32,
    pub anchor_left: u16,
    pub anchor_visual_row_offset: u16,
    pub visible_start_line: u32,
    pub visible_end_line: u32,
    pub overscan_start_line: u32,
    pub overscan_end_line: u32,
    pub content_epoch: u32,
    pub layout_generation: u32,
    pub scroll_seq: u32,
    pub horizontal_pan_ack: u32,
    pub horizontal_pan_limit: u16,
    pub scroll_ack: u32,
    pub authoritative_scroll_seq: u64,
    pub fold_generation: u32,
    pub buffer_sequence: u64,
}

/// One range of store rows a closed fold hides.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaHiddenRange {
    pub start_row: u64,
    pub row_count: u64,
}

/// A viewport-relative overlay range: a search match (`kind` is `is_current`), a diagnostic (`kind` is the severity) or a document highlight (`kind` is the highlight kind). A search match is one row, so its end row is its start row.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaOverlayRange {
    pub start_row: u16,
    pub start_col: u16,
    pub end_row: u16,
    pub end_col: u16,
    pub kind: u8,
}

/// One line annotation of section 0x07. `kind` is the wire byte; `text` is the model's checked text.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaWindowAnnotation {
    pub row: u32,
    pub kind: u8,
    pub fg: u32,
    pub bg: u32,
    pub text: MingaBytes,
}

/// One inline object of a row. `kind` is the wire byte; the labels are the model's checked text.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaInlineObject {
    pub start_col: u16,
    pub end_col: u16,
    pub kind: u8,
    pub object_id: u32,
    pub label: MingaBytes,
    pub accessibility_label: MingaBytes,
}

/// Writes window `window_id`'s scalars and list counts.
///
/// # Safety
/// `snapshot` must be NULL or live; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_editor_snapshot_window(
    snapshot: *const MingaEditorSnapshot,
    window_id: u16,
    out: *mut MingaEditorWindow,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |s| {
            let window = s.window(window_id)?;
            let cursor = window.cursor();
            let mut value = MingaEditorWindow {
                window_id,
                content_epoch: window.content_epoch(),
                store_mode: match window.mode() {
                    StoreMode::Windowed => 0,
                    StoreMode::Resident => 1,
                    StoreMode::ResidentWrapped => 2,
                },
                cursor_visible: cursor.visible,
                cursor_row: cursor.row,
                cursor_col: cursor.col,
                cursor_shape: cursor.shape,
                scroll_left: window.scroll_left(),
                row_count: window.store().len(),
                line_total: window.store().line_total(),
                hidden_range_count: window.hidden_rows().len(),
                search_match_count: window.search_matches().len(),
                diagnostic_count: window.diagnostic_ranges().len(),
                document_highlight_count: window.document_highlights().len(),
                annotation_count: window.annotations().len(),
                last_text_line: window.last_text_line(),
                source_line_shifts_known: window.source_line_shifts_known(),
                has_semantics: window.semantics().is_some(),
                scroll_presentation_revision: s
                    .chrome(window_id)
                    .map_or(0, |chrome| chrome.scroll_presentation_revision),
                ..MingaEditorWindow::default()
            };
            if let Some(selection) = window.selection() {
                value.has_selection = true;
                value.selection_type = selection.type_;
                value.selection_start_row = selection.start_row;
                value.selection_start_col = selection.start_col;
                value.selection_end_row = selection.end_row;
                value.selection_end_col = selection.end_col;
            }
            if let Some(cursorline) = window.cursorline() {
                value.has_cursorline = true;
                value.cursorline_row = cursorline.row;
                value.cursorline_rgb = cursorline.bg;
            }
            if let Some(anchor) = window.anchor() {
                value.has_anchor = true;
                value.anchor_row = anchor.row;
                value.anchor_line = anchor.line;
            }
            Some(value)
        })
    }
}

/// Writes window `window_id`'s pane geometry. Returns false when the window holds none.
///
/// # Safety
/// `snapshot` must be NULL or live; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_editor_snapshot_geometry(
    snapshot: *const MingaEditorSnapshot,
    window_id: u16,
    out: *mut MingaPaneGeometry,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |s| {
            let g = s.window(window_id)?.geometry()?;
            Some(MingaPaneGeometry {
                window_id: g.window_id,
                total_rect: rect(&g.total_rect),
                content_rect: rect(&g.content_rect),
                text_rect: rect(&g.text_rect),
                gutter_rect: rect(&g.gutter_rect),
                clip_rect: rect(&g.clip_rect),
                viewport_top: g.viewport_top,
                viewport_left: g.viewport_left,
                viewport_rows: g.viewport_rows,
                viewport_cols: g.viewport_cols,
                viewport_total_lines: g.viewport_total_lines,
                viewport_visual_row_offset: g.viewport_visual_row_offset,
                viewport_total_visual_rows: g.viewport_total_visual_rows,
                line_number_width: g.line_number_width,
                sign_col_width: g.sign_col_width,
                hit_region_count: g.hit_regions.len(),
            })
        })
    }
}

/// Writes hit region `index` of window `window_id`'s pane geometry.
///
/// # Safety
/// `snapshot` must be NULL or live; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_editor_snapshot_hit_region(
    snapshot: *const MingaEditorSnapshot,
    window_id: u16,
    index: usize,
    out: *mut MingaHitRegion,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |s| {
            let region = s.window(window_id)?.geometry()?.hit_regions.get(index)?;
            Some(MingaHitRegion {
                kind: region.kind,
                rect: rect(&region.rect),
                id: region.id,
            })
        })
    }
}

/// Writes window `window_id`'s scroll presentation. Returns false when the window holds none.
///
/// # Safety
/// `snapshot` must be NULL or live; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_editor_snapshot_scroll_presentation(
    snapshot: *const MingaEditorSnapshot,
    window_id: u16,
    out: *mut MingaScrollPresentation,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |s| {
            let p = s.window(window_id)?.scroll_presentation()?;
            Some(MingaScrollPresentation {
                window_id: p.window_id,
                flags: p.flags,
                anchor_top: p.anchor_top,
                anchor_left: p.anchor_left,
                anchor_visual_row_offset: p.anchor_visual_row_offset,
                visible_start_line: p.visible_start_line,
                visible_end_line: p.visible_end_line,
                overscan_start_line: p.overscan_start_line,
                overscan_end_line: p.overscan_end_line,
                content_epoch: p.content_epoch,
                layout_generation: p.layout_generation,
                scroll_seq: p.scroll_seq,
                horizontal_pan_ack: p.horizontal_pan_ack,
                horizontal_pan_limit: p.horizontal_pan_limit,
                scroll_ack: p.scroll_ack,
                authoritative_scroll_seq: p.authoritative_scroll_seq,
                fold_generation: p.fold_generation,
                buffer_sequence: p.buffer_sequence,
            })
        })
    }
}

/// Writes hidden range `index` of window `window_id`, ascending.
///
/// # Safety
/// `snapshot` must be NULL or live; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_editor_snapshot_hidden_range(
    snapshot: *const MingaEditorSnapshot,
    window_id: u16,
    index: usize,
    out: *mut MingaHiddenRange,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |s| {
            let range = s.window(window_id)?.hidden_rows().get(index)?;
            Some(MingaHiddenRange {
                start_row: u64::from(range.start_row),
                row_count: u64::from(range.row_count),
            })
        })
    }
}

/// Writes search match `index` of window `window_id`.
///
/// # Safety
/// `snapshot` must be NULL or live; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_editor_snapshot_search_match(
    snapshot: *const MingaEditorSnapshot,
    window_id: u16,
    index: usize,
    out: *mut MingaOverlayRange,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |s| {
            let m = s.window(window_id)?.search_matches().get(index)?;
            Some(MingaOverlayRange {
                start_row: m.row,
                start_col: m.start_col,
                end_row: m.row,
                end_col: m.end_col,
                kind: m.is_current,
            })
        })
    }
}

/// Writes diagnostic range `index` of window `window_id`.
///
/// # Safety
/// `snapshot` must be NULL or live; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_editor_snapshot_diagnostic(
    snapshot: *const MingaEditorSnapshot,
    window_id: u16,
    index: usize,
    out: *mut MingaOverlayRange,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |s| {
            let d = s.window(window_id)?.diagnostic_ranges().get(index)?;
            Some(MingaOverlayRange {
                start_row: d.start_row,
                start_col: d.start_col,
                end_row: d.end_row,
                end_col: d.end_col,
                kind: d.severity,
            })
        })
    }
}

/// Writes document highlight `index` of window `window_id`.
///
/// # Safety
/// `snapshot` must be NULL or live; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_editor_snapshot_document_highlight(
    snapshot: *const MingaEditorSnapshot,
    window_id: u16,
    index: usize,
    out: *mut MingaOverlayRange,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |s| {
            let h = s.window(window_id)?.document_highlights().get(index)?;
            Some(MingaOverlayRange {
                start_row: h.start_row,
                start_col: h.start_col,
                end_row: h.end_row,
                end_col: h.end_col,
                kind: h.kind,
            })
        })
    }
}

/// Writes line annotation `index` of window `window_id`.
///
/// # Safety
/// `snapshot` must be NULL or live; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_editor_snapshot_annotation(
    snapshot: *const MingaEditorSnapshot,
    window_id: u16,
    index: usize,
    out: *mut MingaWindowAnnotation,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |s| {
            let a = s.window(window_id)?.annotations().get(index)?;
            Some(MingaWindowAnnotation {
                row: u32::from(a.row),
                kind: a.kind,
                fg: a.fg,
                bg: a.bg,
                text: bytes(a.text.as_bytes()),
            })
        })
    }
}

// --- Rows ---

fn row_view(row: &Row) -> MingaWindowRowView {
    let text = row.text();
    MingaWindowRowView {
        text_ptr: if text.is_empty() {
            ptr::null()
        } else {
            text.as_ptr()
        },
        text_len: text.len(),
        row_type: row.row_type(),
        row_id: row.row_id(),
        buf_line: row.sent_buf_line(),
        content_hash: row.content_hash(),
        source_lines: row.source_lines(),
        span_count: row.spans().len(),
        inline_object_count: row.inline_objects().len(),
    }
}

/// Writes store row `index` of window `window_id`, hidden rows included. `text_ptr` borrows the row's text, zero-copy.
///
/// # Safety
/// `snapshot` must be NULL or live; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_editor_snapshot_row(
    snapshot: *const MingaEditorSnapshot,
    window_id: u16,
    index: usize,
    out: *mut MingaWindowRowView,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe { read_into(snapshot, out, |s| s.row(window_id, index).map(row_view)) }
}

/// Writes the row of window `window_id` whose id is `row_id`.
///
/// # Safety
/// `snapshot` must be NULL or live; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_editor_snapshot_row_by_id(
    snapshot: *const MingaEditorSnapshot,
    window_id: u16,
    row_id: u64,
    out: *mut MingaWindowRowView,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |s| {
            s.window(window_id)?.store().row_by_id(row_id).map(row_view)
        })
    }
}

/// Writes up to `capacity` of the highlight spans of store row `index` of window `window_id` into `out`, in the order sent, and returns how many it wrote. Size `out` by the row's `span_count`.
///
/// # Safety
/// `snapshot` must be NULL or live; `out` must have room for `capacity` values, or be NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_editor_snapshot_row_spans(
    snapshot: *const MingaEditorSnapshot,
    window_id: u16,
    index: usize,
    out: *mut MingaRowSpan,
    capacity: usize,
) -> usize {
    if out.is_null() || capacity == 0 {
        return 0;
    }
    // SAFETY: forwarded from the caller.
    unsafe {
        with(snapshot, 0, |s| {
            let Some(row) = s.row(window_id, index) else {
                return 0;
            };
            let mut written = 0;
            for span in row.spans().iter().take(capacity) {
                // SAFETY: `written < capacity`, and the caller guarantees `out` has room for `capacity` values.
                out.add(written).write(MingaRowSpan {
                    start_col: span.start_col,
                    end_col: span.end_col,
                    fg: span.fg,
                    bg: span.bg,
                    attrs: span.attrs,
                    font_weight: span.font_weight,
                    font_id: span.font_id,
                });
                written += 1;
            }
            written
        })
    }
}

/// Writes inline object `object` of store row `index` of window `window_id`.
///
/// # Safety
/// `snapshot` must be NULL or live; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_editor_snapshot_row_inline_object(
    snapshot: *const MingaEditorSnapshot,
    window_id: u16,
    index: usize,
    object: usize,
    out: *mut MingaInlineObject,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |s| {
            let o = s.row(window_id, index)?.inline_objects().get(object)?;
            Some(MingaInlineObject {
                start_col: o.start_col,
                end_col: o.end_col,
                kind: o.kind,
                object_id: o.object_id,
                label: bytes(o.label.as_bytes()),
                accessibility_label: bytes(o.accessibility_label.as_bytes()),
            })
        })
    }
}

// --- Line index ---

/// The rows source line `first_line`'s group spans in a window's row store: the row that carries the group's count (`count_row`, standing for `line_count` lines from `first_line`) and the rows after it that stand for none. `first_row` is where the group starts: the counting row, or row 0 for the group of line 0, which also holds the rows before its counting row.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaLineGroup {
    pub first_row: u64,
    pub count_row: u64,
    pub first_line: u64,
    pub line_count: u32,
}

/// The number of source lines in the rows of window `window_id` before store row `index`, or the window's line total for an index at or past the end; 0 for a window the snapshot does not hold. Logarithmic in the row count.
///
/// # Safety
/// `snapshot` must be NULL or live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_editor_snapshot_lines_before(
    snapshot: *const MingaEditorSnapshot,
    window_id: u16,
    index: u64,
) -> u64 {
    // SAFETY: forwarded from the caller.
    unsafe {
        with(snapshot, 0, |s| {
            s.window(window_id)
                .map_or(0, |window| window.store().lines_before(index))
        })
    }
}

/// Writes the group that holds source line `line` of window `window_id`. Returns false when the store holds no more than `line` lines. Logarithmic in the row count.
///
/// # Safety
/// `snapshot` must be NULL or live; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_editor_snapshot_line_group(
    snapshot: *const MingaEditorSnapshot,
    window_id: u16,
    line: u64,
    out: *mut MingaLineGroup,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |s| {
            let store = s.window(window_id)?.store();
            let group = store.group_of_line(line)?;
            let count = store
                .row(usize::try_from(group.index).ok()?)?
                .source_lines();
            Some(MingaLineGroup {
                first_row: if group.lines_before == 0 {
                    0
                } else {
                    group.index
                },
                count_row: group.index,
                first_line: group.lines_before,
                line_count: count,
            })
        })
    }
}

/// Writes the store row the resident anchor (`line`, `offset`) names in window `window_id`: the first row of the line's group plus `offset` rows, while that row is still on the group's first line (`RowStore::resolve_anchor`). Returns false when the store has no such line or the offset leaves it. Logarithmic in the row count, plus the rows of the line's group up to `offset`.
///
/// # Safety
/// `snapshot` must be NULL or live; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_editor_snapshot_resolve_anchor(
    snapshot: *const MingaEditorSnapshot,
    window_id: u16,
    line: u32,
    offset: u32,
    out: *mut u64,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |s| {
            s.window(window_id)?
                .store()
                .resolve_anchor(line, offset)
                .map(|resolved| resolved.row)
        })
    }
}

/// Writes the clamped visible rank of a requested anchor in the committed resident window. Returns false for a missing, windowed or empty window, or a target hidden by a fold.
///
/// # Safety
/// `snapshot` must be NULL or live; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_editor_snapshot_resident_clamped_rank(
    snapshot: *const MingaEditorSnapshot,
    window_id: u16,
    line: u32,
    offset: u16,
    out: *mut u64,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |s| {
            s.window(window_id)?
                .resident_clamped_rank(line, offset)
                .map(|rank| rank as u64)
        })
    }
}

/// Writes the source line store row `index` of window `window_id` is on now: in a windowed store the line it was sent with; in a resident store the first line of its group, so a row that stands for no line (a wrap continuation, a virtual line, a block) is on the line of the counting row before it, and a row before every counting row is on line 0. Returns false for a row the store does not hold. Logarithmic in the row count.
///
/// # Safety
/// `snapshot` must be NULL or live; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_editor_snapshot_row_line(
    snapshot: *const MingaEditorSnapshot,
    window_id: u16,
    index: u64,
    out: *mut u64,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |s| {
            let window = s.window(window_id)?;
            let row = window.store().row(usize::try_from(index).ok()?)?;
            Some(row_line(window, index, row))
        })
    }
}

/// The source line `row`, store row `index` of `window`, is on now, as `minga_editor_snapshot_row_line` reports it.
fn row_line(window: &Window, index: u64, row: &Row) -> u64 {
    if window.mode() == StoreMode::Windowed {
        return u64::from(row.sent_buf_line());
    }
    let store = window.store();
    let before = store.lines_before(index);
    if row.source_lines() > 0 || before == 0 {
        return before;
    }
    store
        .group_of_line(before - 1)
        .map_or(before, |group| group.lines_before)
}

/// One store row's header: what identifies its rendering, and the source line it is on now.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaRowHeader {
    pub row_id: u64,
    /// The source line the row is on now, as `minga_editor_snapshot_row_line` reports it.
    pub line: u64,
    pub content_hash: u32,
    pub source_lines: u32,
    /// 0=normal, 1=fold_start, 2=virtual, 3=block_decoration, 4=wrap_continuation.
    pub row_type: u8,
}

/// Writes the headers of up to `capacity` store rows of window `window_id`, from store index `start` on, into `out`, and returns how many it wrote, which is fewer at the end of the store. One call reads a run of rows without their text or spans: logarithmic in the row count to find the first, and constant for each row after it.
///
/// # Safety
/// `snapshot` must be NULL or live; `out` must have room for `capacity` values, or be NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_editor_snapshot_row_headers(
    snapshot: *const MingaEditorSnapshot,
    window_id: u16,
    start: usize,
    out: *mut MingaRowHeader,
    capacity: usize,
) -> usize {
    if out.is_null() || capacity == 0 {
        return 0;
    }
    // SAFETY: forwarded from the caller.
    unsafe {
        with(snapshot, 0, |s| {
            let Some(window) = s.window(window_id) else {
                return 0;
            };
            let store = window.store();
            let end = store.len().min(start.saturating_add(capacity));
            if start >= end {
                return 0;
            }
            let resident = window.mode() != StoreMode::Windowed;
            let mut lines_before = if resident {
                store.lines_before(start as u64)
            } else {
                0
            };
            let mut line = 0;
            let mut written = 0;
            for (offset, row) in store
                .rows()
                .focus()
                .narrow(start..end)
                .into_iter()
                .enumerate()
            {
                if offset == 0 {
                    line = row_line(window, start as u64, row);
                } else if !resident {
                    line = u64::from(row.sent_buf_line());
                } else if row.source_lines() > 0 {
                    line = lines_before;
                }
                if resident {
                    lines_before += u64::from(row.source_lines());
                }
                // SAFETY: `written < capacity`, and the caller guarantees `out` has room for `capacity` values.
                out.add(written).write(MingaRowHeader {
                    row_id: row.row_id(),
                    line,
                    content_hash: row.content_hash(),
                    source_lines: row.source_lines(),
                    row_type: row.row_type(),
                });
                written += 1;
            }
            written
        })
    }
}

/// The first store row of source line `line` in window `window_id`, or the window's row count when no row has it. A windowed store searches the lines its rows were sent with, which never go down; a resident store returns the first row of the line's group, which a closed fold may hide. Returns 0 for a window the snapshot does not hold. Logarithmic in the row count (squared, for a windowed store's binary search over its persistent rows).
///
/// # Safety
/// `snapshot` must be NULL or live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_editor_snapshot_first_row_of_line(
    snapshot: *const MingaEditorSnapshot,
    window_id: u16,
    line: u32,
) -> u64 {
    // SAFETY: forwarded from the caller.
    unsafe {
        with(snapshot, 0, |s| {
            let Some(window) = s.window(window_id) else {
                return 0;
            };
            let store = window.store();
            let count = store.len() as u64;
            if window.mode() != StoreMode::Windowed {
                return match store.group_of_line(u64::from(line)) {
                    Some(group) if group.lines_before == 0 => 0,
                    Some(group) => group.index,
                    None => count,
                };
            }
            let (mut low, mut high) = (0usize, store.len());
            while low < high {
                let middle = low + (high - low) / 2;
                match store.row(middle) {
                    Some(row) if row.sent_buf_line() < line => low = middle + 1,
                    _ => high = middle,
                }
            }
            low as u64
        })
    }
}

// --- Resident semantics ---

/// What the last `gui_resident_semantics` left for a resident window. Rows are store indices; `selection_type` is the wire byte (0 when there is no selection).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaResidentSemantics {
    pub content_epoch: u32,
    pub revision: u32,
    pub row_revision: u32,
    pub row_count: u32,
    pub first_row_id: u64,
    pub last_row_id: u64,
    pub cursor_eligible: bool,
    pub cursor_row: u32,
    pub cursor_col: u16,
    pub has_cursorline: bool,
    pub cursorline_row: u32,
    pub cursorline_rgb: u32,
    pub has_selection: bool,
    pub selection_type: u8,
    pub selection_start_row: u32,
    pub selection_start_col: u16,
    pub selection_end_row: u32,
    pub selection_end_col: u16,
    pub tab_width: u8,
    pub active_guide_col: u16,
    pub guide_col_count: usize,
}

/// A resident diagnostic in store rows. `severity` is the wire byte.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaResidentDiagnostic {
    pub start_row: u32,
    pub start_col: u16,
    pub end_row: u32,
    pub end_col: u16,
    pub severity: u8,
}

/// Writes window `window_id`'s resident semantics. Returns false when it holds none.
///
/// # Safety
/// `snapshot` must be NULL or live; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_editor_snapshot_semantics(
    snapshot: *const MingaEditorSnapshot,
    window_id: u16,
    out: *mut MingaResidentSemantics,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |s| {
            let sem = s.semantics(window_id)?;
            let mut value = MingaResidentSemantics {
                content_epoch: sem.content_epoch(),
                revision: sem.revision(),
                row_revision: sem.row_revision(),
                row_count: sem.row_count(),
                first_row_id: sem.first_row_id(),
                last_row_id: sem.last_row_id(),
                cursor_eligible: sem.cursor_eligible(),
                cursor_row: sem.cursor_row(),
                cursor_col: sem.cursor_col(),
                tab_width: sem.tab_width(),
                active_guide_col: sem.active_guide_col(),
                guide_col_count: sem.guide_cols().len(),
                ..MingaResidentSemantics::default()
            };
            if let Some(cursorline) = sem.cursorline() {
                value.has_cursorline = true;
                value.cursorline_row = cursorline.row;
                value.cursorline_rgb = cursorline.bg;
            }
            if let Some(selection) = sem.selection() {
                value.has_selection = true;
                value.selection_type = selection.selection_type.to_wire();
                value.selection_start_row = selection.start_row;
                value.selection_start_col = selection.start_col;
                value.selection_end_row = selection.end_row;
                value.selection_end_col = selection.end_col;
            }
            Some(value)
        })
    }
}

/// Writes resident guide column `index` of window `window_id`.
///
/// # Safety
/// `snapshot` must be NULL or live; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_editor_snapshot_semantics_guide_col(
    snapshot: *const MingaEditorSnapshot,
    window_id: u16,
    index: usize,
    out: *mut u16,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |s| {
            s.semantics(window_id)?.guide_cols().get(index).copied()
        })
    }
}

/// Writes the indent-guide level of store row `row` of window `window_id`.
///
/// # Safety
/// `snapshot` must be NULL or live; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_editor_snapshot_semantics_guide_level(
    snapshot: *const MingaEditorSnapshot,
    window_id: u16,
    row: usize,
    out: *mut u16,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |s| {
            s.semantics(window_id)?.guide_levels().get(row).copied()
        })
    }
}

/// The number of resident diagnostics that cover store row `row` of window `window_id`; read them with `minga_editor_snapshot_semantics_diagnostics`.
///
/// # Safety
/// `snapshot` must be NULL or live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_editor_snapshot_semantics_diagnostic_count(
    snapshot: *const MingaEditorSnapshot,
    window_id: u16,
    row: u32,
) -> usize {
    // SAFETY: forwarded from the caller.
    unsafe {
        with(snapshot, 0, |s| {
            s.semantics(window_id)
                .map_or(0, |sem| sem.diagnostics_covering(row).len())
        })
    }
}

/// Writes up to `capacity` of the resident diagnostics covering store row `row` of window `window_id` into `out`, by first row and then in the order sent, and returns how many it wrote. The covering set is found once per call, so read a row's diagnostics in one call sized by `minga_editor_snapshot_semantics_diagnostic_count`.
///
/// # Safety
/// `snapshot` must be NULL or live; `out` must have room for `capacity` values, or be NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_editor_snapshot_semantics_diagnostics(
    snapshot: *const MingaEditorSnapshot,
    window_id: u16,
    row: u32,
    out: *mut MingaResidentDiagnostic,
    capacity: usize,
) -> usize {
    if out.is_null() || capacity == 0 {
        return 0;
    }
    // SAFETY: forwarded from the caller.
    unsafe {
        with(snapshot, 0, |s| {
            let Some(semantics) = s.semantics(window_id) else {
                return 0;
            };
            let mut written = 0;
            for d in semantics
                .diagnostics_covering(row)
                .into_iter()
                .take(capacity)
            {
                // SAFETY: `written < capacity`, and the caller guarantees `out` has room for `capacity` values.
                out.add(written).write(MingaResidentDiagnostic {
                    start_row: d.start_row,
                    start_col: d.start_col,
                    end_row: d.end_row,
                    end_col: d.end_col,
                    severity: d.severity.to_wire(),
                });
                written += 1;
            }
            written
        })
    }
}

/// The number of resident annotations on store row `row` of window `window_id`.
///
/// # Safety
/// `snapshot` must be NULL or live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_editor_snapshot_semantics_annotation_count(
    snapshot: *const MingaEditorSnapshot,
    window_id: u16,
    row: u32,
) -> usize {
    // SAFETY: forwarded from the caller.
    unsafe {
        with(snapshot, 0, |s| {
            s.semantics(window_id)
                .map_or(0, |sem| sem.annotations_at(row).len())
        })
    }
}

/// Writes resident annotation `index` on store row `row` of window `window_id`. Its `row` is `row`.
///
/// # Safety
/// `snapshot` must be NULL or live; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_editor_snapshot_semantics_annotation(
    snapshot: *const MingaEditorSnapshot,
    window_id: u16,
    row: u32,
    index: usize,
    out: *mut MingaWindowAnnotation,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |s| {
            let a = s.semantics(window_id)?.annotations_at(row).get(index)?;
            Some(MingaWindowAnnotation {
                row,
                kind: a.kind,
                fg: a.fg,
                bg: a.bg,
                text: bytes(a.text.as_bytes()),
            })
        })
    }
}

// --- What the chrome keeps beside a window ---

/// What the chrome keeps beside window `window_id`, apart from its gutter and guides. A `has_*` flag false means the window holds no such value. The pane label strings are the bytes the BEAM sent; `file_identity_flags` is the wire byte. The accessibility label and ranges are the last whole window command's section, and the accessible cursor the last one an accessibility section or an overlay delta named.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaPaneChrome {
    pub has_presentation_id: bool,
    pub presentation_id: u64,
    pub has_file_identity: bool,
    pub file_identity_flags: u8,
    pub file_basename: MingaBytes,
    pub file_directory: MingaBytes,
    pub file_qualifier: MingaBytes,
    pub has_file_icon: bool,
    pub file_icon: MingaBytes,
    pub file_icon_rgb: u32,
    pub has_review_source: bool,
    pub review_source_ordinal: u32,
    pub review_source_total: u32,
    pub review_source_path: MingaBytes,
    pub accessibility_generation: u64,
    pub has_accessibility: bool,
    pub accessibility_label: MingaBytes,
    pub accessibility_range_count: usize,
    pub has_accessibility_cursor: bool,
    pub accessibility_cursor_row: u16,
    pub accessibility_cursor_utf16: u32,
    pub minga_cursor_count: usize,
}

/// One accessibility selection range, row-local UTF-16.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaAccessibilityRange {
    pub row: u16,
    pub start_utf16: u32,
    pub end_utf16: u32,
}

/// One task cursor, in the row with id `row_id`. Its strings are the bytes the BEAM sent.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaTaskCursor {
    pub row_id: u64,
    pub column: u32,
    pub label_column: u32,
    pub title: MingaBytes,
    pub target: MingaBytes,
    pub label: MingaBytes,
}

/// Writes what the chrome keeps beside window `window_id`. Returns false when the chrome holds nothing for it.
///
/// # Safety
/// `snapshot` must be NULL or live; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_editor_snapshot_pane_chrome(
    snapshot: *const MingaEditorSnapshot,
    window_id: u16,
    out: *mut MingaPaneChrome,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |s| {
            let w = s.chrome(window_id)?;
            let mut value = MingaPaneChrome {
                has_presentation_id: w.presentation_id.is_some(),
                presentation_id: w.presentation_id.unwrap_or(0),
                accessibility_generation: w.accessibility_generation,
                minga_cursor_count: w.minga_cursors.len(),
                ..MingaPaneChrome::default()
            };
            if let Some(identity) = &w.file_identity {
                value.has_file_identity = true;
                value.file_identity_flags = identity.flags;
                value.file_basename = bytes(&identity.basename);
                value.file_directory = bytes(&identity.directory);
                value.file_qualifier = bytes(&identity.qualifier);
            }
            if let Some(icon) = &w.file_icon {
                value.has_file_icon = true;
                value.file_icon = bytes(&icon.icon);
                value.file_icon_rgb = icon.color;
            }
            if let Some(source) = &w.review_source {
                value.has_review_source = true;
                value.review_source_ordinal = source.ordinal;
                value.review_source_total = source.total;
                value.review_source_path = bytes(&source.path);
            }
            if let Some(accessibility) = w.accessibility.as_deref() {
                value.has_accessibility = true;
                value.accessibility_label = bytes(&accessibility.label);
                value.accessibility_range_count = accessibility.selection_ranges.len();
            }
            if let Some((row, utf16)) = w.accessibility_cursor {
                value.has_accessibility_cursor = true;
                value.accessibility_cursor_row = row;
                value.accessibility_cursor_utf16 = utf16;
            }
            Some(value)
        })
    }
}

/// Writes accessibility selection range `index` of window `window_id`.
///
/// # Safety
/// `snapshot` must be NULL or live; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_editor_snapshot_accessibility_range(
    snapshot: *const MingaEditorSnapshot,
    window_id: u16,
    index: usize,
    out: *mut MingaAccessibilityRange,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |s| {
            let range = s
                .chrome(window_id)?
                .accessibility
                .as_deref()?
                .selection_ranges
                .get(index)?;
            Some(MingaAccessibilityRange {
                row: range.row,
                start_utf16: range.start_utf16,
                end_utf16: range.end_utf16,
            })
        })
    }
}

/// Writes task cursor `index` of window `window_id`, primary first.
///
/// # Safety
/// `snapshot` must be NULL or live; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_editor_snapshot_task_cursor(
    snapshot: *const MingaEditorSnapshot,
    window_id: u16,
    index: usize,
    out: *mut MingaTaskCursor,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |s| {
            let c = s.chrome(window_id)?.minga_cursors.get(index)?;
            Some(MingaTaskCursor {
                row_id: c.row_id,
                column: c.column,
                label_column: c.label_column,
                title: bytes(&c.title),
                target: bytes(&c.target),
                label: bytes(&c.label),
            })
        })
    }
}

// --- Gutter ---

/// Window `window_id`'s committed gutter. `line_number_style` is the wire byte. A resident gutter's entries are the exceptions to its defaults, keyed by source line; a dense gutter's are keyed by the line each entry names, the first entry for a line winning. The overview and review marks are read in bulk, each with one call; their ids let a reader keep the marks it already read.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaEditorGutter {
    pub content_row: u16,
    pub content_col: u16,
    pub content_height: u16,
    pub content_width: u16,
    pub is_active: bool,
    pub has_config: bool,
    pub cursor_line: u32,
    pub line_number_style: u8,
    pub line_number_width: u16,
    pub sign_col_width: u16,
    pub entry_count: usize,
    pub dense_entry_count: usize,
    pub is_resident: bool,
    pub resident_content_epoch: u32,
    pub resident_line_count: u32,
    pub has_cursor_diagnostic: bool,
    pub cursor_diagnostic: MingaBytes,
    pub has_overview: bool,
    pub overview_revision: u64,
    pub overview_mark_count: usize,
    /// The identity of the committed overview marks. Two snapshots alive at the same time report the same id exactly when they share the marks, as a retain or a frame that sent no gutter keeps them.
    pub overview_marks_id: usize,
    pub review_mark_count: usize,
    /// The identity of the committed review marks, compared as `overview_marks_id` is.
    pub review_marks_id: usize,
    pub has_authorship: bool,
}

/// One gutter entry. `sign_text` is the bytes the BEAM sent.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaGutterEntry {
    pub buf_line: u32,
    pub display_type: u8,
    pub sign_type: u8,
    pub fold_end_line: u32,
    pub sign_rgb: u32,
    pub sign_text: MingaBytes,
}

/// One diagnostic overview mark: a source line and the wire severity byte.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaOverviewMark {
    pub line: u32,
    pub severity: u8,
}

/// One review row mark: the exact row id and the wire kind byte (1 removed, 2 added).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaReviewMark {
    pub row_id: u64,
    pub kind: u8,
}

/// Writes window `window_id`'s gutter. Returns false when the window has none.
///
/// # Safety
/// `snapshot` must be NULL or live; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_editor_snapshot_gutter(
    snapshot: *const MingaEditorSnapshot,
    window_id: u16,
    out: *mut MingaEditorGutter,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |s| {
            let g = s.gutter(window_id)?;
            let (has_cursor_diagnostic, cursor_diagnostic) =
                optional_bytes(g.cursor_diagnostic.as_deref());
            let (is_resident, (resident_content_epoch, resident_line_count)) = match g.resident {
                Some(identity) => (true, identity),
                None => (false, (0, 0)),
            };
            Some(MingaEditorGutter {
                content_row: g.window.content_row,
                content_col: g.window.content_col,
                content_height: g.window.content_height,
                content_width: g.window.content_width,
                is_active: g.window.is_active != 0,
                has_config: g.cursor_line.is_some(),
                cursor_line: g.cursor_line.unwrap_or(0),
                line_number_style: g.number_style.to_wire(),
                line_number_width: g.layout.line_number_width,
                sign_col_width: g.layout.sign_col_width,
                entry_count: g.entries.len(),
                dense_entry_count: g.dense_entries.len(),
                is_resident,
                resident_content_epoch,
                resident_line_count,
                has_cursor_diagnostic,
                cursor_diagnostic,
                has_overview: g.overview_revision.is_some(),
                overview_revision: g.overview_revision.unwrap_or(0),
                overview_mark_count: g.overview_marks.len(),
                overview_marks_id: Arc::as_ptr(&g.overview_marks).cast::<u8>() as usize,
                review_mark_count: g.review_marks.len(),
                review_marks_id: Arc::as_ptr(&g.review_marks).cast::<u8>() as usize,
                has_authorship: g.authorship.is_some(),
            })
        })
    }
}

fn gutter_entry(e: &GutterEntry) -> MingaGutterEntry {
    MingaGutterEntry {
        buf_line: e.buf_line,
        display_type: e.display_type,
        sign_type: e.sign_type,
        fold_end_line: e.fold_end_line,
        sign_rgb: e.sign_fg,
        sign_text: bytes(&e.sign_text),
    }
}

/// Writes the gutter entry window `window_id`'s gutter holds for source line `line`.
///
/// # Safety
/// `snapshot` must be NULL or live; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_editor_snapshot_gutter_entry(
    snapshot: *const MingaEditorSnapshot,
    window_id: u16,
    line: u32,
    out: *mut MingaGutterEntry,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |s| {
            s.gutter(window_id)?.entries.get(&line).map(gutter_entry)
        })
    }
}

/// Writes entry `index` of window `window_id`'s dense gutter, in the order sent: the entry for store row `index` of its windowed rows. Returns false for a resident gutter, which has no dense entries.
///
/// # Safety
/// `snapshot` must be NULL or live; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_editor_snapshot_gutter_dense_entry(
    snapshot: *const MingaEditorSnapshot,
    window_id: u16,
    index: usize,
    out: *mut MingaGutterEntry,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |s| {
            s.gutter(window_id)?
                .dense_entries
                .get(index)
                .map(gutter_entry)
        })
    }
}

/// Writes up to `capacity` of window `window_id`'s diagnostic overview marks into `out`, ascending by line, and returns how many it wrote. Size `out` by the gutter's `overview_mark_count`.
///
/// # Safety
/// `snapshot` must be NULL or live; `out` must have room for `capacity` values, or be NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_editor_snapshot_overview_marks(
    snapshot: *const MingaEditorSnapshot,
    window_id: u16,
    out: *mut MingaOverviewMark,
    capacity: usize,
) -> usize {
    // SAFETY: forwarded from the caller.
    unsafe {
        write_marks(
            snapshot,
            window_id,
            out,
            capacity,
            |g| &g.overview_marks,
            |m| MingaOverviewMark {
                line: m.line,
                severity: m.severity,
            },
        )
    }
}

/// Writes up to `capacity` of window `window_id`'s review marks into `out`, in the order sent, and returns how many it wrote. Size `out` by the gutter's `review_mark_count`.
///
/// # Safety
/// `snapshot` must be NULL or live; `out` must have room for `capacity` values, or be NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_editor_snapshot_review_marks(
    snapshot: *const MingaEditorSnapshot,
    window_id: u16,
    out: *mut MingaReviewMark,
    capacity: usize,
) -> usize {
    // SAFETY: forwarded from the caller.
    unsafe {
        write_marks(
            snapshot,
            window_id,
            out,
            capacity,
            |g| &g.review_marks,
            |m| MingaReviewMark {
                row_id: m.row_id,
                kind: m.kind,
            },
        )
    }
}

/// Writes up to `capacity` of the marks `marks` picks from window `window_id`'s gutter into `out`, and returns how many it wrote.
///
/// # Safety
/// `snapshot` must be NULL or live; `out` must have room for `capacity` values, or be NULL.
unsafe fn write_marks<M, T>(
    snapshot: *const MingaEditorSnapshot,
    window_id: u16,
    out: *mut T,
    capacity: usize,
    marks: impl Fn(&Gutter) -> &Arc<[M]>,
    convert: impl Fn(&M) -> T,
) -> usize {
    if out.is_null() || capacity == 0 {
        return 0;
    }
    // SAFETY: forwarded from the caller.
    unsafe {
        with(snapshot, 0, |s| {
            let Some(gutter) = s.gutter(window_id) else {
                return 0;
            };
            let mut written = 0;
            for mark in marks(gutter).iter().take(capacity) {
                // SAFETY: `written < capacity`, and the caller guarantees `out` has room for `capacity` values.
                out.add(written).write(convert(mark));
                written += 1;
            }
            written
        })
    }
}

/// Window `window_id`'s committed authorship, or NULL when its gutter carries none. Read it with the `minga_authorship_*` accessors; it borrows from the snapshot.
///
/// # Safety
/// `snapshot` must be NULL or live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_editor_snapshot_authorship(
    snapshot: *const MingaEditorSnapshot,
    window_id: u16,
) -> *const Authorship {
    // SAFETY: forwarded from the caller.
    unsafe {
        with(snapshot, ptr::null(), |s| {
            s.gutter(window_id)
                .and_then(|g| g.authorship.as_deref())
                .map_or(ptr::null(), ptr::from_ref)
        })
    }
}

// --- Indent guides ---

/// Window `window_id`'s last `gui_indent_guides`: the tab width, the guide that holds the cursor (0xFFFF for none) and the counts of its guide columns and per-line levels. `has_levels` is false when the payload ended after the guide columns.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaIndentGuides {
    pub tab_width: u8,
    pub active_guide_col: u16,
    pub guide_col_count: usize,
    pub has_levels: bool,
    pub level_count: usize,
}

/// Writes window `window_id`'s indent guides. Returns false when it has none.
///
/// # Safety
/// `snapshot` must be NULL or live; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_editor_snapshot_indent_guides(
    snapshot: *const MingaEditorSnapshot,
    window_id: u16,
    out: *mut MingaIndentGuides,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |s| {
            let g = s.chrome(window_id)?.guides.as_deref()?;
            Some(MingaIndentGuides {
                tab_width: g.tab_width,
                active_guide_col: g.active_guide_col,
                guide_col_count: g.guide_cols.len(),
                has_levels: g.indent_levels.is_some(),
                level_count: g.indent_levels.as_ref().map_or(0, Vec::len),
            })
        })
    }
}

/// Writes guide column `index` of window `window_id`'s indent guides.
///
/// # Safety
/// `snapshot` must be NULL or live; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_editor_snapshot_indent_guide_col(
    snapshot: *const MingaEditorSnapshot,
    window_id: u16,
    index: usize,
    out: *mut u16,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |s| {
            s.chrome(window_id)?
                .guides
                .as_deref()?
                .guide_cols
                .get(index)
                .copied()
        })
    }
}

/// Writes the indent level of visible line `index` of window `window_id`'s indent guides.
///
/// # Safety
/// `snapshot` must be NULL or live; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_editor_snapshot_indent_level(
    snapshot: *const MingaEditorSnapshot,
    window_id: u16,
    index: usize,
    out: *mut u8,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |s| {
            s.chrome(window_id)?
                .guides
                .as_deref()?
                .indent_levels
                .as_ref()?
                .get(index)
                .copied()
        })
    }
}

#[cfg(test)]
mod tests;
