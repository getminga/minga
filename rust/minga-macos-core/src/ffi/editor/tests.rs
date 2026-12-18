//! The editor snapshot reads back exactly what the committed model and chrome hold: every accessor is compared with the model after each frame of generated sequences, and a hand-made frame covers what the generator does not send (gutter marks, indent guides, split separators, pane labels, accessibility and task cursors, and the editor-wide settings).

use std::slice;

use minga_model::connection::{Delivery, Frame as Delivered};
use minga_reference::bugs::text_window;
use minga_reference::build::theme;
use minga_reference::frame::{Frame as ReferenceFrame, FrameEnd as ReferenceEnd};
use minga_reference::generate::full_window;
use minga_reference::harness::generated_frames;
use minga_reference::state::StoreMode as ReferenceMode;
use minga_wire::Command;
use minga_wire::generated::messages::{
    AccessibilityRange, GuiGutter, GuiGutterConfig, GuiGutterCursorDiagnostic,
    GuiGutterDiagnosticOverview, GuiGutterSep, GuiGutterWindow, GuiWindowContentAccessibility,
    GuiWindowContentFileIdentity, GuiWindowContentMingaCursor, GutterDiagnosticMark, GutterEntry,
    GutterReviewMark, PaneFileIdentity, PaneMingaCursor,
};
use minga_wire::hand::gui_indent_guides::GuiIndentGuides;
use minga_wire::hand::gui_split_separators::{
    GuiSplitSeparators, HorizontalSeparator, VerticalSeparator,
};
use minga_wire::hand::gui_text_presentation::GuiTextPresentation;
use minga_wire::hand::presentation_target::PresentationTarget;
use minga_wire::hand::set_cursor_shape::{CursorShape, SetCursorShape};

use super::super::{minga_core_free, minga_core_new};
use super::*;
use crate::state::{SettleStep, SwiftInput};

struct Session(*mut MingaCoreHandle);

impl Session {
    fn new() -> Self {
        Session(minga_core_new())
    }

    fn core(&mut self) -> &mut crate::state::MingaCore {
        // SAFETY: the handle is live for the session's lifetime and only this test touches it.
        &mut unsafe { &mut *self.0 }.0
    }

    /// Delivers `frame` as the reader thread would and settles it with no Swift check. Returns whether it committed.
    fn apply(&mut self, frame: &ReferenceFrame) -> bool {
        let ReferenceEnd::Commit(commit) = frame.end() else {
            return false;
        };
        let before = self.core().revision();
        self.core().receive(vec![Delivery::Frame(Delivered {
            begin: frame.begin().clone(),
            commands: frame.commands().to_vec(),
            commit: commit.clone(),
        })]);
        while !matches!(
            self.core().settle_step(SwiftInput::CoreOnly),
            SettleStep::Exhausted | SettleStep::Unmatched
        ) {}
        while self.core().take_outbound().is_some() {}
        self.core().revision() != before
    }

    fn snapshot(&self) -> *mut MingaEditorSnapshot {
        // SAFETY: the handle is live.
        unsafe { minga_core_editor_snapshot(self.0) }
    }
}

impl Drop for Session {
    fn drop(&mut self) {
        // SAFETY: the session owns the handle.
        unsafe { minga_core_free(self.0) }
    }
}

/// The bytes a borrowed pointer names.
fn text(value: MingaBytes) -> Vec<u8> {
    if value.len == 0 {
        return Vec::new();
    }
    // SAFETY: the pointer borrows from a snapshot the caller keeps alive.
    unsafe { slice::from_raw_parts(value.ptr, value.len) }.to_vec()
}

fn read<T: Default>(f: impl FnOnce(*mut T) -> bool) -> Option<T> {
    let mut out = T::default();
    f(&mut out).then_some(out)
}

fn same_rect(a: MingaRect, b: &Rect) -> bool {
    (a.row, a.col, a.width, a.height) == (b.row, b.col, b.width, b.height)
}

