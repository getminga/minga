//! Unit tests for Rust/GTK vertical scroll local presentation, anchored intents, and BEAM reconciliation (`Scroll.tla`).

use minga_frontend_core::Chrome;
use minga_model::{FrameEnd, Model, Status};
use minga_reference::bugs::{text_row, text_window};
use minga_reference::build::{Entry, Splice, SpliceList, overlay_delta, rows_delta, theme};
use minga_reference::frame::Frame as ReferenceFrame;
use minga_reference::generate::{
    full_window, plain_semantics, rows_delta_header, sections_of, window_commands,
};
use minga_reference::gutter;
use minga_reference::state::{Cursor, HiddenRange, Row, StoreMode, Window as NeutralWindow};
use minga_wire::Command;
use minga_wire::generated::messages::{
    GuiWindowContentGeometry, GuiWindowContentScrollPresentation, Rect,
};
use minga_wire::outbound::ScrollDirection;

use super::{SCROLL_RESET_REQUIRED, VerticalScrollState};
use crate::shell::source::ModelSource;

#[derive(Default)]
struct ScrollFixture {
    model: Model,
    chrome: Chrome,
}

fn committed(window: &NeutralWindow) -> ScrollFixture {
    let mut fixture = ScrollFixture::default();
    apply_frame(&mut fixture, 1, 0, vec![theme(1), full_window(window)]);
    fixture
}

fn apply_frame(
    model: &mut ScrollFixture,
    frame_seq: u32,
    base_frame_seq: u32,
    commands: Vec<Command>,
) {
    let status = settle_frame(model, frame_seq, base_frame_seq, commands);
    assert!(matches!(status, Some(Status::Applied(_))), "{status:?}");
}

fn settle_frame(
    model: &mut ScrollFixture,
    frame_seq: u32,
    base_frame_seq: u32,
    commands: Vec<Command>,
) -> Option<Status> {
    let frame = ReferenceFrame::committed(1, frame_seq, base_frame_seq, commands);
    let minga_reference::FrameEnd::Commit(commit) = frame.end() else {
        panic!("not committed: {:?}", frame.end());
    };
    let (status, staged) = model.model.apply_staged(
        &minga_model::Frame {
            begin: frame.begin(),
            commands: frame.commands(),
            end: FrameEnd::Commit(commit),
        },
        |next, frame| model.chrome.stage(next, frame),
    );
    if let Some(staged) = staged {
        model.chrome = staged.chrome;
    }
    status
}

fn resident_window(
    lines: &[&str],
    anchor_top: u32,
    buf_seq: u64,
    auth_seq: u64,
    scroll_ack: u32,
) -> NeutralWindow {
    let mut neutral = text_window(1, 1, StoreMode::Resident, lines);
    neutral.scroll_presentation = Some(GuiWindowContentScrollPresentation {
        window_id: 1,
        flags: 0,
        anchor_top,
        anchor_left: 0,
        anchor_visual_row_offset: 0,
        visible_start_line: anchor_top,
        visible_end_line: anchor_top.saturating_add(10),
        overscan_start_line: 0,
        overscan_end_line: lines.len() as u32,
        content_epoch: 1,
        layout_generation: 1,
        scroll_seq: 0,
        horizontal_pan_ack: 0,
        horizontal_pan_limit: 0,
        scroll_ack,
        authoritative_scroll_seq: auth_seq,
        fold_generation: 2,
        buffer_sequence: buf_seq,
    });
    neutral
}

fn source_of(model: &ScrollFixture, window_id: u16) -> ModelSource {
    ModelSource::new(
        model.model.committed().window(window_id).unwrap(),
        model.chrome.window(window_id),
    )
}

