//! Times applying frames to the committed model (#5481, criterion 3): a 50,000-row keyframe, and a one-row delta to a 100,000-row window. Decoding is not timed; `minga-wire`'s `keyframe_decode` bench times that.
//!
//! The document is the generated 50,000-line Elixir file `minga-wire/benches/keyframe_decode.rs` decodes, in an unwrapped resident store (the whole document, as the BEAM sends a resident window), with about 11 highlight spans per row in the `highlighted` keyframe. The bench also times the one-pass build of the row store and of the row-id index alone, which the perf trial (#5398) found was about 70% of keyframe time.
//!
//! The delta replaces one row of a 100,000-row resident window whose anchor is on line 50,000, once after the anchor and once before it, which moves the anchor hint. Each run applies the delta to a clone of the committed model, which costs nothing because the clone shares every store, and the clone is dropped outside the timed region.
//!
//! Run with `cargo bench --locked -p minga-model --bench apply` from `rust/`. Set `MINGA_BENCH_RUNS` to change the number of timed keyframe applies (default 100; the deltas run 50 times as many).

use std::hint::black_box;
use std::time::Instant;

use minga_model::pure::rows::StoreMode as ModelStoreMode;
use minga_model::store::{RowIndex, RowStore};
use minga_model::{Frame, FrameEnd, Model, Status};
use minga_reference::bugs::set_resident_sections;
use minga_reference::build::{Entry, Splice, SpliceList, rows_delta, theme};
use minga_reference::frame::{Frame as ReferenceFrame, FrameEnd as ReferenceEnd};
use minga_reference::generate::{content_hash, full_window, rows_delta_header, sections_of};
use minga_reference::state::{Row, StoreMode, Window};
use minga_wire::generated::messages::Span;

const WARMUP: usize = 5;

/// Line `index` (1-based) of the generated document, as `bench/frame_staging_capture.exs` writes it.
fn line(index: usize) -> String {
    match index % 5 {
        0 => format!("  def function_{index}(value), do: value + {index}"),
        1 => format!("  # comment line {index} alpha beta gamma delta"),
        2 => format!("  @spec function_{}(integer()) :: integer()", index + 3),
        3 => format!("  defp helper_{index}(%{{key: key}}), do: {{:ok, key, \"text {index}\"}}"),
        _ => String::new(),
    }
}

fn row(index: usize, row_id: u64, highlighted: bool) -> Row {
    let text = line(index);
    let count = if highlighted {
        (text.len() / 2).min(14)
    } else {
        0
    };
    let spans = (0..count)
        .map(|span| Span {
            start_col: (span * 2) as u16,
            end_col: (span * 2 + 2) as u16,
            fg: 0xC6_78DD,
            bg: 0,
            attrs: (span % 2) as u8,
            font_weight: 0,
            font_id: 0,
        })
        .collect();
    let mut row = Row {
        row_type: 0,
        row_id,
        buf_line: (index - 1) as u32,
        content_hash: 0,
        source_lines: 1,
        text: text.into_bytes(),
        spans,
        inline_objects: Vec::new(),
    };
    row.content_hash = content_hash(&row);
    row
}