/// Checks every accessor of `snapshot` against what the session's core holds now.
///
/// # Safety
/// `snapshot` must be live and taken from `session` with no frame applied since.
unsafe fn assert_parity(session: &mut Session, snapshot: *const MingaEditorSnapshot) {
    let committed = session.core().committed().clone();
    let chrome = session.core().chrome_snapshot();
    let active = session.core().active_window_id();
    // SAFETY: the caller guarantees a live snapshot; every borrowed pointer is read before it is freed.
    unsafe {
        let ids: Vec<u16> = committed.windows().keys().copied().collect();
        assert_eq!(minga_editor_snapshot_window_count(snapshot), ids.len());
        for (index, id) in ids.iter().enumerate() {
            assert_eq!(
                read(|out| minga_editor_snapshot_window_id(snapshot, index, out)),
                Some(*id)
            );
        }
        assert!(read(|out| minga_editor_snapshot_window_id(snapshot, ids.len(), out)).is_none());
        assert_eq!(
            read(|out| minga_editor_snapshot_active_window_id(snapshot, out)),
            active
        );

        for (&id, window) in committed.windows() {
            let header = read(|out| minga_editor_snapshot_window(snapshot, id, out)).unwrap();
            let cursor = window.cursor();
            assert_eq!(header.window_id, id);
            assert_eq!(header.content_epoch, window.content_epoch());
            assert_eq!(
                (
                    header.cursor_visible,
                    header.cursor_row,
                    header.cursor_col,
                    header.cursor_shape
                ),
                (cursor.visible, cursor.row, cursor.col, cursor.shape)
            );
            assert_eq!(header.scroll_left, window.scroll_left());
            assert_eq!(header.row_count, window.store().len());
            assert_eq!(header.line_total, window.store().line_total());
            assert_eq!(
                header.has_selection.then_some((
                    header.selection_type,
                    header.selection_start_row,
                    header.selection_start_col,
                    header.selection_end_row,
                    header.selection_end_col
                )),
                window.selection().map(|s| (
                    s.type_,
                    s.start_row,
                    s.start_col,
                    s.end_row,
                    s.end_col
                ))
            );
            assert_eq!(
                header
                    .has_cursorline
                    .then_some((header.cursorline_row, header.cursorline_rgb)),
                window.cursorline().map(|c| (c.row, c.bg))
            );
            assert_eq!(
                header
                    .has_anchor
                    .then_some((header.anchor_row, header.anchor_line)),
                window.anchor().map(|a| (a.row, a.line))
            );
            assert_eq!(
                header.source_line_shifts_known,
                window.source_line_shifts_known()
            );
            assert_eq!(header.has_semantics, window.semantics().is_some());
            assert_line_index(snapshot, id, window, &header);

            for index in 0..window.store().len() {
                let row = window.store().row(index).unwrap();
                let view = read(|out| minga_editor_snapshot_row(snapshot, id, index, out)).unwrap();
                let bytes = if view.text_len == 0 {
                    Vec::new()
                } else {
                    slice::from_raw_parts(view.text_ptr, view.text_len).to_vec()
                };
                assert_eq!(bytes, row.text().as_bytes());
                // Zero-copy: the pointer is the model's own text.
                if !row.text().is_empty() {
                    assert_eq!(view.text_ptr, row.text().as_ptr());
                }
                assert_eq!(
                    (
                        view.row_type,
                        view.row_id,
                        view.buf_line,
                        view.content_hash,
                        view.source_lines
                    ),
                    (
                        row.row_type(),
                        row.row_id(),
                        row.sent_buf_line(),
                        row.content_hash(),
                        row.source_lines()
                    )
                );
                let by_id =
                    read(|out| minga_editor_snapshot_row_by_id(snapshot, id, row.row_id(), out));
                assert!(by_id.is_some());
                assert_eq!(view.span_count, row.spans().len());
                let mut spans = vec![MingaRowSpan::default(); view.span_count];
                assert_eq!(
                    minga_editor_snapshot_row_spans(
                        snapshot,
                        id,
                        index,
                        spans.as_mut_ptr(),
                        spans.len()
                    ),
                    row.spans().len()
                );
                for (got, span) in spans.iter().zip(row.spans().iter()) {
                    assert_eq!(
                        (
                            got.start_col,
                            got.end_col,
                            got.fg,
                            got.bg,
                            got.attrs,
                            got.font_weight,
                            got.font_id
                        ),
                        (
                            span.start_col,
                            span.end_col,
                            span.fg,
                            span.bg,
                            span.attrs,
                            span.font_weight,
                            span.font_id
                        )
                    );
                }
                assert_eq!(view.inline_object_count, row.inline_objects().len());
                for (o, object) in row.inline_objects().iter().enumerate() {
                    let got = read(|out| {
                        minga_editor_snapshot_row_inline_object(snapshot, id, index, o, out)
                    })
                    .unwrap();
                    assert_eq!(
                        (got.start_col, got.end_col, got.kind, got.object_id),
                        (
                            object.start_col,
                            object.end_col,
                            object.kind,
                            object.object_id
                        )
                    );
                    assert_eq!(text(got.label), object.label.as_bytes());
                    assert_eq!(
                        text(got.accessibility_label),
                        object.accessibility_label.as_bytes()
                    );
                }
            }
            assert!(
                read(|out| minga_editor_snapshot_row(snapshot, id, window.store().len(), out))
                    .is_none()
            );

            assert_eq!(header.hidden_range_count, window.hidden_rows().len());
            for (i, range) in window.hidden_rows().iter().enumerate() {
                let got =
                    read(|out| minga_editor_snapshot_hidden_range(snapshot, id, i, out)).unwrap();
                assert_eq!(
                    (got.start_row, got.row_count),
                    (u64::from(range.start_row), u64::from(range.row_count))
                );
            }
            assert_eq!(header.search_match_count, window.search_matches().len());
            for (i, m) in window.search_matches().iter().enumerate() {
                let got =
                    read(|out| minga_editor_snapshot_search_match(snapshot, id, i, out)).unwrap();
                assert_eq!(
                    (got.start_row, got.start_col, got.end_col, got.kind),
                    (m.row, m.start_col, m.end_col, m.is_current)
                );
            }
            assert_eq!(header.diagnostic_count, window.diagnostic_ranges().len());
            for (i, d) in window.diagnostic_ranges().iter().enumerate() {
                let got =
                    read(|out| minga_editor_snapshot_diagnostic(snapshot, id, i, out)).unwrap();
                assert_eq!(
                    (
                        got.start_row,
                        got.start_col,
                        got.end_row,
                        got.end_col,
                        got.kind
                    ),
                    (d.start_row, d.start_col, d.end_row, d.end_col, d.severity)
                );
            }
            assert_eq!(
                header.document_highlight_count,
                window.document_highlights().len()
            );
            for (i, h) in window.document_highlights().iter().enumerate() {
                let got =
                    read(|out| minga_editor_snapshot_document_highlight(snapshot, id, i, out))
                        .unwrap();
                assert_eq!(
                    (
                        got.start_row,
                        got.start_col,
                        got.end_row,
                        got.end_col,
                        got.kind
                    ),
                    (h.start_row, h.start_col, h.end_row, h.end_col, h.kind)
                );
            }
            assert_eq!(header.annotation_count, window.annotations().len());
            for (i, a) in window.annotations().iter().enumerate() {
                let got =
                    read(|out| minga_editor_snapshot_annotation(snapshot, id, i, out)).unwrap();
                assert_eq!(
                    (got.row, got.kind, got.fg, got.bg),
                    (u32::from(a.row), a.kind, a.fg, a.bg)
                );
                assert_eq!(text(got.text), a.text.as_bytes());
            }
            assert_eq!(
                header.source_line_shift_count,
                window.source_line_shifts().len()
            );
            for (i, shift) in window.source_line_shifts().iter().enumerate() {
                let got = read(|out| minga_editor_snapshot_source_line_shift(snapshot, id, i, out))
                    .unwrap();
                assert_eq!(
                    (
                        got.start_line,
                        got.deleted_lines,
                        got.inserted_lines,
                        got.previous_last_text_line,
                        got.new_last_text_line
                    ),
                    (
                        shift.start_line,
                        shift.deleted_lines,
                        shift.inserted_lines,
                        shift.previous_last_text_line,
                        shift.new_last_text_line
                    )
                );
            }

            let geometry = read(|out| minga_editor_snapshot_geometry(snapshot, id, out));
            assert_eq!(geometry.is_some(), window.geometry().is_some());
            if let (Some(got), Some(g)) = (geometry, window.geometry()) {
                assert!(same_rect(got.total_rect, &g.total_rect));
                assert!(same_rect(got.content_rect, &g.content_rect));
                assert!(same_rect(got.text_rect, &g.text_rect));
                assert!(same_rect(got.gutter_rect, &g.gutter_rect));
                assert!(same_rect(got.clip_rect, &g.clip_rect));
                assert_eq!(
                    (
                        got.window_id,
                        got.viewport_top,
                        got.viewport_left,
                        got.viewport_rows,
                        got.viewport_cols,
                        got.viewport_total_lines,
                        got.viewport_visual_row_offset,
                        got.viewport_total_visual_rows,
                        got.line_number_width,
                        got.sign_col_width
                    ),
                    (
                        g.window_id,
                        g.viewport_top,
                        g.viewport_left,
                        g.viewport_rows,
                        g.viewport_cols,
                        g.viewport_total_lines,
                        g.viewport_visual_row_offset,
                        g.viewport_total_visual_rows,
                        g.line_number_width,
                        g.sign_col_width
                    )
                );
                assert_eq!(got.hit_region_count, g.hit_regions.len());
                for (i, region) in g.hit_regions.iter().enumerate() {
                    let r =
                        read(|out| minga_editor_snapshot_hit_region(snapshot, id, i, out)).unwrap();
                    assert_eq!((r.kind, r.id), (region.kind, region.id));
                    assert!(same_rect(r.rect, &region.rect));
                }
            }
            let scroll = read(|out| minga_editor_snapshot_scroll_presentation(snapshot, id, out));
            assert_eq!(scroll.is_some(), window.scroll_presentation().is_some());
            if let (Some(got), Some(p)) = (scroll, window.scroll_presentation()) {
                assert_eq!(
                    (
                        got.window_id,
                        got.flags,
                        got.anchor_top,
                        got.anchor_left,
                        got.anchor_visual_row_offset,
                        got.visible_start_line,
                        got.visible_end_line,
                        got.overscan_start_line,
                        got.overscan_end_line
                    ),
                    (
                        p.window_id,
                        p.flags,
                        p.anchor_top,
                        p.anchor_left,
                        p.anchor_visual_row_offset,
                        p.visible_start_line,
                        p.visible_end_line,
                        p.overscan_start_line,
                        p.overscan_end_line
                    )
                );
                assert_eq!(
                    (
                        got.content_epoch,
                        got.layout_generation,
                        got.scroll_seq,
                        got.horizontal_pan_ack,
                        got.horizontal_pan_limit,
                        got.scroll_ack,
                        got.authoritative_scroll_seq,
                        got.fold_generation,
                        got.buffer_sequence
                    ),
                    (
                        p.content_epoch,
                        p.layout_generation,
                        p.scroll_seq,
                        p.horizontal_pan_ack,
                        p.horizontal_pan_limit,
                        p.scroll_ack,
                        p.authoritative_scroll_seq,
                        p.fold_generation,
                        p.buffer_sequence
                    )
                );
            }

            let semantics = read(|out| minga_editor_snapshot_semantics(snapshot, id, out));
            assert_eq!(semantics.is_some(), window.semantics().is_some());
            if let (Some(got), Some(sem)) = (semantics, window.semantics()) {
                assert_eq!(
                    (
                        got.content_epoch,
                        got.revision,
                        got.row_revision,
                        got.row_count,
                        got.first_row_id,
                        got.last_row_id
                    ),
                    (
                        sem.content_epoch(),
                        sem.revision(),
                        sem.row_revision(),
                        sem.row_count(),
                        sem.first_row_id(),
                        sem.last_row_id()
                    )
                );
                assert_eq!(
                    (got.cursor_eligible, got.cursor_row, got.cursor_col),
                    (sem.cursor_eligible(), sem.cursor_row(), sem.cursor_col())
                );
                assert_eq!(
                    got.has_cursorline
                        .then_some((got.cursorline_row, got.cursorline_rgb)),
                    sem.cursorline().map(|c| (c.row, c.bg))
                );
                assert_eq!(
                    got.has_selection.then_some((
                        got.selection_type,
                        got.selection_start_row,
                        got.selection_start_col,
                        got.selection_end_row,
                        got.selection_end_col
                    )),
                    sem.selection().map(|s| (
                        s.selection_type.to_wire(),
                        s.start_row,
                        s.start_col,
                        s.end_row,
                        s.end_col
                    ))
                );
                assert_eq!(
                    (got.tab_width, got.active_guide_col, got.guide_col_count),
                    (
                        sem.tab_width(),
                        sem.active_guide_col(),
                        sem.guide_cols().len()
                    )
                );
                for (i, col) in sem.guide_cols().iter().enumerate() {
                    assert_eq!(
                        read(|out| minga_editor_snapshot_semantics_guide_col(snapshot, id, i, out)),
                        Some(*col)
                    );
                }
                for row in 0..sem.row_count() {
                    assert_eq!(
                        read(|out| minga_editor_snapshot_semantics_guide_level(
                            snapshot,
                            id,
                            row as usize,
                            out
                        )),
                        sem.guide_levels().get(row as usize).copied()
                    );
                    let covering = sem.diagnostics_covering(row);
                    assert_eq!(
                        minga_editor_snapshot_semantics_diagnostic_count(snapshot, id, row),
                        covering.len()
                    );
                    let mut read_back = vec![MingaResidentDiagnostic::default(); covering.len()];
                    assert_eq!(
                        minga_editor_snapshot_semantics_diagnostics(
                            snapshot,
                            id,
                            row,
                            read_back.as_mut_ptr(),
                            read_back.len()
                        ),
                        covering.len()
                    );
                    for (got, d) in read_back.iter().zip(&covering) {
                        assert_eq!(
                            (
                                got.start_row,
                                got.start_col,
                                got.end_row,
                                got.end_col,
                                got.severity
                            ),
                            (
                                d.start_row,
                                d.start_col,
                                d.end_row,
                                d.end_col,
                                d.severity.to_wire()
                            )
                        );
                    }
                    let annotations = sem.annotations_at(row);
                    assert_eq!(
                        minga_editor_snapshot_semantics_annotation_count(snapshot, id, row),
                        annotations.len()
                    );
                    for (i, a) in annotations.iter().enumerate() {
                        let got = read(|out| {
                            minga_editor_snapshot_semantics_annotation(snapshot, id, row, i, out)
                        })
                        .unwrap();
                        assert_eq!(
                            (got.row, got.kind, got.fg, got.bg),
                            (row, a.kind, a.fg, a.bg)
                        );
                        assert_eq!(text(got.text), a.text.as_bytes());
                    }
                }
            }
        }

        for (&id, held) in chrome.windows() {
            let pane = read(|out| minga_editor_snapshot_pane_chrome(snapshot, id, out)).unwrap();
            assert_eq!(
                pane.has_presentation_id.then_some(pane.presentation_id),
                held.presentation_id
            );
            assert_eq!(pane.accessibility_generation, held.accessibility_generation);
            assert_eq!(
                pane.has_file_identity.then(|| (
                    pane.file_identity_flags,
                    text(pane.file_basename),
                    text(pane.file_directory),
                    text(pane.file_qualifier)
                )),
                held.file_identity.as_ref().map(|f| (
                    f.flags,
                    f.basename.clone(),
                    f.directory.clone(),
                    f.qualifier.clone()
                ))
            );
            assert_eq!(
                pane.has_accessibility.then(|| (
                    text(pane.accessibility_label),
                    pane.accessibility_range_count
                )),
                held.accessibility
                    .as_deref()
                    .map(|a| (a.label.clone(), a.selection_ranges.len()))
            );
            assert_eq!(
                pane.has_accessibility_cursor.then_some((
                    pane.accessibility_cursor_row,
                    pane.accessibility_cursor_utf16
                )),
                held.accessibility_cursor
            );
            assert_eq!(pane.minga_cursor_count, held.minga_cursors.len());
            for (i, c) in held.minga_cursors.iter().enumerate() {
                let got =
                    read(|out| minga_editor_snapshot_task_cursor(snapshot, id, i, out)).unwrap();
                assert_eq!(
                    (got.row_id, got.column, got.label_column),
                    (c.row_id, c.column, c.label_column)
                );
                assert_eq!(
                    (text(got.title), text(got.target), text(got.label)),
                    (c.title.clone(), c.target.clone(), c.label.clone())
                );
            }

            let gutter = read(|out| minga_editor_snapshot_gutter(snapshot, id, out));
            assert_eq!(gutter.is_some(), held.gutter.is_some());
            if let (Some(got), Some(g)) = (gutter, held.gutter.as_deref()) {
                assert_eq!(got.entry_count, g.entries.len());
                assert_eq!(got.dense_entry_count, g.dense_entries.len());
                assert!(g.resident.is_none() || g.dense_entries.is_empty());
                for (index, entry) in g.dense_entries.iter().enumerate() {
                    let e = read(|out| {
                        minga_editor_snapshot_gutter_dense_entry(snapshot, id, index, out)
                    })
                    .unwrap();
                    assert_eq!(
                        (e.buf_line, e.display_type, e.sign_type, e.fold_end_line),
                        (
                            entry.buf_line,
                            entry.display_type,
                            entry.sign_type,
                            entry.fold_end_line
                        )
                    );
                    assert_eq!(text(e.sign_text), entry.sign_text);
                }
                assert!(
                    read(|out| minga_editor_snapshot_gutter_dense_entry(
                        snapshot,
                        id,
                        g.dense_entries.len(),
                        out
                    ))
                    .is_none()
                );
                for (line, entry) in g.entries.iter() {
                    let e =
                        read(|out| minga_editor_snapshot_gutter_entry(snapshot, id, *line, out))
                            .unwrap();
                    assert_eq!(
                        (
                            e.buf_line,
                            e.display_type,
                            e.sign_type,
                            e.fold_end_line,
                            e.sign_rgb
                        ),
                        (
                            entry.buf_line,
                            entry.display_type,
                            entry.sign_type,
                            entry.fold_end_line,
                            entry.sign_fg
                        )
                    );
                    assert_eq!(text(e.sign_text), entry.sign_text);
                }
                assert_eq!(
                    got.has_cursor_diagnostic
                        .then(|| text(got.cursor_diagnostic)),
                    g.cursor_diagnostic.as_deref().map(<[u8]>::to_vec)
                );
                assert_eq!(
                    got.has_overview.then_some(got.overview_revision),
                    g.overview_revision
                );
                assert_eq!(got.overview_mark_count, g.overview_marks.len());
                let mut overview = vec![MingaOverviewMark::default(); got.overview_mark_count];
                let written = minga_editor_snapshot_overview_marks(
                    snapshot,
                    id,
                    overview.as_mut_ptr(),
                    overview.len(),
                );
                assert_eq!(written, g.overview_marks.len());
                for (r, m) in overview.iter().zip(g.overview_marks.iter()) {
                    assert_eq!((r.line, r.severity), (m.line, m.severity));
                }
                assert_eq!(got.review_mark_count, g.review_marks.len());
                let mut review = vec![MingaReviewMark::default(); got.review_mark_count];
                let written = minga_editor_snapshot_review_marks(
                    snapshot,
                    id,
                    review.as_mut_ptr(),
                    review.len(),
                );
                assert_eq!(written, g.review_marks.len());
                for (r, m) in review.iter().zip(g.review_marks.iter()) {
                    assert_eq!((r.row_id, r.kind), (m.row_id, m.kind));
                }
                assert_eq!(
                    minga_editor_snapshot_authorship(snapshot, id).is_null(),
                    g.authorship.is_none()
                );
            }

            let guides = read(|out| minga_editor_snapshot_indent_guides(snapshot, id, out));
            assert_eq!(guides.is_some(), held.guides.is_some());
            if let (Some(got), Some(g)) = (guides, held.guides.as_deref()) {
                assert_eq!(
                    (got.tab_width, got.active_guide_col, got.guide_col_count),
                    (g.tab_width, g.active_guide_col, g.guide_cols.len())
                );
                for (i, col) in g.guide_cols.iter().enumerate() {
                    assert_eq!(
                        read(|out| minga_editor_snapshot_indent_guide_col(snapshot, id, i, out)),
                        Some(*col)
                    );
                }
                let levels = g.indent_levels.as_deref().unwrap_or(&[]);
                assert_eq!(got.has_levels, g.indent_levels.is_some());
                assert_eq!(got.level_count, levels.len());
                for (i, level) in levels.iter().enumerate() {
                    assert_eq!(
                        read(|out| minga_editor_snapshot_indent_level(snapshot, id, i, out)),
                        Some(*level)
                    );
                }
            }
        }

        let editor = read(|out| minga_editor_snapshot_chrome(snapshot, out)).unwrap();
        assert_eq!(
            editor.has_cursor_shape.then_some(editor.cursor_shape),
            chrome.cursor_shape().map(CursorShape::to_wire)
        );
        assert_eq!(
            editor
                .has_gutter_separator
                .then_some((editor.gutter_separator_col, editor.gutter_separator_rgb)),
            chrome.gutter_separator().map(|s| (s.col, s.bg))
        );
        assert_eq!(
            editor.has_presentation_target.then_some((
                editor.presentation_target_token,
                editor.presentation_target_window_id,
                editor.presentation_target_revision,
                editor.presentation_target_focus_required
            )),
            chrome.presentation_target().map(|t| (
                t.token,
                t.window_id,
                t.revision,
                t.focus_required
            ))
        );
        assert_eq!(editor.line_spacing_x100, chrome.line_spacing_x100());
        let separators = chrome.split_separators();
        assert_eq!(editor.has_split_separators, separators.is_some());
        if let Some(separators) = separators {
            assert_eq!(editor.split_separator_rgb, separators.bg);
            assert_eq!(editor.vertical_separator_count, separators.verticals.len());
            for (i, v) in separators.verticals.iter().enumerate() {
                let got =
                    read(|out| minga_editor_snapshot_vertical_separator(snapshot, i, out)).unwrap();
                assert_eq!(
                    (got.col, got.start_row, got.end_row),
                    (v.col, v.start_row, v.end_row)
                );
            }
            assert_eq!(
                editor.horizontal_separator_count,
                separators.horizontals.len()
            );
            for (i, h) in separators.horizontals.iter().enumerate() {
                let got = read(|out| minga_editor_snapshot_horizontal_separator(snapshot, i, out))
                    .unwrap();
                assert_eq!((got.row, got.col, got.width), (h.row, h.col, h.width));
            }
        }
    }
}