#[test]
fn retained_reset_preserves_motion_until_fresh_reset_or_removal() {
    let lines = ["text line"; 40];
    let mut pane = resident_window(&lines, 10, 1, 1, 0);
    let mut model = committed(&pane);
    let initial = source_of(&model, 1);
    let mut scroll = VerticalScrollState::default();
    scroll.prepare_intent(&initial, 1, 1);
    assert_eq!(scroll.pending_line_offset(&initial), 1);

    let presentation = pane.scroll_presentation.as_mut().unwrap();
    presentation.flags = SCROLL_RESET_REQUIRED;
    let mut other = text_window(2, 1, StoreMode::Resident, &lines);
    other.scroll_presentation = Some(GuiWindowContentScrollPresentation {
        window_id: 2,
        ..presentation.clone()
    });
    let reset = full_window(&pane);
    apply_frame(&mut model, 2, 1, vec![reset.clone()]);
    let mut source = source_of(&model, 1);
    assert!(scroll.reconcile(&source, Some(&initial)).reset_remainder);
    assert!(scroll.pending().is_none());

    scroll.prepare_intent(&source, 2, 2);
    let cursor = overlay_delta(
        1,
        1,
        Cursor {
            visible: true,
            row: 1,
            col: 1,
            ..Cursor::default()
        },
        None,
        None,
    );
    let gutter = gutter::command(&[gutter::window_section(1, 0), gutter::config_section(11)]);
    for (seq, update, command) in [
        (3, "same-pane cursor overlay", cursor),
        (4, "same-pane gutter", gutter),
        (5, "other pane's reset", full_window(&other)),
    ] {
        apply_frame(&mut model, seq, seq - 1, vec![command]);
        let next = source_of(&model, 1);
        let outcome = scroll.reconcile(&next, Some(&source));
        assert!(!outcome.reset_remainder, "{update}");
        assert_eq!(scroll.pending_line_offset(&next), 2, "{update}");
        source = next;
    }

    // Stage the reset, then reject the frame because an overlay names the wrong epoch.
    let invalid_overlay = overlay_delta(1, 2, Cursor::default(), None, None);
    let rejected = settle_frame(&mut model, 6, 5, vec![reset.clone(), invalid_overlay]);
    assert!(
        matches!(rejected, Some(Status::Rejected(_))),
        "{rejected:?}"
    );
    let after_rejection = source_of(&model, 1);
    assert!(
        !scroll
            .reconcile(&after_rejection, Some(&source))
            .reset_remainder
    );
    assert_eq!(scroll.pending_line_offset(&after_rejection), 2);

    let other_source = source_of(&model, 2);
    let mut other_scroll = VerticalScrollState::default();
    assert!(!other_scroll.reconcile(&other_source, None).reset_remainder);
    other_scroll.prepare_intent(&other_source, 3, 1);

    // The byte-identical reset is fresh once accepted, and resets only its own pane.
    apply_frame(&mut model, 7, 5, vec![reset]);
    let reset_source = source_of(&model, 1);
    assert!(
        scroll
            .reconcile(&reset_source, Some(&after_rejection))
            .reset_remainder
    );
    assert!(scroll.pending().is_none());
    let next_other = source_of(&model, 2);
    assert!(
        !other_scroll
            .reconcile(&next_other, Some(&other_source))
            .reset_remainder
    );
    assert_eq!(other_scroll.pending_line_offset(&next_other), 1);

    scroll.prepare_intent(&reset_source, 4, 1);
    assert_eq!(scroll.pending_line_offset(&reset_source), 1);
    pane.scroll_presentation = None;
    let remove = rows_delta(
        Some(&rows_delta_header(&pane)),
        None,
        Some(&SpliceList {
            base_row_count: 40,
            result_row_count: 40,
            splices: Vec::new(),
        }),
        &sections_of(&pane),
    );
    apply_frame(&mut model, 8, 7, vec![remove]);
    let removed = source_of(&model, 1);
    assert!(removed.window().scroll_presentation().is_none());
    assert!(
        scroll
            .reconcile(&removed, Some(&reset_source))
            .reset_remainder
    );
    assert!(scroll.pending().is_none());
}

#[test]
fn should_reset_ignores_layout_generation_and_content_epoch_bumps() {
    let base = GuiWindowContentScrollPresentation {
        window_id: 1,
        flags: 0x02,
        anchor_top: 10,
        content_epoch: 1,
        layout_generation: 1,
        scroll_seq: 0,
        authoritative_scroll_seq: 3,
        ..GuiWindowContentScrollPresentation::default()
    };
    let layout_bump = GuiWindowContentScrollPresentation {
        layout_generation: 99,
        content_epoch: 5,
        ..base.clone()
    };
    assert!(!VerticalScrollState::should_reset(
        Some(&base),
        Some(&layout_bump)
    ));

    let auth_jump = GuiWindowContentScrollPresentation {
        authoritative_scroll_seq: 4,
        ..base.clone()
    };
    assert!(VerticalScrollState::should_reset(
        Some(&base),
        Some(&auth_jump)
    ));

    let wrap_flip = GuiWindowContentScrollPresentation {
        flags: 0,
        ..base.clone()
    };
    assert!(VerticalScrollState::should_reset(
        Some(&base),
        Some(&wrap_flip)
    ));
}

#[test]
fn immediate_subline_and_anchored_scroll_settles_on_explicit_ack() {
    let lines: Vec<&str> = (0..40).map(|_| "text line").collect();
    let w1 = resident_window(&lines, 10, 5, 2, 0);
    let mut model = committed(&w1);
    let s1 = source_of(&model, 1);

    let mut vs = VerticalScrollState::default();
    // Sub-row trackpad fraction updates local offset immediately without waiting for BEAM.
    let (px0, edge0) = vs.local_offset_px(&s1, 0.5, 20.0);
    assert!(!edge0);
    assert!((px0 - 10.0).abs() < 1e-6);

    // Emitting a +2 whole-row intent produces an anchored ScrollBatch at line 12.
    let batch = vs.prepare_intent(&s1, 1, 2);
    assert_eq!(batch.window_id, 1);
    assert_eq!(batch.flags, 1);
    assert_eq!(batch.delta_rows, 2);
    assert_eq!(batch.direction, ScrollDirection::Down);
    assert_eq!(batch.seq, 1);
    assert_eq!(batch.anchor_line, 12);
    assert_eq!(batch.anchor_offset, 0);
    assert_eq!(batch.buffer_sequence, 5);
    assert_eq!(batch.authoritative_scroll_seq, 2);
    assert_eq!(batch.fold_generation, 2);
    assert_eq!(batch.content_epoch, 1);

    let (px1, _) = vs.local_offset_px(&s1, 0.0, 20.0);
    assert!((px1 - 40.0).abs() < 1e-6);

    // Partial echo without matching ack (scroll_ack = 0) and non-authoritative metadata keep target at line 12 -> +1 line left.
    let mut w2 = resident_window(&lines, 11, 5, 2, 0);
    w2.scroll_presentation.as_mut().unwrap().layout_generation = 4;
    let delta2 = rows_delta(
        Some(&rows_delta_header(&w2)),
        None,
        Some(&SpliceList {
            base_row_count: 40,
            result_row_count: 40,
            splices: Vec::new(),
        }),
        &sections_of(&w2),
    );
    apply_frame(&mut model, 2, 1, vec![delta2]);
    let s2 = source_of(&model, 1);
    let out2 = vs.reconcile(&s2, Some(&s1));
    assert!(!out2.reset_remainder);
    assert_eq!(vs.pending_line_offset(&s2), 1);

    // Explicit ack >= seq settles pending cleanly (`Settles`).
    let w3 = resident_window(&lines, 12, 5, 2, 1);
    let delta3 = rows_delta(
        Some(&rows_delta_header(&w3)),
        None,
        Some(&SpliceList {
            base_row_count: 40,
            result_row_count: 40,
            splices: Vec::new(),
        }),
        &sections_of(&w3),
    );
    apply_frame(&mut model, 3, 2, vec![delta3]);
    let s3 = source_of(&model, 1);
    let out3 = vs.reconcile(&s3, Some(&s2));
    assert!(!out3.reset_remainder);
    assert_eq!(out3.scroll_ack, 1);
    assert!(vs.pending().is_none());
    assert_eq!(vs.pending_line_offset(&s3), 0);
    let (px3, _) = vs.local_offset_px(&s3, 0.0, 20.0);
    assert!(px3.abs() < 1e-6);
}

