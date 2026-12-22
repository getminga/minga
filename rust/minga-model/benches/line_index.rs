//! Times the row store's line index (#5947): what a splice costs as the window grows, what a commit and a far line query cost on a 100,000-row window, and the same queries answered by walking rows, as they were before the index.
//!
//! The budget is the one #5815 set for a frame of the shared core: a frame of scrolling a large file costs within 2x of a frame of typing in a small one, which it measured at about 17 µs, so 34 µs. The bench prints each p95 beside that budget.
//!
//! - **Splice cost by window size.** `RowStore::splice` replacing one row at a random place in unwrapped resident windows of 1,000 rows up to `MAX_WINDOW_ROWS` (131,072), the most a frame may leave in a window. The p95 should stay flat as the window grows.
//! - **Snapshot.** Cloning the largest store, which shares every node.
//! - **Commits to a 100,000-row window** through `Model::apply`, on a clone of the committed model: a one-row delta, and a delta that moves the anchor 45,000 lines (from line 50,000 to 95,000, as a scrollbar jump does), whose anchor the store finds through the index.
//! - **Far queries on 100,000 rows.** `lines_before`, `group_of_line` and `resolve_anchor` at random rows and lines, and `pure::anchor::resolve_anchor` walking from row 0, which is what a query far from the last anchor cost before.
//!
//! Run with `cargo bench --locked -p minga-model --bench line_index` from `rust/`. Set `MINGA_BENCH_RUNS` to change the number of timed runs per case (default 2,000).

use std::hint::black_box;
use std::time::Instant;

use minga_model::limits::MAX_WINDOW_ROWS;
use minga_model::pure::anchor::{LinePosition, resolve_anchor};
use minga_model::pure::rows::StoreMode as ModelStoreMode;
use minga_model::{Frame, FrameEnd, Model, Status};
use minga_reference::bugs::set_resident_sections;
use minga_reference::build::{Entry, Sections, Splice, SpliceList, rows_delta, theme};
use minga_reference::frame::{Frame as ReferenceFrame, FrameEnd as ReferenceEnd};
use minga_reference::generate::{Rng, content_hash, full_window, rows_delta_header, sections_of};
use minga_reference::state::{Row, StoreMode, Window};
use minga_wire::Command;
use minga_wire::hand::window_rows::RowSplices;

const WARMUP: usize = 50;
/// #5815's per-frame budget: twice the typing frame's 17 µs.
const BUDGET_US: f64 = 34.0;

fn row(index: usize, row_id: u64) -> Row {
    let mut row = Row {
        row_type: 0,
        row_id,
        buf_line: index as u32,
        content_hash: 0,
        source_lines: 1,
        text: format!("  def function_{index}(value), do: value + {index}").into_bytes(),
        spans: Vec::new(),
        inline_objects: Vec::new(),
    };
    row.content_hash = content_hash(&row);
    row
}