/// The rows' source-line counts, scanned one by one: the reference the line index accessors are checked against.
struct LineScan {
    counts: Vec<u32>,
    /// `before[i]` is the sum of the counts before row `i`; one more entry holds the total.
    before: Vec<u64>,
    /// `lines[i]` is the first line of the group row `i` belongs to: its own when it counts, else the last counting row's before it, else 0.
    lines: Vec<u64>,
}

impl LineScan {
    fn new(window: &Window) -> LineScan {
        let counts: Vec<u32> = window
            .store()
            .rows()
            .iter()
            .map(|row| row.source_lines())
            .collect();
        let mut before = vec![0u64];
        let mut lines = Vec::with_capacity(counts.len());
        let mut group_line = 0;
        for (index, count) in counts.iter().enumerate() {
            if *count > 0 {
                group_line = before[index];
            }
            lines.push(group_line);
            before.push(before[index] + u64::from(*count));
        }
        LineScan {
            counts,
            before,
            lines,
        }
    }

    fn total(&self) -> u64 {
        self.before[self.before.len() - 1]
    }

    /// The counting row whose lines include `line`: the first row whose lines end after it.
    fn count_row(&self, line: u64) -> Option<usize> {
        (line < self.total()).then(|| self.before[1..].partition_point(|&end| end <= line))
    }