#[test]
fn consecutive_splice_edits_rebase_pending_scroll_so_text_stays() {
    let lines = [
        "0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "10", "11", "12", "13", "14", "15",
    ];
    let w1 = resident_window(&lines, 8, 10, 1, 0);
    let mut model = committed(&w1);
    let s1 = source_of(&model, 1);

    let mut vs = VerticalScrollState::default();
    let batch = vs.prepare_intent(&s1, 1, 2);
    assert_eq!(batch.anchor_line, 10);

    // Frame 2 inserts 3 lines at line 2, shifting committed anchorTop 8 -> 11 and advancing buffer_sequence 10 -> 11 with scroll_ack = 0.
    let mut w2 = w1.clone();
    let inserted = [
        Row {
            row_id: 901,
            content_hash: 901,
            ..text_row(1, 2, "ins0")
        },
        Row {
            row_id: 902,
            content_hash: 902,
            ..text_row(1, 3, "ins1")
        },
        Row {
            row_id: 903,
            content_hash: 903,
            ..text_row(1, 4, "ins2")
        },
    ];
    w2.geometry.as_mut().unwrap().viewport_total_lines = 19;
    w2.geometry.as_mut().unwrap().viewport_total_visual_rows = 19;
    w2.scroll_presentation.as_mut().unwrap().anchor_top = 11;
    w2.scroll_presentation.as_mut().unwrap().buffer_sequence = 11;

    let cmd = rows_delta(
        Some(&rows_delta_header(&w2)),
        None,
        Some(&SpliceList {
            base_row_count: 16,
            result_row_count: 19,
            splices: vec![Splice {
                start_index: 2,
                delete_count: 0,
                insert: inserted.into_iter().map(Entry::Full).collect(),
            }],
        }),
        &sections_of(&w2),
    );
    apply_frame(&mut model, 2, 1, vec![cmd]);
    let s2 = source_of(&model, 1);

    let outcome = vs.reconcile(&s2, Some(&s1));
    assert!(!outcome.reset_remainder);

    // Frame 3 deletes a row between the committed anchor and the pending target.
    // Nothing has been acknowledged: the original target moves from line 10 to 13 to 12.
    let mut w3 = w2;
    w3.geometry.as_mut().unwrap().viewport_total_lines = 18;
    w3.geometry.as_mut().unwrap().viewport_total_visual_rows = 18;
    w3.scroll_presentation.as_mut().unwrap().buffer_sequence = 12;
    let cmd = rows_delta(
        Some(&rows_delta_header(&w3)),
        None,
        Some(&SpliceList {
            base_row_count: 19,
            result_row_count: 18,
            splices: vec![Splice {
                start_index: 12,
                delete_count: 1,
                insert: Vec::new(),
            }],
        }),
        &sections_of(&w3),
    );
    apply_frame(&mut model, 3, 2, vec![cmd]);
    let s3 = source_of(&model, 1);

    let outcome = vs.reconcile(&s3, Some(&s2));
    assert!(!outcome.reset_remainder);
    assert_eq!(vs.pending().unwrap().anchor_line, 12);
    assert_eq!(vs.pending_line_offset(&s3), 1);
}

#[test]
fn top_edge_clamps_without_negative_offset_debt_and_authoritative_jump_wins() {
    let w1 = resident_window(&["a", "b", "c", "d", "e"], 0, 1, 1, 0);
    let mut model = committed(&w1);
    let s1 = source_of(&model, 1);
    let mut vs = VerticalScrollState::default();
    let (px, hit_edge) = vs.local_offset_px(&s1, -0.75, 20.0);
    assert!(hit_edge);
    assert!(px.abs() < 1e-6);

    // Move down 2 lines, then BEAM performs authoritative jump (`authoritative_scroll_seq` 1 -> 2).
    let batch = vs.prepare_intent(&s1, 1, 2);
    assert_eq!(batch.anchor_line, 2);
    let mut w2 = w1.clone();
    w2.scroll_presentation.as_mut().unwrap().anchor_top = 4;
    w2.scroll_presentation
        .as_mut()
        .unwrap()
        .authoritative_scroll_seq = 2;
    let delta2 = rows_delta(
        Some(&rows_delta_header(&w2)),
        None,
        Some(&SpliceList {
            base_row_count: 5,
            result_row_count: 5,
            splices: Vec::new(),
        }),
        &sections_of(&w2),
    );
    apply_frame(&mut model, 2, 1, vec![delta2]);
    let s2 = source_of(&model, 1);
    let outcome = vs.reconcile(&s2, Some(&s1));
    assert!(outcome.reset_remainder);
    assert!(vs.pending().is_none());
}

