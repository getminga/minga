//! The retention rule (`minga_model::store`): a committed row owns its own bytes, so a row that stays does not keep the packet buffer it arrived in alive.
//!
//! The test counts live heap bytes with a counting global allocator, so it is the only test in this binary: another test running beside it would move the count.

use std::alloc::System;

use minga_model::{Frame, FrameEnd, Model, Status};
use minga_reference::build::{Entry, Splice, SpliceList, rows_delta, theme};
use minga_reference::frame::{Frame as ReferenceFrame, FrameEnd as ReferenceEnd};
use minga_reference::generate::{content_hash, full_window, rows_delta_header, sections_of};
use minga_reference::state::{Row, StoreMode, Window};
use stats_alloc::{INSTRUMENTED_SYSTEM, StatsAlloc};

#[global_allocator]
static GLOBAL: &StatsAlloc<System> = &INSTRUMENTED_SYSTEM;

/// Small rows the deltas replace one at a time.
const SMALL_ROWS: u32 = 200;
/// The text of the large row every delta carries beside the small one.
const LARGE_ROW_BYTES: usize = 16 * 1024;
const DELTAS: u32 = 10_000;
/// How far live memory may move from where it was after the keyframe, when the model held the same number of rows of the same sizes. If each small row kept the buffer it arrived in, `SMALL_ROWS` buffers of more than `LARGE_ROW_BYTES` each, about 3.2 MiB, would stay alive.
const SLACK_BYTES: i64 = 512 * 1024;

/// Bytes allocated and not yet freed. `stats_alloc` adds a reallocation's growth to `bytes_allocated` and its shrinkage to `bytes_deallocated`, so the difference is the live total.
fn live_bytes() -> i64 {
    let stats = GLOBAL.stats();
    stats.bytes_allocated as i64 - stats.bytes_deallocated as i64
}

fn row(row_id: u64, buf_line: u32, text: Vec<u8>) -> Row {
    let mut row = Row {
        row_type: 0,
        row_id,
        buf_line,
        content_hash: 0,
        source_lines: 1,
        text,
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

/// Delta `step` replaces small row `step % SMALL_ROWS` and the large last row with new rows, so its one row section holds a small row that stays and a large row the next delta deletes.
fn delta(window: &mut Window, step: u32) -> ReferenceFrame {
    let index = step % SMALL_ROWS;
    let small = row(
        1_000_000 + u64::from(step),
        index,
        format!("line {step}").into_bytes(),
    );
    let large = row(
        2_000_000 + u64::from(step),
        SMALL_ROWS,
        vec![b'x'; LARGE_ROW_BYTES],
    );
    let base = window.rows.len() as u32;
    window.rows[index as usize] = small.clone();
    window.rows[SMALL_ROWS as usize] = large.clone();
    let command = rows_delta(
        Some(&rows_delta_header(window)),
        None,
        Some(&SpliceList {
            base_row_count: base,
            result_row_count: base,
            splices: vec![
                Splice {
                    start_index: index,
                    delete_count: 1,
                    insert: vec![Entry::Full(small)],
                },
                Splice {
                    start_index: SMALL_ROWS,
                    delete_count: 1,
                    insert: vec![Entry::Full(large)],
                },
            ],
        }),
        &sections_of(window),
    );
    ReferenceFrame::committed(1, step + 2, step + 1, vec![command])
}

#[test]
fn memory_stays_bounded_across_ten_thousand_small_deltas() {
    let mut window = Window {
        window_id: 1,
        content_epoch: 1,
        mode: StoreMode::Windowed,
        ..Window::default()
    };
    for line in 0..SMALL_ROWS {
        window
            .rows
            .push(row(u64::from(line) + 1, line, b"start".to_vec()));
    }
    window
        .rows
        .push(row(999_999, SMALL_ROWS, vec![b'x'; LARGE_ROW_BYTES]));

    let mut model = Model::new();
    let first = ReferenceFrame::committed(1, 1, 0, vec![theme(1), full_window(&window)]);
    assert!(matches!(
        apply(&mut model, &first),
        Some(Status::Applied(_))
    ));
    drop(first);
    let start = live_bytes();

    for step in 0..DELTAS {
        let frame = delta(&mut window, step);
        assert!(matches!(
            apply(&mut model, &frame),
            Some(Status::Applied(_))
        ));
        drop(frame);
        if step % 250 == 0 {
            let drift = live_bytes() - start;
            assert!(
                drift < SLACK_BYTES,
                "after {step} deltas live memory grew {drift} bytes past the keyframe's"
            );
        }
    }
    let drift = live_bytes() - start;
    assert!(
        drift < SLACK_BYTES,
        "after {DELTAS} deltas live memory grew {drift} bytes"
    );

    // What the model holds after the deltas, against a new model that took the same rows from one keyframe: a model that kept each delta's buffer would hold one per small row.
    let before_drop = live_bytes();
    drop(model);
    let after_deltas = before_drop - live_bytes();
    let before_fresh = live_bytes();
    let mut fresh = Model::new();
    let whole = ReferenceFrame::committed(1, 1, 0, vec![theme(1), full_window(&window)]);
    assert!(matches!(
        apply(&mut fresh, &whole),
        Some(Status::Applied(_))
    ));
    drop(whole);
    let from_keyframe = live_bytes() - before_fresh;
    eprintln!(
        "after {DELTAS} deltas the model holds {after_deltas} bytes; from one keyframe of the same rows it holds {from_keyframe}; drift from the first keyframe {drift:+}"
    );
    assert!(
        after_deltas < from_keyframe + SLACK_BYTES,
        "the model holds {after_deltas} bytes after the deltas and {from_keyframe} from one keyframe"
    );
}