    /// The first line of the group row `index` belongs to.
    fn row_line(&self, index: usize) -> u64 {
        self.lines[index]
    }
}

/// Checks the line index accessors of window `id` against a scan of its rows.
///
/// # Safety
/// `snapshot` must be live and hold `window` as window `id`.
unsafe fn assert_line_index(
    snapshot: *const MingaEditorSnapshot,
    id: u16,
    window: &Window,
    header: &MingaEditorWindow,
) {
    let scan = LineScan::new(window);
    let store = window.store();
    let resident = window.mode() != StoreMode::Windowed;
    // SAFETY: forwarded from the caller.
    unsafe {
        for index in 0..=store.len() {
            assert_eq!(
                minga_editor_snapshot_lines_before(snapshot, id, index as u64),
                scan.before[index]
            );
        }
        assert_eq!(
            minga_editor_snapshot_lines_before(snapshot, id, u64::MAX),
            scan.total()
        );
        for index in 0..store.len() {
            let expected = if resident {
                scan.row_line(index)
            } else {
                u64::from(store.row(index).unwrap().sent_buf_line())
            };
            assert_eq!(
                read(|out| minga_editor_snapshot_row_line(snapshot, id, index as u64, out)),
                Some(expected)
            );
        }
        assert!(
            read(|out| minga_editor_snapshot_row_line(snapshot, id, store.len() as u64, out))
                .is_none()
        );
        // A run of row headers reads as the rows and their lines one by one do, from any start, and stops at the store's end.
        let len = store.len();
        for start in [0, 1, 2, len / 3, len / 2, len.saturating_sub(3)] {
            let mut headers = vec![MingaRowHeader::default(); 64];
            let written = minga_editor_snapshot_row_headers(
                snapshot,
                id,
                start,
                headers.as_mut_ptr(),
                headers.len(),
            );
            assert_eq!(written, len.saturating_sub(start).min(64));
            for (offset, got) in headers[..written].iter().enumerate() {
                let index = start + offset;
                let row = store.row(index).unwrap();
                let line =
                    read(|out| minga_editor_snapshot_row_line(snapshot, id, index as u64, out))
                        .unwrap();
                assert_eq!(
                    (
                        got.row_id,
                        got.line,
                        got.content_hash,
                        got.source_lines,
                        got.row_type
                    ),
                    (
                        row.row_id(),
                        line,
                        row.content_hash(),
                        row.source_lines(),
                        row.row_type()
                    ),
                    "header of row {index} read from {start}"
                );
            }
        }
        assert_eq!(
            minga_editor_snapshot_row_headers(
                snapshot,
                id,
                len,
                [MingaRowHeader::default()].as_mut_ptr(),
                1
            ),
            0
        );
        for line in 0..=scan.total() {
            let group = read(|out| minga_editor_snapshot_line_group(snapshot, id, line, out));
            match scan.count_row(line) {
                None => assert!(group.is_none()),
                Some(row) => {
                    let group = group.unwrap();
                    let first_line = scan.before[row];
                    assert_eq!(
                        (
                            group.first_row,
                            group.count_row,
                            group.first_line,
                            group.line_count
                        ),
                        (
                            if first_line == 0 { 0 } else { row as u64 },
                            row as u64,
                            first_line,
                            scan.counts[row]
                        )
                    );
                }
            }
            let Ok(line32) = u32::try_from(line) else {
                continue;
            };
            let first_row = minga_editor_snapshot_first_row_of_line(snapshot, id, line32);
            let expected = if resident {
                scan.count_row(line).map_or(store.len(), |row| {
                    if scan.before[row] == 0 { 0 } else { row }
                })
            } else {
                store
                    .rows()
                    .iter()
                    .position(|row| row.sent_buf_line() >= line32)
                    .unwrap_or(store.len())
            };
            assert_eq!(first_row, expected as u64);
            for offset in 0..4u32 {
                let resolved = read(|out| {
                    minga_editor_snapshot_resolve_anchor(snapshot, id, line32, offset, out)
                });
                let expected = scan.count_row(line).and_then(|row| {
                    let first = if scan.before[row] == 0 { 0 } else { row };
                    let target = first + offset as usize;
                    (target < store.len() && (row + 1..=target).all(|i| scan.counts[i] == 0))
                        .then_some(target as u64)
                });
                assert_eq!(resolved, expected, "anchor ({line}, {offset})");
            }
        }
        let last_text_line = if !resident {
            window
                .geometry()
                .map_or(0, |g| g.viewport_total_lines.saturating_sub(1))
        } else if scan.total() <= 1 {
            0
        } else {
            let last = scan.total() - 1;
            let row = scan.count_row(last).unwrap();
            let first = if scan.before[row] == 0 { 0 } else { row };
            let empty = store.row(first).unwrap().text().is_empty();
            u32::try_from(if empty { last - 1 } else { last }).unwrap()
        };
        assert_eq!(header.last_text_line, last_text_line);
    }
}