#[test]
fn wrapped_scroll_restores_pending_continuation_after_reflow() {
    let mut model = ScrollFixture::default();
    let mut commit = |frame_seq: u32, has_continuation, anchor_offset, ack| {
        let mut window = resident_window(&["line0", "line1", "line2", "line3"], 0, 1, 1, ack);
        window.mode = StoreMode::ResidentWrapped;
        if has_continuation {
            window.rows.insert(
                1,
                Row {
                    row_type: 4,
                    row_id: 2001,
                    content_hash: 2001,
                    source_lines: 0,
                    ..text_row(1, 0, "continuation")
                },
            );
        }
        let geometry = window.geometry.as_mut().unwrap();
        geometry.viewport_rows = 3;
        geometry.viewport_total_visual_rows = window.rows.len() as u32;
        geometry.viewport_visual_row_offset = u32::from(anchor_offset);
        let scroll = window.scroll_presentation.as_mut().unwrap();
        scroll.flags = 0x02;
        scroll.layout_generation = frame_seq.min(3);
        scroll.anchor_visual_row_offset = anchor_offset;
        window.semantics = Some(plain_semantics(&window, 1, 1));
        let mut commands = vec![theme(1)];
        commands.extend(window_commands(&window));
        apply_frame(&mut model, frame_seq, frame_seq - 1, commands);
        source_of(&model, 1)
    };

    let narrow = commit(1, true, 0, 0);
    let mut scroll = VerticalScrollState::default();
    let intent = scroll.prepare_intent(&narrow, 1, 1);
    assert_eq!((intent.anchor_line, intent.anchor_offset), (0, 1));
    assert_eq!(scroll.pending_line_offset(&narrow), 1);

    let wide = commit(2, false, 0, 0);
    scroll.reconcile(&wide, Some(&narrow));
    assert_eq!(scroll.pending_line_offset(&wide), 0);

    let narrow_again = commit(3, true, 0, 0);
    scroll.reconcile(&narrow_again, Some(&wide));
    assert_eq!(scroll.pending_line_offset(&narrow_again), 1);

    let acknowledged = commit(4, true, 1, intent.seq);
    scroll.reconcile(&acknowledged, Some(&narrow_again));
    assert_eq!(acknowledged.committed_rank(), 1);
    assert_eq!(scroll.pending_line_offset(&acknowledged), 0);
    assert!(scroll.pending().is_none());
}

#[test]
fn wrapped_resident_scroll_target_resolves_visual_offset_and_closed_fold_clears_hidden_target() {
    let mut w = text_window(1, 1, StoreMode::ResidentWrapped, &["line0", "line1"]);
    // Give line 0 two continuation rows (`wrap_continuation`, row_type = 4, source_lines = 0).
    let cont1 = Row {
        row_type: 4,
        row_id: 2001,
        buf_line: 0,
        content_hash: 2001,
        source_lines: 0,
        text: b"cont1".to_vec(),
        spans: Vec::new(),
        inline_objects: Vec::new(),
    };
    let cont2 = Row {
        row_type: 4,
        row_id: 2002,
        buf_line: 0,
        content_hash: 2002,
        source_lines: 0,
        text: b"cont2".to_vec(),
        spans: Vec::new(),
        inline_objects: Vec::new(),
    };
    w.rows.insert(1, cont1);
    w.rows.insert(2, cont2);
    w.geometry.as_mut().unwrap().viewport_total_lines = 2;
    w.geometry.as_mut().unwrap().viewport_total_visual_rows = 4;
    w.scroll_presentation = Some(GuiWindowContentScrollPresentation {
        window_id: 1,
        flags: 0x02,
        anchor_top: 0,
        anchor_visual_row_offset: 0,
        visible_start_line: 0,
        visible_end_line: 1,
        overscan_start_line: 0,
        overscan_end_line: 1,
        content_epoch: 1,
        layout_generation: 1,
        authoritative_scroll_seq: 1,
        ..GuiWindowContentScrollPresentation::default()
    });
    w.semantics = Some(plain_semantics(&w, 1, 1));
    let mut wrapped_model = ScrollFixture::default();
    let mut cmds = vec![theme(1)];
    cmds.extend(window_commands(&w));
    apply_frame(&mut wrapped_model, 1, 0, cmds);
    let s_wrapped = source_of(&wrapped_model, 1);
    let window = s_wrapped.window();
    assert_eq!(window.resident_clamped_rank(0, 1), Some(1));
    assert_eq!(window.resident_clamped_rank(0, u16::MAX), Some(2));
    assert_eq!(window.resident_clamped_rank(u32::MAX, u16::MAX), Some(3));

    let mut vs = VerticalScrollState::default();
    let b1 = vs.prepare_intent(&s_wrapped, 1, 2);
    assert_eq!(b1.flags, 1);
    assert_eq!(b1.anchor_line, 0);
    assert_eq!(b1.anchor_offset, 2);

    let b2 = vs.prepare_intent(&s_wrapped, 2, 1);
    assert_eq!(b2.anchor_line, 1);
    assert_eq!(b2.anchor_offset, 0);

    // Closed fold hiding pending anchor clears pending target cleanly.
    let mut w_folded = resident_window(&["0", "1", "2", "3", "4", "5", "6"], 1, 1, 1, 0);
    w_folded.hidden_rows = vec![HiddenRange {
        start_row: 2,
        row_count: 3,
    }];
    let mut vs_fold = VerticalScrollState::default();
    let un_folded = resident_window(&["0", "1", "2", "3", "4", "5", "6"], 0, 1, 1, 0);
    let mut model = committed(&un_folded);
    let s_unfolded = source_of(&model, 1);
    let batch_fold = vs_fold.prepare_intent(&s_unfolded, 1, 3);
    assert_eq!(batch_fold.anchor_line, 3);
    apply_frame(&mut model, 2, 1, vec![full_window(&w_folded)]);
    let s_folded = source_of(&model, 1);
    let out = vs_fold.reconcile(&s_folded, Some(&s_unfolded));
    assert!(out.reset_remainder);
    assert!(vs_fold.pending().is_none());
}