/// An unwrapped resident window of `lines` rows with its anchor on line `anchor`.
fn document(lines: usize, anchor: u32) -> Window {
    let mut window = Window {
        window_id: 1,
        content_epoch: 1,
        mode: StoreMode::Resident,
        ..Window::default()
    };
    window.rows = (0..lines)
        .map(|index| row(index, index as u64 + 1))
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

fn committed(window: &Window) -> Model {
    let mut model = Model::new();
    let frame = ReferenceFrame::committed(1, 1, 0, vec![theme(1), full_window(window)]);
    assert!(matches!(
        apply(&mut model, &frame),
        Some(Status::Applied(_))
    ));
    model
}

/// The splice list that replaces row `index` of a window of `rows` rows with a new row.
fn one_row_splice(rows: usize, index: usize) -> SpliceList {
    let mut fresh = row(index, 10_000_000 + index as u64);
    fresh.text = b"  def changed(value), do: value".to_vec();
    fresh.content_hash = content_hash(&fresh);
    SpliceList {
        base_row_count: rows as u32,
        result_row_count: rows as u32,
        splices: vec![Splice {
            start_index: index as u32,
            delete_count: 1,
            insert: vec![Entry::Full(fresh)],
        }],
    }
}

fn row_splices(list: &SpliceList) -> RowSplices {
    match rows_delta(None, None, Some(list), &Sections::default()) {
        Command::GuiWindowRowsDelta(delta) => delta.row_splices.expect("splices"),
        other => panic!("a rows delta, not {other:?}"),
    }
}

/// The committed frame that replaces row `index` of `window` and puts the anchor on line `anchor`.
fn delta(window: &Window, index: usize, anchor: u32) -> ReferenceFrame {
    let list = one_row_splice(window.rows.len(), index);
    let mut after = window.clone();
    let Entry::Full(fresh) = &list.splices[0].insert[0] else {
        unreachable!("the splice inserts a full row");
    };
    after.rows[index] = fresh.clone();
    after.geometry.as_mut().unwrap().viewport_top = anchor;
    let command = rows_delta(
        Some(&rows_delta_header(&after)),
        None,
        Some(&list),
        &sections_of(&after),
    );
    ReferenceFrame::committed(1, 2, 1, vec![command])
}

/// Nearest-rank percentile of sorted samples.
fn rank(sorted: &[f64], p: f64) -> f64 {
    let at = ((p * sorted.len() as f64).ceil() as usize).clamp(1, sorted.len());
    sorted[at - 1]
}

/// Prints the samples' percentiles in microseconds and returns the p95.
fn report(label: &str, mut samples: Vec<f64>) -> f64 {
    samples.sort_by(f64::total_cmp);
    let p95 = rank(&samples, 0.95);
    println!(
        "{label}, {} runs: p50 {:.3} µs, p95 {:.3} µs, p99 {:.3} µs, max {:.3} µs",
        samples.len(),
        rank(&samples, 0.50),
        p95,
        rank(&samples, 0.99),
        samples[samples.len() - 1],
    );
    p95
}

fn verdict(label: &str, p95: f64) {
    let within = if p95 <= BUDGET_US { "within" } else { "OVER" };
    println!("  {label}: p95 {p95:.3} µs, {within} the {BUDGET_US} µs budget of #5815");
}

/// Times `run` on a fresh value from `setup` each time, in microseconds, dropping the value and what `run` returns outside the timed region.
fn time<S, R>(
    runs: usize,
    mut setup: impl FnMut(usize) -> S,
    mut run: impl FnMut(&mut S) -> R,
) -> Vec<f64> {
    let mut samples = Vec::with_capacity(runs);
    for index in 0..WARMUP + runs {
        let mut state = setup(index);
        let start = Instant::now();
        let result = run(&mut state);
        let elapsed = start.elapsed();
        drop(black_box(result));
        drop(state);
        if index >= WARMUP {
            samples.push(elapsed.as_secs_f64() * 1e6);
        }
    }
    samples
}

fn main() {
    let runs: usize = std::env::var("MINGA_BENCH_RUNS")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(2_000);
    let mut rng = Rng::new(5947);

    println!("Splice cost by window size: one row replaced at a random place");
    let mut splice_p95 = Vec::new();
    let mut largest = None;
    for rows in [1_000usize, 10_000, 100_000, MAX_WINDOW_ROWS] {
        let model = committed(&document(rows, 0));
        let store = model.committed().window(1).unwrap().store().clone();
        let splices: Vec<RowSplices> = (0..64)
            .map(|_| row_splices(&one_row_splice(rows, rng.below(rows as u64) as usize)))
            .collect();
        let samples = time(
            runs,
            |index| &splices[index % splices.len()],
            |splices| store.splice(splices, ModelStoreMode::Resident),
        );
        splice_p95.push(report(&format!("  {rows} rows"), samples));
        largest = Some(store);
    }
    let low = splice_p95.iter().copied().fold(f64::INFINITY, f64::min);
    let high = splice_p95.iter().copied().fold(0.0, f64::max);
    println!(
        "  p95 across 1,000 to {MAX_WINDOW_ROWS} rows: {low:.3} to {high:.3} µs ({:.2}x)",
        high / low
    );
    let largest = largest.expect("the largest store");
    let samples = time(runs, |_| (), |_| largest.clone());
    report(
        &format!("Snapshot of the {MAX_WINDOW_ROWS}-row store"),
        samples,
    );

    println!("Commits to a 100,000-row window with its anchor on line 50,000");
    let window = document(100_000, 50_000);
    let model = committed(&window);
    let one_row = delta(&window, 70_000, 50_000);
    let far = delta(&window, 95_010, 95_000);
    for frame in [&one_row, &far] {
        let mut check = model.clone();
        assert!(matches!(apply(&mut check, frame), Some(Status::Applied(_))));
    }
    let mut check = model.clone();
    apply(&mut check, &far);
    assert_eq!(
        check.committed().window(1).unwrap().anchor().unwrap().row,
        95_000
    );
    let samples = time(
        runs,
        |_| model.clone(),
        |model| apply(model, black_box(&one_row)),
    );
    let one_row_p95 = report("  one-row delta", samples);
    let samples = time(
        runs,
        |_| model.clone(),
        |model| apply(model, black_box(&far)),
    );
    let far_p95 = report(
        "  one-row delta that moves the anchor 45,000 lines",
        samples,
    );

    println!("Far queries on the 100,000-row store, at random rows and lines");
    let store = model.committed().window(1).unwrap().store().clone();
    let targets: Vec<u64> = (0..1_024).map(|_| rng.below(100_000)).collect();
    let samples = time(
        runs,
        |index| targets[index % targets.len()],
        |row| store.lines_before(*row),
    );
    let lines_before_p95 = report("  lines_before", samples);
    let samples = time(
        runs,
        |index| targets[index % targets.len()],
        |line| store.group_of_line(*line),
    );
    let group_p95 = report("  group_of_line", samples);
    let samples = time(
        runs,
        |index| targets[index % targets.len()] as u32,
        |line| store.resolve_anchor(*line, 0),
    );
    let anchor_p95 = report("  resolve_anchor through the index", samples);
    let samples = time(
        runs.min(200),
        |index| targets[index % targets.len()] as u32,
        |line| resolve_anchor(store.rows(), LinePosition::default(), *line, 0),
    );
    report(
        "  resolve_anchor walking from row 0 (before the index)",
        samples,
    );

    println!("Against #5815's budget");
    verdict("splice, slowest window size", high);
    verdict("commit, one-row delta", one_row_p95);
    verdict("commit, far anchor move", far_p95);
    verdict("far query, lines_before", lines_before_p95);
    verdict("far query, group_of_line", group_p95);
    verdict("far query, resolve_anchor", anchor_p95);
}