#[test]
fn ffi_editor_snapshot_reads_every_committed_window_fact_after_generated_frames() {
    let mut committed_frames = 0;
    for seed in 0..12 {
        let mut session = Session::new();
        for frame in generated_frames(seed, 40) {
            committed_frames += usize::from(session.apply(&frame));
            let snapshot = session.snapshot();
            // SAFETY: the snapshot is live and was just taken from `session`.
            unsafe {
                assert_parity(&mut session, snapshot);
                minga_editor_snapshot_free(snapshot);
            }
        }
    }
    assert!(
        committed_frames > 100,
        "the sequences commit frames to compare"
    );
}

fn keyframe(frame_seq: u32, mut commands: Vec<Command>) -> ReferenceFrame {
    commands.insert(0, theme(1));
    ReferenceFrame::committed(1, frame_seq, 0, commands)
}

fn delta(frame_seq: u32, commands: Vec<Command>) -> ReferenceFrame {
    ReferenceFrame::committed(1, frame_seq, frame_seq - 1, commands)
}

fn task_cursor(row_id: u64, title: &[u8]) -> PaneMingaCursor {
    PaneMingaCursor {
        row_id,
        column: 1,
        label_column: 3,
        title: title.to_vec(),
        target: b"task".to_vec(),
        label: b"Minga".to_vec(),
    }
}