#[test]
fn should_reset_handles_regressing_scroll_seq_by_anchor_key() {
    let base = GuiWindowContentScrollPresentation {
        window_id: 1,
        flags: 0,
        anchor_top: 10,
        anchor_left: 0,
        anchor_visual_row_offset: 0,
        content_epoch: 1,
        layout_generation: 1,
        scroll_seq: 5,
        authoritative_scroll_seq: 2,
        ..GuiWindowContentScrollPresentation::default()
    };
    let regressed_same_anchor = GuiWindowContentScrollPresentation {
        scroll_seq: 4,
        ..base.clone()
    };
    assert!(!VerticalScrollState::should_reset(
        Some(&base),
        Some(&regressed_same_anchor)
    ));

    let regressed_different_anchor = GuiWindowContentScrollPresentation {
        scroll_seq: 4,
        anchor_top: 12,
        ..base.clone()
    };
    assert!(VerticalScrollState::should_reset(
        Some(&base),
        Some(&regressed_different_anchor)
    ));
}

#[test]
fn resident_max_top_respects_final_newline_short_viewport_and_folded_last_text_line() {
    // FinalNewline = TRUE (`["last", ""]`) with `viewport_rows = 1` reaches trailing row 1.
    let mut final_nl = resident_window(&["last", ""], 0, 1, 1, 0);
    final_nl.geometry.as_mut().unwrap().viewport_rows = 1;
    let model_nl = committed(&final_nl);
    let src_nl = source_of(&model_nl, 1);
    assert_eq!(src_nl.resident_max_top(), Some(1));

    // Folded `last_text_source_line` (lines 1..=3 hidden) before visible trailing `""` (row 4)
    // maps backward to fold header rank 0 instead of overshooting onto row 4 (`""`).
    let mut folded_eof = resident_window(&["hdr", "f1", "f2", "last", ""], 0, 1, 1, 0);
    folded_eof.geometry.as_mut().unwrap().viewport_rows = 10;
    folded_eof.hidden_rows = vec![HiddenRange {
        start_row: 1,
        row_count: 3,
    }];
    let model_fold = committed(&folded_eof);
    let src_fold = source_of(&model_fold, 1);
    assert_eq!(src_fold.last_text_source_line(), 3);
    assert_eq!(src_fold.resident_max_top(), Some(0));
}

#[test]
fn same_line_edit_and_snapshot_gap_never_double_count_earlier_acked_wheel() {
    let lines: Vec<&str> = (0..40).map(|_| "line").collect();
    let w1 = resident_window(&lines, 10, 5, 1, 0);
    let mut model = committed(&w1);
    let s1 = source_of(&model, 1);

    let mut vs = VerticalScrollState::default();
    let b1 = vs.prepare_intent(&s1, 1, 1);
    assert_eq!(b1.seq, 1);
    assert_eq!(b1.anchor_line, 11);
    let b2 = vs.prepare_intent(&s1, 2, 1);
    assert_eq!(b2.seq, 2);
    assert_eq!(b2.anchor_line, 12);

    // Frame 2 acks wheel #1 (`anchor_top` moves 10 -> 11) and delivers an empty `0xA2` splice
    // (same-line edit advancing `buffer_sequence` 5 -> 6). `pending.anchor_line` for wheel #2
    // MUST remain 12 (never 12 + (11 - 10) = 13).
    let mut w2 = resident_window(&lines, 11, 6, 1, 1);
    let mut edited_rows = w2.rows.clone();
    edited_rows[2] = Row {
        content_hash: 9999,
        ..text_row(1, 2, "edited same line")
    };
    let delta2 = rows_delta(
        Some(&rows_delta_header(&w2)),
        None,
        Some(&SpliceList {
            base_row_count: 40,
            result_row_count: 40,
            splices: vec![Splice {
                start_index: 2,
                delete_count: 1,
                insert: vec![Entry::Full(edited_rows[2].clone())],
            }],
        }),
        &sections_of(&w2),
    );
    apply_frame(&mut model, 2, 1, vec![delta2]);
    let s2 = source_of(&model, 1);
    let out2 = vs.reconcile(&s2, Some(&s1));
    assert!(!out2.reset_remainder);
    assert_eq!(vs.pending().unwrap().anchor_line, 12);
    assert_eq!(vs.pending_line_offset(&s2), 1);

    // Next, a legacy `0xA2` snapshot advances `buffer_sequence` 6 -> 7 while `scroll.anchor_top` moves
    // again; gap in splice history clamps cleanly without synthesizing a delta from `anchor_top`.
    w2.scroll_presentation.as_mut().unwrap().buffer_sequence = 7;
    w2.scroll_presentation.as_mut().unwrap().anchor_top = 12;
    w2.scroll_presentation.as_mut().unwrap().scroll_ack = 1;
    let snapshot_entries: Vec<Entry> = w2.rows.iter().cloned().map(Entry::Full).collect();
    let delta3 = rows_delta(
        Some(&rows_delta_header(&w2)),
        Some(&snapshot_entries),
        None,
        &sections_of(&w2),
    );
    apply_frame(&mut model, 3, 2, vec![delta3]);
    let s3 = source_of(&model, 1);
    let out3 = vs.reconcile(&s3, Some(&s2));
    assert!(!out3.reset_remainder);
    assert_eq!(vs.pending().unwrap().anchor_line, 12);
}

