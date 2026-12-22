//! The row rules the crate checks without walking a window: the misplaced wrap continuation a splice can create, and the anchor walk that starts from the last anchor.

use minga_reference::bugs::{set_resident_sections, text_window};
use minga_reference::frame::Frame as ReferenceFrame;
use minga_reference::generate::{semantics_delta, spliced_semantics, window_commands};
use minga_reference::state::{Row as NeutralRow, StoreMode, Window as NeutralWindow};
use minga_wire::Command;
use minga_wire::generated::enums::FrameRejectionReason;

use super::{applied, apply, keyframe, rejected, row, same_as_reference, splice, splice_delta};
use crate::model::Model;
use crate::pure::rows::{
    ROW_BLOCK_DECORATION, ROW_NORMAL, ROW_VIRTUAL_LINE, ROW_WRAP_CONTINUATION,
};

/// A resident window of `mode` holding `rows`, with the geometry that counts them, and semantics when it is wrapped.
fn resident(mode: StoreMode, rows: Vec<NeutralRow>) -> NeutralWindow {
    let mut window = text_window(1, 1, mode, &[]);
    window.rows = rows;
    window.semantics = None;
    set_resident_sections(&mut window);
    window
}

/// The commands that splice `before` into a window holding `rows`, and that window: the row delta, and the delta 0xA9 that follows the splices when the window holds semantics. `viewport_top` is the new anchor line.
fn spliced(
    before: &NeutralWindow,
    rows: Vec<NeutralRow>,
    splices: Vec<minga_reference::build::Splice>,
    viewport_top: u32,
) -> (Vec<Command>, NeutralWindow) {
    let mut after = before.clone();
    after.rows = rows;
    let held = after.semantics.take();
    set_resident_sections(&mut after);
    if let Some(geometry) = &mut after.geometry {
        geometry.viewport_top = viewport_top;
    }
    let shapes: Vec<(u32, u32, u32)> = splices
        .iter()
        .map(|s| (s.start_index, s.delete_count, s.insert.len() as u32))
        .collect();
    let mut commands = vec![splice_delta(before, &after, splices)];
    if let Some(held) = held {
        let (semantics, inserted) = spliced_semantics(&held, &after, &shapes, 0);
        commands.push(semantics_delta(
            after.window_id,
            held.revision,
            &semantics,
            &shapes,
            &inserted,
        ));
        after.semantics = Some(semantics);
    }
    (commands, after)
}

/// A wrap continuation that a splice leaves first, or right after a virtual line or a block decoration, is not a valid resident store, and the frame changes nothing. The count the store keeps of such rows follows every splice, so it does not have to look at the whole window.
#[test]
fn a_splice_cannot_leave_a_wrap_continuation_out_of_place() {
    let n0 = row(10, ROW_NORMAL, 1, "first");
    let c1 = row(11, ROW_WRAP_CONTINUATION, 0, " wrapped");
    let v2 = row(12, ROW_VIRTUAL_LINE, 0, "virtual");
    let n3 = row(13, ROW_NORMAL, 1, "second");
    let c4 = row(14, ROW_WRAP_CONTINUATION, 0, " wrapped");
    let b5 = row(15, ROW_BLOCK_DECORATION, 0, "block");
    let base = resident(
        StoreMode::ResidentWrapped,
        vec![n0.clone(), c1.clone(), v2.clone(), n3.clone(), c4.clone()],
    );
    let first = keyframe(1, window_commands(&base));

    // Deleting `n3` leaves `c4` after the virtual line.
    let (commands, _) = spliced(
        &base,
        vec![n0.clone(), c1.clone(), v2.clone(), c4.clone()],
        vec![splice(3, 1, &[])],
        0,
    );
    let after_virtual = ReferenceFrame::committed(1, 2, 1, commands);
    // Inserting a block decoration between `n3` and `c4`.
    let (commands, _) = spliced(
        &base,
        vec![
            n0.clone(),
            c1.clone(),
            v2.clone(),
            n3.clone(),
            b5.clone(),
            c4.clone(),
        ],
        vec![splice(4, 0, std::slice::from_ref(&b5))],
        0,
    );
    let after_block = ReferenceFrame::committed(1, 3, 1, commands);
    // A continuation inserted first.
    let c6 = row(16, ROW_WRAP_CONTINUATION, 0, " lead");
    let (commands, _) = spliced(
        &base,
        vec![
            c6.clone(),
            n0.clone(),
            c1.clone(),
            v2.clone(),
            n3.clone(),
            c4.clone(),
        ],
        vec![splice(0, 0, std::slice::from_ref(&c6))],
        0,
    );
    let leading = ReferenceFrame::committed(1, 4, 1, commands);
    // Deleting `n3` and `c4` together is valid, and so is the store a later splice puts a normal row back into.
    let (commands, trimmed) = spliced(
        &base,
        vec![n0.clone(), c1.clone(), v2.clone()],
        vec![splice(3, 2, &[])],
        0,
    );
    let trim = ReferenceFrame::committed(1, 5, 1, commands);
    let n7 = row(17, ROW_NORMAL, 1, "third");
    let (commands, _) = spliced(
        &trimmed,
        vec![n0, c1, v2, n7.clone(), c4.clone()],
        vec![splice(3, 0, &[n7, c4])],
        0,
    );
    let restore = ReferenceFrame::committed(1, 6, 5, commands);

    let mut model = Model::new();
    applied(apply(&mut model, &first));
    for frame in [&after_virtual, &after_block, &leading] {
        assert_eq!(
            rejected(apply(&mut model, frame)),
            FrameRejectionReason::InvalidRetainedRows
        );
    }
    applied(apply(&mut model, &trim));
    applied(apply(&mut model, &restore));
    same_as_reference(&[first, after_virtual, after_block, leading, trim, restore]);
}