/// One resident window with every pane fact the generator does not send, and the editor-wide commands beside it.
fn decorated_keyframe(frame_seq: u32, rows: &[&str]) -> ReferenceFrame {
    let mut content = match full_window(&text_window(1, 4, ReferenceMode::Resident, rows)) {
        Command::GuiWindowContent(content) => content,
        other => panic!("expected GuiWindowContent, got {other:?}"),
    };
    content.sections.accessibility = Some(GuiWindowContentAccessibility {
        generation: 7,
        cursor_row: 1,
        cursor_utf16: 4,
        selection_ranges: vec![AccessibilityRange {
            row: 1,
            start_utf16: 0,
            end_utf16: 2,
        }],
        label: vec![b'a', 0xFF, b'b'],
    });
    content.sections.file_identity = Some(GuiWindowContentFileIdentity {
        identity: PaneFileIdentity {
            flags: 1,
            basename: b"main.rs".to_vec(),
            directory: b"src".to_vec(),
            qualifier: Vec::new(),
        },
    });
    content.sections.minga_cursor = Some(GuiWindowContentMingaCursor {
        cursor: task_cursor(2, b"first"),
    });
    content.sections.minga_cursors = Some(vec![task_cursor(3, b"second")]);
    keyframe(
        frame_seq,
        vec![
            Command::GuiWindowContent(content),
            Command::GuiGutter(GuiGutter {
                window: Some(GuiGutterWindow {
                    window_id: 1,
                    content_height: 3,
                    content_width: 20,
                    is_active: 1,
                    ..GuiGutterWindow::default()
                }),
                config: Some(GuiGutterConfig {
                    cursor_line: 1,
                    line_number_style: 0,
                    line_number_width: 3,
                    sign_col_width: 2,
                }),
                entries: Some(vec![GutterEntry {
                    buf_line: 2,
                    sign_text: b"E".to_vec(),
                    sign_fg: 0xFF0000,
                    ..GutterEntry::default()
                }]),
                cursor_diagnostic: Some(GuiGutterCursorDiagnostic {
                    message: vec![b'x', 0xFE],
                }),
                diagnostic_overview: Some(GuiGutterDiagnosticOverview {
                    revision: 7,
                    retain: 0,
                }),
                diagnostic_overview_marks: Some(vec![
                    GutterDiagnosticMark {
                        line: 1,
                        severity: 0,
                    },
                    GutterDiagnosticMark {
                        line: 3,
                        severity: 2,
                    },
                ]),
                review_marks: Some(vec![
                    GutterReviewMark { row_id: 9, kind: 2 },
                    GutterReviewMark { row_id: 4, kind: 1 },
                ]),
                ..GuiGutter::default()
            }),
            Command::GuiIndentGuides(GuiIndentGuides {
                window_id: 1,
                tab_width: 4,
                active_guide_col: 4,
                guide_cols: vec![0, 4],
                indent_levels: Some(vec![0, 1, 2]),
            }),
            Command::GuiTextPresentation(GuiTextPresentation {
                window_id: 1,
                presentation_id: 42,
            }),
            Command::GuiSplitSeparators(GuiSplitSeparators {
                bg: 0x222222,
                verticals: vec![VerticalSeparator {
                    col: 40,
                    start_row: 0,
                    end_row: 20,
                }],
                horizontals: vec![HorizontalSeparator {
                    row: 10,
                    col: 0,
                    width: 40,
                }],
            }),
            Command::SetCursorShape(SetCursorShape {
                shape: CursorShape::Beam,
            }),
            Command::GuiGutterSep(GuiGutterSep {
                col: 6,
                bg: 0x123456,
            }),
            Command::PresentationTarget(PresentationTarget {
                token: 5,
                window_id: 1,
                revision: 2,
                focus_required: true,
            }),
        ],
    )
}