#[test]
fn single_line_eof_contraction_emits_shift_and_clamps_pending_anchor() {
    // Buffer `"a\nb"` -> `"a\n"` (trailing line 1 text deleted without deleting `\n`).
    let w1 = resident_window(&["a", "b"], 0, 10, 1, 0);
    let mut model = committed(&w1);
    let s1 = source_of(&model, 1);

    let mut vs = VerticalScrollState::default();
    let batch = vs.prepare_intent(&s1, 1, 1);
    assert_eq!(batch.anchor_line, 1);

    let w2 = resident_window(&["a", ""], 0, 11, 1, 0);
    let new_eof_row = Row {
        row_id: 777,
        content_hash: 777,
        ..text_row(1, 1, "")
    };
    let delta = rows_delta(
        Some(&rows_delta_header(&w2)),
        None,
        Some(&SpliceList {
            base_row_count: 2,
            result_row_count: 2,
            splices: vec![Splice {
                start_index: 1,
                delete_count: 1,
                insert: vec![Entry::Full(new_eof_row)],
            }],
        }),
        &sections_of(&w2),
    );
    apply_frame(&mut model, 2, 1, vec![delta]);
    let s2 = source_of(&model, 1);
    assert!(!s2.window().source_line_shifts().is_empty());

    let out = vs.reconcile(&s2, Some(&s1));
    assert!(!out.reset_remainder);
    assert_eq!(vs.pending().unwrap().anchor_line, 0);
}

#[test]
fn windowed_fallback_batches_consume_by_ack_without_subtracting_anchor_top_edits() {
    let lines: Vec<&str> = (10..34).map(|_| "line").collect();
    let mut w1 = text_window(1, 1, StoreMode::Windowed, &lines);
    for (i, row) in w1.rows.iter_mut().enumerate() {
        row.buf_line = (10 + i) as u32;
    }
    let rect = Rect {
        row: 0,
        col: 0,
        width: 80,
        height: 24,
    };
    w1.geometry = Some(GuiWindowContentGeometry {
        window_id: 1,
        total_rect: rect.clone(),
        content_rect: rect.clone(),
        text_rect: rect.clone(),
        gutter_rect: rect.clone(),
        clip_rect: rect,
        viewport_rows: 24,
        viewport_cols: 80,
        viewport_total_lines: 200,
        viewport_total_visual_rows: 200,
        ..GuiWindowContentGeometry::default()
    });
    w1.scroll_presentation = Some(GuiWindowContentScrollPresentation {
        window_id: 1,
        flags: 0,
        anchor_top: 10,
        anchor_left: 0,
        anchor_visual_row_offset: 0,
        visible_start_line: 10,
        visible_end_line: 33,
        overscan_start_line: 10,
        overscan_end_line: 33,
        content_epoch: 1,
        layout_generation: 1,
        scroll_seq: 0,
        horizontal_pan_ack: 0,
        horizontal_pan_limit: 0,
        scroll_ack: 0,
        authoritative_scroll_seq: 1,
        fold_generation: 1,
        buffer_sequence: 1,
    });
    let mut model = committed(&w1);
    let s1 = source_of(&model, 1);

    let mut vs = VerticalScrollState::default();
    // Scroll down +40 then +5 past windowed overscan -> both emit unanchored batches (`target == None`).
    let b1 = vs.prepare_intent(&s1, 1, 40);
    assert_eq!(b1.flags, 0);
    assert_eq!(b1.delta_rows, 40);
    let b2 = vs.prepare_intent(&s1, 2, 5);
    assert_eq!(b2.flags, 0);
    assert_eq!(b2.delta_rows, 5);
    assert_eq!(vs.pending_line_offset(&s1), 45);

    // Frame 2 acks batch 1 while a BEAM buffer edit above view shifts `anchor_top` from 10 -> 18 (+8).
    // Pending offset MUST be 5 (batch 2's unacked delta), never eaten by the anchor_top shift.
    let mut w2 = w1.clone();
    for (i, row) in w2.rows.iter_mut().enumerate() {
        row.buf_line = (18 + i) as u32;
    }
    w2.scroll_presentation.as_mut().unwrap().anchor_top = 18;
    w2.scroll_presentation.as_mut().unwrap().visible_start_line = 18;
    w2.scroll_presentation.as_mut().unwrap().visible_end_line = 41;
    w2.scroll_presentation.as_mut().unwrap().overscan_start_line = 18;
    w2.scroll_presentation.as_mut().unwrap().overscan_end_line = 41;
    w2.scroll_presentation.as_mut().unwrap().scroll_ack = 1;
    w2.scroll_presentation.as_mut().unwrap().buffer_sequence = 2;
    apply_frame(&mut model, 2, 1, vec![full_window(&w2)]);
    let s2 = source_of(&model, 1);
    let out2 = vs.reconcile(&s2, Some(&s1));
    assert!(!out2.reset_remainder);
    assert_eq!(vs.pending_line_offset(&s2), 5);

    // Frame 3 acks batch 2 -> pending clears cleanly to 0.
    let mut w3 = w2.clone();
    w3.scroll_presentation.as_mut().unwrap().scroll_ack = 2;
    apply_frame(&mut model, 3, 2, vec![full_window(&w3)]);
    let s3 = source_of(&model, 1);
    let out3 = vs.reconcile(&s3, Some(&s2));
    assert!(!out3.reset_remainder);
    assert!(vs.pending().is_none());
    assert_eq!(vs.pending_line_offset(&s3), 0);
}