/// The source line of every row, by the resident rule, and the row an anchor on `line` with offset 0 names: a scan from row 0, which the model does not do.
fn anchor_by_scan(rows: &[NeutralRow], line: u32) -> u64 {
    let mut before = 0;
    for (index, row) in rows.iter().enumerate() {
        if row.source_lines > 0 && line < before + row.source_lines {
            return if before == 0 { 0 } else { index as u64 };
        }
        before += row.source_lines;
    }
    panic!("no line {line}");
}

/// The anchor of a resident window is found by walking from the last one, moved by every splice in front of it. Splices before, around and after the anchor, and scrolls both ways, resolve the row a scan from row 0 finds.
#[test]
fn the_anchor_walk_follows_splices_and_scrolls() {
    let mut next_id = 1000;
    let mut fresh = |row_type: u8| {
        next_id += 1;
        let lines = u32::from(row_type == ROW_NORMAL);
        row(next_id, row_type, lines, "line")
    };
    let rows: Vec<NeutralRow> = (0..40).map(|_| fresh(ROW_NORMAL)).collect();
    let mut window = resident(StoreMode::Resident, rows.clone());
    window.geometry.as_mut().unwrap().viewport_top = 20;
    let mut frames = vec![keyframe(1, window_commands(&window))];
    let mut expected = vec![(20, anchor_by_scan(&window.rows, 20))];

    // Two virtual lines before the anchor: line 20 moves down two rows.
    let inserted = [fresh(ROW_VIRTUAL_LINE), fresh(ROW_VIRTUAL_LINE)];
    let mut rows_now = window.rows.clone();
    rows_now.splice(5..5, inserted.iter().cloned());
    let (commands, after) = spliced(&window, rows_now, vec![splice(5, 0, &inserted)], 20);
    frames.push(ReferenceFrame::committed(1, 2, 1, commands));
    expected.push((20, anchor_by_scan(&after.rows, 20)));
    window = after;

    // Delete the anchor's own row and the rows around it, and scroll to line 25.
    let mut rows_now = window.rows.clone();
    rows_now.drain(20..25);
    let (commands, after) = spliced(&window, rows_now, vec![splice(20, 5, &[])], 25);
    frames.push(ReferenceFrame::committed(1, 3, 2, commands));
    expected.push((25, anchor_by_scan(&after.rows, 25)));
    window = after;

    // Insert after the anchor, and before it, in one command.
    let early = [fresh(ROW_NORMAL)];
    let late = [fresh(ROW_NORMAL), fresh(ROW_BLOCK_DECORATION)];
    let mut rows_now = window.rows.clone();
    rows_now.splice(30..30, late.iter().cloned());
    rows_now.splice(2..3, early.iter().cloned());
    let (commands, after) = spliced(
        &window,
        rows_now,
        vec![splice(2, 1, &early), splice(30, 0, &late)],
        25,
    );
    frames.push(ReferenceFrame::committed(1, 4, 3, commands));
    expected.push((25, anchor_by_scan(&after.rows, 25)));
    window = after;

    // Scroll back to line 3, then to the last line.
    for (seq, line) in [
        (5, 3),
        (
            6,
            window.geometry.as_ref().unwrap().viewport_total_lines - 1,
        ),
    ] {
        let (commands, after) = spliced(&window, window.rows.clone(), Vec::new(), line);
        frames.push(ReferenceFrame::committed(1, seq, seq - 1, commands));
        expected.push((line, anchor_by_scan(&after.rows, line)));
        window = after;
    }

    let mut model = Model::new();
    for (frame, (line, row)) in frames.iter().zip(&expected) {
        applied(apply(&mut model, frame));
        let anchor = model.committed().window(1).unwrap().anchor().unwrap();
        assert_eq!((anchor.row, anchor.line), (*row, u64::from(*line)));
    }
    same_as_reference(&frames);
}