#[test]
fn ffi_editor_snapshot_reads_the_pane_chrome_and_outlives_the_frames_after_it() {
    let mut session = Session::new();
    assert!(session.apply(&decorated_keyframe(1, &["one", "two", "three"])));
    let first = session.snapshot();
    // SAFETY: every snapshot is live until freed below, and borrowed pointers are read before then.
    unsafe {
        assert_parity(&mut session, first);
        let pane = read(|out| minga_editor_snapshot_pane_chrome(first, 1, out)).unwrap();
        // The label is held as sent, not checked.
        assert_eq!(text(pane.accessibility_label), [b'a', 0xFF, b'b']);
        assert_eq!(
            (
                pane.accessibility_cursor_row,
                pane.accessibility_cursor_utf16
            ),
            (1, 4)
        );
        assert_eq!(pane.minga_cursor_count, 2);
        assert_eq!(text(pane.file_basename), b"main.rs");
        assert_eq!(
            pane.has_presentation_id.then_some(pane.presentation_id),
            Some(42)
        );
        let gutter = read(|out| minga_editor_snapshot_gutter(first, 1, out)).unwrap();
        assert_eq!(
            (
                gutter.overview_mark_count,
                gutter.review_mark_count,
                gutter.entry_count
            ),
            (2, 2, 1)
        );
        assert_eq!(text(gutter.cursor_diagnostic), [b'x', 0xFE]);
        let mut review = [MingaReviewMark::default(); 1];
        assert_eq!(
            minga_editor_snapshot_review_marks(first, 1, review.as_mut_ptr(), 1),
            1
        );
        assert_eq!((review[0].row_id, review[0].kind), (9, 2));
        let guides = read(|out| minga_editor_snapshot_indent_guides(first, 1, out)).unwrap();
        assert_eq!((guides.guide_col_count, guides.level_count), (2, 3));
        let editor = read(|out| minga_editor_snapshot_chrome(first, out)).unwrap();
        assert!(editor.has_cursor_shape && editor.cursor_shape == CursorShape::Beam.to_wire());
        assert_eq!(editor.presentation_target_token, 5);
        assert_eq!(
            (
                editor.vertical_separator_count,
                editor.horizontal_separator_count
            ),
            (1, 1)
        );
        let row = read(|out| minga_editor_snapshot_row(first, 1, 0, out)).unwrap();
        let first_text = slice::from_raw_parts(row.text_ptr, row.text_len).to_vec();
        assert_eq!(first_text, b"one");

        // A later frame replaces the session's model, but the snapshot taken before it still reads its own frame.
        assert!(session.apply(&decorated_keyframe(2, &["uno", "dos"])));
        assert!(session.apply(&delta(3, Vec::new())));
        let row = read(|out| minga_editor_snapshot_row(first, 1, 0, out)).unwrap();
        assert_eq!(slice::from_raw_parts(row.text_ptr, row.text_len), b"one");
        let editor = read(|out| minga_editor_snapshot_chrome(first, out)).unwrap();
        assert!(editor.has_presentation_target);

        let later = session.snapshot();
        assert_parity(&mut session, later);
        let row = read(|out| minga_editor_snapshot_row(later, 1, 0, out)).unwrap();
        assert_eq!(slice::from_raw_parts(row.text_ptr, row.text_len), b"uno");
        let editor = read(|out| minga_editor_snapshot_chrome(later, out)).unwrap();
        // The target named only its own frame.
        assert!(!editor.has_presentation_target);
        minga_editor_snapshot_free(later);
        minga_editor_snapshot_free(first);
    }
}