#[test]
fn multi_splice_batch_threads_per_splice_bounds_across_final_newline() {
    // Store `["a", "b", ""]` with `viewport_rows = 1` (`last_text_source_line = 1`, trailing `""` at line 2).
    let mut w1 = resident_window(&["a", "b", ""], 1, 10, 1, 0);
    w1.geometry.as_mut().unwrap().viewport_rows = 1;
    let mut model = committed(&w1);
    let s1 = source_of(&model, 1);
    assert_eq!(s1.resident_max_top(), Some(2));

    // Pending scroll targets trailing empty row at line 2 (`old_last + 1`), then another test checks line 1.
    let mut vs_trailing = VerticalScrollState::default();
    let batch_trailing = vs_trailing.prepare_intent(&s1, 1, 1);
    assert_eq!(batch_trailing.anchor_line, 2);

    // Multi-splice `0xA2`:
    //   Splice 0 inserts "x" at line 0 (`stepOldLast=1 -> stepNewLast=2`, line 2 -> 3).
    //   Splice 1 deletes "b" at pre-batch index 1 (`stepOldLast=2 -> stepNewLast=1`, yielding `["x", "a", ""]`).
    let mut w2 = resident_window(&["x", "a", ""], 1, 11, 1, 0);
    w2.geometry.as_mut().unwrap().viewport_rows = 1;
    let ins_x = Row {
        row_id: 801,
        content_hash: 801,
        ..text_row(1, 0, "x")
    };
    let delta = rows_delta(
        Some(&rows_delta_header(&w2)),
        None,
        Some(&SpliceList {
            base_row_count: 3,
            result_row_count: 3,
            splices: vec![
                Splice {
                    start_index: 0,
                    delete_count: 0,
                    insert: vec![Entry::Full(ins_x)],
                },
                Splice {
                    start_index: 1,
                    delete_count: 1,
                    insert: Vec::new(),
                },
            ],
        }),
        &sections_of(&w2),
    );
    apply_frame(&mut model, 2, 1, vec![delta]);
    let s2 = source_of(&model, 1);
    let shifts = s2.window().source_line_shifts();
    assert_eq!(shifts.len(), 2);
    assert_eq!(shifts[0].previous_last_text_line, 1);
    assert_eq!(shifts[0].new_last_text_line, 2);
    assert_eq!(shifts[1].previous_last_text_line, 2);
    assert_eq!(shifts[1].new_last_text_line, 1);

    let out_trailing = vs_trailing.reconcile(&s2, Some(&s1));
    assert!(!out_trailing.reset_remainder);
    // Line 2 (`old_last + 1`) shifts 2 -> 3 -> 2 without prematurely clamping to 1.
    assert_eq!(vs_trailing.pending().unwrap().anchor_line, 2);

    // Tracked line 1 ("b", `<= old_last=1`) in a fresh tracker starting from line 0 + 1:
    // shifts 1 -> 2 on splice 0, then clamps 2 -> 1 ("a") on splice 1 via `stepOldLast=2`.
    let mut model_b = committed(&{
        let mut w0 = resident_window(&["a", "b", ""], 0, 10, 1, 0);
        w0.geometry.as_mut().unwrap().viewport_rows = 1;
        w0
    });
    let sb1 = source_of(&model_b, 1);
    let mut vs_b = VerticalScrollState::default();
    assert_eq!(vs_b.prepare_intent(&sb1, 1, 1).anchor_line, 1);
    let ins_x_b = Row {
        row_id: 802,
        content_hash: 802,
        ..text_row(1, 0, "x")
    };
    let delta_b = rows_delta(
        Some(&rows_delta_header(&w2)),
        None,
        Some(&SpliceList {
            base_row_count: 3,
            result_row_count: 3,
            splices: vec![
                Splice {
                    start_index: 0,
                    delete_count: 0,
                    insert: vec![Entry::Full(ins_x_b)],
                },
                Splice {
                    start_index: 1,
                    delete_count: 1,
                    insert: Vec::new(),
                },
            ],
        }),
        &sections_of(&w2),
    );
    apply_frame(&mut model_b, 2, 1, vec![delta_b]);
    let sb2 = source_of(&model_b, 1);
    let _ = vs_b.reconcile(&sb2, Some(&sb1));
    assert_eq!(vs_b.pending().unwrap().anchor_line, 1);
}

#[test]
fn buffer_switch_advances_content_epoch_stamped_on_subsequent_scroll_batches() {
    let lines_a: Vec<&str> = (0..40).map(|_| "buffer a").collect();
    let mut w1 = resident_window(&lines_a, 5, 3, 1, 0);
    w1.content_epoch = 11;
    w1.scroll_presentation.as_mut().unwrap().content_epoch = 11;
    let mut model = committed(&w1);
    let s1 = source_of(&model, 1);

    let mut vs = VerticalScrollState::default();
    let old_batch = vs.prepare_intent(&s1, 1, 2);
    assert_eq!(old_batch.content_epoch, 11);

    let lines_b: Vec<&str> = (0..30).map(|_| "buffer b").collect();
    let mut w2 = text_window(1, 29, StoreMode::Resident, &lines_b);
    w2.scroll_presentation = Some(GuiWindowContentScrollPresentation {
        window_id: 1,
        flags: 0x01,
        anchor_top: 0,
        anchor_left: 0,
        anchor_visual_row_offset: 0,
        visible_start_line: 0,
        visible_end_line: 10,
        overscan_start_line: 0,
        overscan_end_line: 30,
        content_epoch: 29,
        layout_generation: 2,
        scroll_seq: 1,
        horizontal_pan_ack: 0,
        horizontal_pan_limit: 0,
        scroll_ack: 0,
        authoritative_scroll_seq: 2,
        fold_generation: 3,
        buffer_sequence: 0,
    });
    apply_frame(&mut model, 2, 1, vec![full_window(&w2)]);
    let s2 = source_of(&model, 1);

    let outcome = vs.reconcile(&s2, Some(&s1));
    assert!(outcome.reset_remainder);

    let new_batch = vs.prepare_intent(&s2, 2, 1);
    assert_eq!(new_batch.content_epoch, 29);
    assert_eq!(new_batch.authoritative_scroll_seq, 2);
    assert_eq!(new_batch.fold_generation, 3);
    assert_eq!(new_batch.anchor_line, 1);
}

