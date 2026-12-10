//! A small delta to a large window shares the row vector and the row-id index with the model before it, so applying it allocates a small fraction of what building the window did. A model that rebuilt either one would allocate at least one entry per row.
//!
//! The test counts the bytes allocated while a frame applies with a counting global allocator, so it is the only test in this binary: another test running beside it would move the count.

use std::alloc::System;

use minga_model::{Frame, FrameEnd, Model, Status};
use minga_reference::build::{Entry, Splice, SpliceList, rows_delta, theme};
use minga_reference::frame::{Frame as ReferenceFrame, FrameEnd as ReferenceEnd};
use minga_reference::generate::{content_hash, full_window, rows_delta_header, sections_of};
use minga_reference::state::{Row, StoreMode, Window};
use stats_alloc::{INSTRUMENTED_SYSTEM, Region, StatsAlloc};

#[global_allocator]
static GLOBAL: &StatsAlloc<System> = &INSTRUMENTED_SYSTEM;

const ROWS: u32 = 100_000;

fn row(row_id: u64, buf_line: u32) -> Row {
    let mut row = Row {
        row_type: 0,
        row_id,
        buf_line,
        content_hash: 0,
        source_lines: 1,
        text: format!("  def function_{row_id}(value), do: value").into_bytes(),
        spans: Vec::new(),
        inline_objects: Vec::new(),
    };
    row.content_hash = content_hash(&row);
    row
}

fn apply(model: &mut Model, frame: &ReferenceFrame) -> Option<Status> {
    let ReferenceEnd::Commit(commit) = frame.end() else {
        panic!("a committed frame");
    };
    model.apply(&Frame {
        begin: frame.begin(),
        commands: frame.commands(),
        end: FrameEnd::Commit(commit),
    })
}

/// The delta that replaces `delete` rows at `start` of `window` with `insert`, and `window` after it.
fn delta(
    window: &mut Window,
    frame_seq: u32,
    start: u32,
    delete: u32,
    insert: Vec<Row>,
) -> ReferenceFrame {
    let base = window.rows.len() as u32;
    let at = start as usize;
    window
        .rows
        .splice(at..at + delete as usize, insert.iter().cloned());
    for (line, row) in window.rows.iter_mut().enumerate() {
        row.buf_line = line as u32;
    }
    let command = rows_delta(
        Some(&rows_delta_header(window)),
        None,
        Some(&SpliceList {
            base_row_count: base,
            result_row_count: window.rows.len() as u32,
            splices: vec![Splice {
                start_index: start,
                delete_count: delete,
                insert: insert.into_iter().map(Entry::Full).collect(),
            }],
        }),
        &sections_of(window),
    );
    ReferenceFrame::committed(1, frame_seq, frame_seq - 1, vec![command])
}

/// Bytes allocated while `frame` applies, not counting what it frees.
fn allocated_by(model: &mut Model, frame: &ReferenceFrame) -> usize {
    let region = Region::new(GLOBAL);
    assert!(matches!(apply(model, frame), Some(Status::Applied(_))));
    region.change().bytes_allocated
}

#[test]
fn a_small_delta_allocates_a_small_fraction_of_the_window() {
    let mut window = Window {
        window_id: 1,
        content_epoch: 1,
        mode: StoreMode::Windowed,
        ..Window::default()
    };
    window.rows = (0..ROWS)
        .map(|line| row(u64::from(line) + 1, line))
        .collect();

    let mut model = Model::new();
    let first = ReferenceFrame::committed(1, 1, 0, vec![theme(1), full_window(&window)]);
    let keyframe = allocated_by(&mut model, &first);
    drop(first);

    // A reader holds each model, so nothing can be updated in place.
    let mut held = Vec::new();
    let shapes: [(&str, u32, u32, u32); 3] = [
        ("replaces a row", 50_000, 1, 1),
        ("inserts a row", 30_000, 0, 1),
        ("deletes a row", 70_000, 1, 0),
    ];
    for (frame_seq, (label, start, delete, insert)) in (2u32..).zip(shapes) {
        let rows = (0..insert)
            .map(|offset| {
                row(
                    10_000_000 + u64::from(frame_seq * 10 + offset),
                    start + offset,
                )
            })
            .collect();
        let frame = delta(&mut window, frame_seq, start, delete, rows);
        held.push(model.committed().clone());
        let bytes = allocated_by(&mut model, &frame);
        eprintln!(
            "a delta that {label} allocates {bytes} bytes; the keyframe allocated {keyframe}"
        );
        assert!(
            bytes * 50 < keyframe,
            "a delta that {label} allocates {bytes} bytes against {keyframe} for the keyframe"
        );
    }
}