#[test]
fn ffi_gutter_mark_ids_stay_while_the_marks_are_kept_and_change_with_new_marks() {
    let mut session = Session::new();
    assert!(session.apply(&decorated_keyframe(1, &["one", "two", "three"])));
    let first = session.snapshot();
    // A frame that sends no gutter keeps the committed marks.
    assert!(session.apply(&delta(2, Vec::new())));
    let kept = session.snapshot();
    // A frame that sends the gutter again sends its marks again.
    assert!(session.apply(&decorated_keyframe(3, &["one", "two", "three"])));
    let resent = session.snapshot();
    // SAFETY: every snapshot is live until freed below.
    unsafe {
        let ids = |snapshot| {
            let g = read(|out| minga_editor_snapshot_gutter(snapshot, 1, out)).unwrap();
            (g.overview_marks_id, g.review_marks_id)
        };
        assert_eq!(ids(first), ids(kept));
        assert_ne!(ids(kept).0, ids(resent).0);
        assert_ne!(ids(kept).1, ids(resent).1);
        let mut overview = [MingaOverviewMark::default(); 4];
        assert_eq!(
            minga_editor_snapshot_overview_marks(resent, 1, overview.as_mut_ptr(), 4),
            2
        );
        assert_eq!(
            minga_editor_snapshot_overview_marks(resent, 1, overview.as_mut_ptr(), 1),
            1
        );
        assert_eq!(
            minga_editor_snapshot_overview_marks(resent, 9, overview.as_mut_ptr(), 4),
            0
        );
        minga_editor_snapshot_free(resent);
        minga_editor_snapshot_free(kept);
        minga_editor_snapshot_free(first);
    }
}

/// A wrapped resident window of `rows` rows that holds every kind of row: virtual lines and blocks before the first line, fold headers standing for several lines, wrap continuations after their lines and virtual lines between them.
fn varied_window(window_id: u16, rows: usize) -> minga_reference::state::Window {
    use minga_reference::bugs::text_row;
    let mut window = text_window(window_id, 1, ReferenceMode::ResidentWrapped, &[]);
    let mut line = 0u32;
    for index in 0..rows {
        let (row_type, count) = match index {
            0 => (2, 0),
            1 => (3, 0),
            _ => match index % 11 {
                3 => (1, 1 + (index % 5) as u32),
                4 | 5 => (4, 0),
                7 => (2, 0),
                9 => (3, 0),
                _ => (0, 1),
            },
        };
        let text = if index % 13 == 0 {
            String::new()
        } else {
            format!("row {index}")
        };
        let mut row = text_row(window_id, line, &text);
        row.row_id = index as u64 + 1;
        row.row_type = row_type;
        row.source_lines = count;
        row.content_hash = minga_reference::generate::content_hash(&row);
        window.rows.push(row);
        line += count;
    }
    window.semantics = None;
    minga_reference::bugs::set_resident_sections(&mut window);
    window
}

#[test]
fn ffi_editor_snapshot_answers_line_queries_on_a_large_window_as_a_scan_does() {
    let mut session = Session::new();
    let window = varied_window(7, 3_000);
    assert!(session.apply(&keyframe(
        1,
        minga_reference::generate::window_commands(&window)
    )));
    let snapshot = session.snapshot();
    // SAFETY: the snapshot is live and was just taken from `session`.
    unsafe {
        let header = read(|out| minga_editor_snapshot_window(snapshot, 7, out)).unwrap();
        assert_eq!(header.row_count, 3_000);
        // Fold headers stand for several lines and other rows for none, so lines and rows differ.
        assert_eq!(
            header.line_total,
            LineScan::new(session.core().committed().window(7).unwrap()).total()
        );
        assert_ne!(header.line_total, 3_000);
        assert_parity(&mut session, snapshot);
        minga_editor_snapshot_free(snapshot);
    }
}

#[test]
fn ffi_editor_snapshot_answers_nothing_for_null_and_unknown_windows() {
    // SAFETY: NULL is allowed everywhere, and the empty snapshot is live until freed.
    unsafe {
        let null = ptr::null();
        assert!(minga_core_editor_snapshot(ptr::null()).is_null());
        assert_eq!(minga_editor_snapshot_window_count(null), 0);
        assert!(read(|out| minga_editor_snapshot_window(null, 1, out)).is_none());
        assert!(read(|out| minga_editor_snapshot_chrome(null, out)).is_none());
        assert!(minga_editor_snapshot_authorship(null, 1).is_null());
        minga_editor_snapshot_free(ptr::null_mut());

        let session = Session::new();
        let empty = session.snapshot();
        assert_eq!(minga_editor_snapshot_window_count(empty), 0);
        assert!(read(|out| minga_editor_snapshot_active_window_id(empty, out)).is_none());
        assert!(read(|out| minga_editor_snapshot_window(empty, 1, out)).is_none());
        assert!(read(|out| minga_editor_snapshot_row(empty, 1, 0, out)).is_none());
        assert!(read(|out| minga_editor_snapshot_gutter(empty, 1, out)).is_none());
        assert_eq!(
            minga_editor_snapshot_semantics_diagnostic_count(empty, 1, 0),
            0
        );
        assert!(!minga_editor_snapshot_window(empty, 1, ptr::null_mut()));
        let editor = read(|out| minga_editor_snapshot_chrome(empty, out)).unwrap();
        assert!(!editor.has_cursor_shape && !editor.has_split_separators);
        minga_editor_snapshot_free(empty);
    }
}