/// An unwrapped resident window of `lines` rows with its anchor on line `anchor`.
fn document(lines: usize, highlighted: bool, anchor: u32) -> Window {
    let mut window = Window {
        window_id: 1,
        content_epoch: 1,
        mode: StoreMode::Resident,
        ..Window::default()
    };
    window.rows = (1..=lines)
        .map(|index| row(index, index as u64, highlighted))
        .collect();
    set_resident_sections(&mut window);
    window.geometry.as_mut().unwrap().viewport_top = anchor;
    window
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

/// The delta that replaces row `index` of `window` with a new row.
fn one_row_delta(window: &Window, index: usize) -> ReferenceFrame {
    let mut after = window.clone();
    let mut fresh = row(index + 1, 10_000_000, true);
    fresh.text = b"  def changed(value), do: value".to_vec();
    fresh.content_hash = content_hash(&fresh);
    after.rows[index] = fresh.clone();
    let command = rows_delta(
        Some(&rows_delta_header(&after)),
        None,
        Some(&SpliceList {
            base_row_count: window.rows.len() as u32,
            result_row_count: after.rows.len() as u32,
            splices: vec![Splice {
                start_index: index as u32,
                delete_count: 1,
                insert: vec![Entry::Full(fresh)],
            }],
        }),
        &sections_of(&after),
    );
    ReferenceFrame::committed(1, 2, 1, vec![command])
}

/// Nearest-rank percentile of sorted samples, in milliseconds.
fn rank(sorted: &[f64], p: f64) -> f64 {
    let at = ((p * sorted.len() as f64).ceil() as usize).clamp(1, sorted.len());
    sorted[at - 1]
}

fn report(label: &str, mut samples: Vec<f64>) {
    samples.sort_by(f64::total_cmp);
    println!(
        "{label}, {} runs: min {:.3} ms, p50 {:.3} ms, p95 {:.3} ms, p99 {:.3} ms",
        samples.len(),
        samples[0],
        rank(&samples, 0.50),
        rank(&samples, 0.95),
        rank(&samples, 0.99),
    );
}

/// Times `run` on a fresh value from `setup` each time, dropping the value and what `run` returns outside the timed region.
fn time<S, R>(
    runs: usize,
    mut setup: impl FnMut() -> S,
    mut run: impl FnMut(&mut S) -> R,
) -> Vec<f64> {
    let mut samples = Vec::with_capacity(runs);
    for index in 0..WARMUP + runs {
        let mut state = setup();
        let start = Instant::now();
        let result = run(&mut state);
        let elapsed = start.elapsed();
        drop(black_box(result));
        drop(state);
        if index >= WARMUP {
            samples.push(elapsed.as_secs_f64() * 1000.0);
        }
    }
    samples
}

fn main() {
    let runs: usize = std::env::var("MINGA_BENCH_RUNS")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(100);

    for (label, highlighted) in [("plain", false), ("highlighted", true)] {
        let window = document(50_000, highlighted, 25_000);
        let frame = ReferenceFrame::committed(1, 1, 0, vec![theme(1), full_window(&window)]);
        let mut check = Model::new();
        assert!(matches!(
            apply(&mut check, &frame),
            Some(Status::Applied(_))
        ));
        let samples = time(runs, Model::new, |model| apply(model, black_box(&frame)));
        report(&format!("{label} 50,000-row keyframe, apply"), samples);

        let rows: Vec<_> = check
            .committed()
            .window(1)
            .unwrap()
            .store()
            .rows()
            .iter()
            .cloned()
            .collect();
        let samples = time(
            runs,
            || rows.clone(),
            |rows| RowStore::build(std::mem::take(rows), ModelStoreMode::Resident),
        );
        report(
            &format!("{label} 50,000-row keyframe, row store and index alone"),
            samples,
        );
        let samples = time(
            runs,
            || rows.clone(),
            |rows| {
                let mut index = RowIndex::default();
                for row in rows.iter() {
                    index.insert(row.row_id(), row.clone());
                }
                index
            },
        );
        report(
            &format!("{label} 50,000-row keyframe, row-id index alone"),
            samples,
        );
    }

    let window = document(100_000, true, 50_000);
    let mut committed = Model::new();
    let first = ReferenceFrame::committed(1, 1, 0, vec![theme(1), full_window(&window)]);
    assert!(matches!(
        apply(&mut committed, &first),
        Some(Status::Applied(_))
    ));
    for (label, index) in [("after the anchor", 70_000), ("before the anchor", 1_000)] {
        let frame = one_row_delta(&window, index);
        let mut check = committed.clone();
        assert!(matches!(
            apply(&mut check, &frame),
            Some(Status::Applied(_))
        ));
        let samples = time(
            runs * 50,
            || committed.clone(),
            |model| apply(model, black_box(&frame)),
        );
        report(
            &format!("one-row delta to a 100,000-row window, {label}"),
            samples,
        );
    }
}