#[test]
fn pending_matches_preserves_prediction_across_non_reset_content_epoch_bump() {
    let lines: Vec<&str> = (0..40).map(|_| "line").collect();
    let mut w1 = resident_window(&lines, 5, 3, 1, 0);
    w1.content_epoch = 11;
    w1.scroll_presentation.as_mut().unwrap().content_epoch = 11;
    let mut model = committed(&w1);
    let s1 = source_of(&model, 1);

    let mut vs = VerticalScrollState::default();
    let batch = vs.prepare_intent(&s1, 1, 2);
    assert_eq!(batch.content_epoch, 11);
    assert_eq!(vs.pending().unwrap().anchor_line, 7);

    // Non-authoritative content_epoch bump without SCROLL_RESET_REQUIRED keeps pending intact when should_reset is false.
    let mut w2 = resident_window(&lines, 5, 3, 1, 0);
    w2.content_epoch = 29;
    w2.scroll_presentation.as_mut().unwrap().content_epoch = 29;
    w2.scroll_presentation.as_mut().unwrap().layout_generation = 2;
    apply_frame(&mut model, 2, 1, vec![full_window(&w2)]);
    let s2 = source_of(&model, 1);
    assert!(!VerticalScrollState::should_reset(
        s1.window().scroll_presentation(),
        s2.window().scroll_presentation(),
    ));

    let outcome = vs.reconcile(&s2, Some(&s1));
    assert!(!outcome.reset_remainder);
    assert_eq!(vs.pending().unwrap().anchor_line, 7);
    assert_eq!(vs.pending_line_offset(&s2), 2);
}

#[test]
fn pending_matches_discards_prediction_on_reset_epoch_or_authority_mismatch_without_should_reset() {
    let lines: Vec<&str> = (0..40).map(|_| "line").collect();
    let mut w1 = resident_window(&lines, 5, 3, 4, 0);
    w1.content_epoch = 11;
    w1.scroll_presentation.as_mut().unwrap().content_epoch = 11;
    let model1 = committed(&w1);
    let s1 = source_of(&model1, 1);

    // Arm 1: content_epoch differs and SCROLL_RESET_REQUIRED is set (authority unchanged), with prev_scroll = None so should_reset is false.
    let mut vs_epoch_reset = VerticalScrollState::default();
    let _ = vs_epoch_reset.prepare_intent(&s1, 1, 2);
    let mut w_epoch_reset = resident_window(&lines, 5, 3, 4, 0);
    w_epoch_reset.content_epoch = 29;
    {
        let sp = w_epoch_reset.scroll_presentation.as_mut().unwrap();
        sp.content_epoch = 29;
        sp.flags = 0x01; // SCROLL_RESET_REQUIRED
    }
    let model_epoch_reset = committed(&w_epoch_reset);
    let s_epoch_reset = source_of(&model_epoch_reset, 1);
    assert!(!VerticalScrollState::should_reset(
        None,
        s_epoch_reset.window().scroll_presentation(),
    ));
    assert_eq!(vs_epoch_reset.pending_line_offset(&s_epoch_reset), 0);
    let outcome_epoch = vs_epoch_reset.reconcile(&s_epoch_reset, None);
    assert!(outcome_epoch.reset_remainder);
    assert!(vs_epoch_reset.pending().is_none());

    // Arm 2: authoritative_scroll_seq differs without SCROLL_RESET_REQUIRED, with prev_scroll = None so should_reset is false.
    let mut vs_auth_mismatch = VerticalScrollState::default();
    let _ = vs_auth_mismatch.prepare_intent(&s1, 1, 2);
    let mut w_auth_mismatch = resident_window(&lines, 5, 3, 5, 0);
    w_auth_mismatch.content_epoch = 11;
    w_auth_mismatch
        .scroll_presentation
        .as_mut()
        .unwrap()
        .content_epoch = 11;
    let model_auth_mismatch = committed(&w_auth_mismatch);
    let s_auth_mismatch = source_of(&model_auth_mismatch, 1);
    assert!(!VerticalScrollState::should_reset(
        None,
        s_auth_mismatch.window().scroll_presentation(),
    ));
    assert_eq!(vs_auth_mismatch.pending_line_offset(&s_auth_mismatch), 0);
    let outcome_auth = vs_auth_mismatch.reconcile(&s_auth_mismatch, None);
    assert!(outcome_auth.reset_remainder);
    assert!(vs_auth_mismatch.pending().is_none());

    // prepare_intent also rejects stale pending via pending_matches and computes from the new committed rank.
    let mut vs_prepare = VerticalScrollState::default();
    let _ = vs_prepare.prepare_intent(&s1, 1, 4);
    let fresh_batch = vs_prepare.prepare_intent(&s_auth_mismatch, 2, 1);
    assert_eq!(fresh_batch.authoritative_scroll_seq, 5);
    assert_eq!(fresh_batch.anchor_line, 6);
}
