//! Prototype and benchmark for the Rust GTK editor surface (#5398).
//!
//! `decode KEYFRAME [RUNS]` times decoding the rows of a captured `gui_window_content` keyframe two ways (see `wire.rs`).
//!
//! `scroll KEYFRAME ROWS LABEL` opens a GTK window with the editor surface over a store of ROWS rows built from the keyframe's rows, runs a series of fast flings, and prints frame times as one JSON line. Choose the renderer with `GSK_RENDERER` (`gl`, `vulkan`, `cairo`) and the scale with the compositor. Set `MINGA_BENCH_BLANK=1` for a control run that draws only the background.
//!
//! Capture keyframes with `MIX_ENV=test mix run bench/gtk_editor_surface/capture_keyframe.exs OUTPUT_DIR`.

mod surface;
mod wire;

use std::cell::RefCell;
use std::rc::Rc;
use std::sync::Arc;
use std::time::Instant;

use gtk::glib;
use gtk::prelude::*;

use surface::EditorSurface;
use wire::Row;

fn main() -> glib::ExitCode {
    let args: Vec<String> = std::env::args().collect();
    match args.get(1).map(String::as_str) {
        Some("decode") if args.len() >= 3 => {
            let runs = args
                .get(3)
                .map_or(30, |runs| runs.parse().expect("RUNS is a number"));
            decode_bench(&args[2], runs);
            glib::ExitCode::SUCCESS
        }
        Some("scroll") if args.len() >= 5 => {
            let rows = args[3].parse().expect("ROWS is a number");
            scroll_bench(&args[2], rows, args[4].clone())
        }
        _ => {
            eprintln!(
                "usage: gtk-editor-surface-bench decode KEYFRAME [RUNS]\n       gtk-editor-surface-bench scroll KEYFRAME ROWS LABEL"
            );
            glib::ExitCode::FAILURE
        }
    }
}

// ── Decode ────────────────────────────────────────────────────────────────────

fn decode_bench(path: &str, runs: usize) {
    let bytes = std::fs::read(path).expect("read keyframe");
    let copied = wire::decode_copied(&bytes).expect("copied decode");
    let borrowed = wire::decode_borrowed(Arc::new(bytes.clone())).expect("borrowed decode");
    assert_eq!(copied.rows.len(), borrowed.rows.len());
    assert_eq!(copied.index, borrowed.index);
    for (owned, reference) in copied.rows.iter().zip(borrowed.rows.iter()) {
        assert_eq!(owned.text, borrowed.text(reference));
        assert!(owned.spans.iter().copied().eq(borrowed.spans(reference)));
    }
    let spans: usize = copied.rows.iter().map(|row| row.spans.len()).sum();
    drop((copied, borrowed));

    let mut copied_ms = Vec::new();
    let mut copied_drop_ms = Vec::new();
    let mut borrowed_ms = Vec::new();
    let mut borrowed_drop_ms = Vec::new();
    let mut index_ms = Vec::new();

    // Three untimed warmups, then the two decoders interleaved so neither gets a warmer cache.
    for run in 0..runs + 3 {
        let input = bytes.clone();
        let started = Instant::now();
        let store = wire::decode_copied(&input).expect("copied decode");
        let decoded = started.elapsed();
        let started = Instant::now();
        drop(store);
        let dropped = started.elapsed();
        if run >= 3 {
            copied_ms.push(decoded.as_secs_f64() * 1e3);
            copied_drop_ms.push(dropped.as_secs_f64() * 1e3);
        }

        let input = Arc::new(bytes.clone());
        let started = Instant::now();
        let store = wire::decode_borrowed(input).expect("borrowed decode");
        let decoded = started.elapsed();
        // The index alone, rebuilt from the decoded rows, to show its share of the borrowed decode.
        let started = Instant::now();
        let index: wire::RowIndex = store
            .rows
            .iter()
            .enumerate()
            .map(|(position, row)| (row.row_id, position as u32))
            .collect();
        let indexed = started.elapsed();
        assert_eq!(index.len(), store.rows.len());
        drop(index);
        let started = Instant::now();
        drop(store);
        let dropped = started.elapsed();
        if run >= 3 {
            borrowed_ms.push(decoded.as_secs_f64() * 1e3);
            borrowed_drop_ms.push(dropped.as_secs_f64() * 1e3);
            index_ms.push(indexed.as_secs_f64() * 1e3);
        }
    }

    let rows = wire::decode_copied(&bytes)
        .expect("copied decode")
        .rows
        .len();
    println!(
        "{{\"keyframe\":\"{path}\",\"bytes\":{},\"rows\":{rows},\"spans\":{spans},\"runs\":{runs},\"copied\":{},\"copied_drop\":{},\"borrowed\":{},\"borrowed_drop\":{},\"index_alone\":{}}}",
        bytes.len(),
        Stats::of(&copied_ms).json(),
        Stats::of(&copied_drop_ms).json(),
        Stats::of(&borrowed_ms).json(),
        Stats::of(&borrowed_drop_ms).json(),
        Stats::of(&index_ms).json(),
    );
}

// ── Scroll ────────────────────────────────────────────────────────────────────

/// A fast fling: the offset follows `v0 * tau * (1 - e^(-t / tau))`, the exponential decay GTK's kinetic scrolling uses.
const FLING_VELOCITY: f64 = 20_000.0;
const FLING_TAU: f64 = 0.35;
const FLING_SECONDS: f64 = 1.5;
/// The first fling warms up shaders and glyph caches and is not measured.
const FLINGS: usize = 9;

fn scroll_bench(path: &str, row_count: usize, label: String) -> glib::ExitCode {
    let bytes = std::fs::read(path).expect("read keyframe");
    let source = wire::decode_copied(&bytes).expect("decode keyframe").rows;
    let rows = repeat_rows(&source, row_count);

    let app = gtk::Application::builder()
        .application_id("io.minga.bench.EditorSurface")
        .build();
    let rows = RefCell::new(Some(rows));
    app.connect_activate(move |app| {
        let Some(rows) = rows.borrow_mut().take() else {
            return;
        };
        let surface = EditorSurface::new(rows);
        let window = gtk::ApplicationWindow::builder()
            .application(app)
            .title("Minga editor surface bench")
            .default_width(1440)
            .default_height(900)
            .decorated(false)
            .child(&surface)
            .build();
        run_flings(app.clone(), surface, label.clone());
        window.present();
    });
    app.run_with_args::<&str>(&[])
}

/// Repeats the keyframe's rows, with fresh ids, until the store has `count` rows.
fn repeat_rows(source: &imbl::Vector<Arc<Row>>, count: usize) -> imbl::Vector<Arc<Row>> {
    let mut rows = imbl::Vector::new();
    for index in 0..count {
        let original = &source[index % source.len()];
        let lap = (index / source.len()) as u64;
        if lap == 0 {
            rows.push_back(original.clone());
        } else {
            let mut row = Row::clone(original);
            row.row_id = original.row_id ^ (lap << 56);
            rows.push_back(Arc::new(row));
        }
    }
    rows
}

#[derive(Default)]
struct Recorder {
    fling: usize,
    fling_start_us: Option<i64>,
    fling_origin: f64,
    last_frame_time_us: Option<i64>,
    paint_started: Option<Instant>,
    in_fling: bool,
    intervals_ms: Vec<f64>,
    /// Per fling, including the unmeasured warmup: wall-clock start (Unix seconds), frames, and frames over 1.5 refresh intervals.
    per_fling: Vec<(f64, usize, usize)>,
    paint_ms: Vec<f64>,
    counters: Vec<i64>,
    snapshot_us: Vec<f64>,
    rows_drawn: u64,
    cache_misses: u64,
}

fn run_flings(app: gtk::Application, surface: EditorSurface, label: String) {
    let recorder = Rc::new(RefCell::new(Recorder::default()));

    surface.connect_realize({
        let recorder = recorder.clone();
        move |surface| {
            surface.measure_font();
            let clock = surface
                .frame_clock()
                .expect("realized widget has a frame clock");
            clock.connect_before_paint({
                let recorder = recorder.clone();
                move |_| recorder.borrow_mut().paint_started = Some(Instant::now())
            });
            clock.connect_after_paint({
                let recorder = recorder.clone();
                move |clock| {
                    let mut recorder = recorder.borrow_mut();
                    if let Some(started) = recorder.paint_started.take()
                        && recorder.in_fling
                    {
                        recorder
                            .paint_ms
                            .push(started.elapsed().as_secs_f64() * 1e3);
                        recorder.counters.push(clock.frame_counter());
                    }
                }
            });
        }
    });

    surface.add_tick_callback(move |surface, clock| {
        let now = clock.frame_time();
        let mut recorder = recorder.borrow_mut();
        let Some(start) = recorder.fling_start_us else {
            // Let the window settle for half a second before the first fling.
            if recorder.last_frame_time_us.is_none() {
                recorder.last_frame_time_us = Some(now);
            }
            if now - recorder.last_frame_time_us.unwrap_or(now) > 500_000
                && surface.line_height() > 0.0
            {
                start_fling(&mut recorder, surface, now);
            }
            surface.queue_draw();
            return glib::ControlFlow::Continue;
        };

        let measured = recorder.fling > 0;
        if let Some(last) = recorder.last_frame_time_us {
            let interval = (now - last) as f64 / 1e3;
            let refresh = clock.refresh_info(now).0 as f64 / 1e3;
            if let Some(fling) = recorder.per_fling.last_mut() {
                fling.1 += 1;
                fling.2 += usize::from(interval > refresh * 1.5);
            }
            if measured {
                recorder.intervals_ms.push(interval);
            }
        }
        recorder.in_fling = measured;
        recorder.last_frame_time_us = Some(now);

        let t = (now - start) as f64 / 1e6;
        let offset =
            recorder.fling_origin + FLING_VELOCITY * FLING_TAU * (1.0 - (-t / FLING_TAU).exp());
        surface.set_offset(offset);
        let samples = surface.take_samples();
        if measured {
            for sample in samples {
                recorder.snapshot_us.push(sample.micros);
                recorder.rows_drawn += sample.rows_drawn as u64;
                recorder.cache_misses += sample.cache_misses as u64;
            }
        }

        if t >= FLING_SECONDS {
            recorder.fling += 1;
            if recorder.fling == FLINGS {
                report(surface, clock, &recorder, &label);
                app.quit();
                return glib::ControlFlow::Break;
            }
            start_fling(&mut recorder, surface, now);
        }
        glib::ControlFlow::Continue
    });
}

/// Starts the next fling from a part of the store no earlier fling reached, so its rows are not cached yet.
fn start_fling(recorder: &mut Recorder, surface: &EditorSurface, now: i64) {
    let stride = surface.row_count() as f64 / FLINGS as f64;
    recorder.fling_origin = (recorder.fling as f64 * stride) * surface.line_height();
    recorder.fling_start_us = Some(now);
    let wall = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0.0, |since| since.as_secs_f64());
    recorder.per_fling.push((wall, 0, 0));
    surface.set_offset(recorder.fling_origin);
}

fn report(surface: &EditorSurface, clock: &gtk::gdk::FrameClock, recorder: &Recorder, label: &str) {
    let native = surface.native().expect("surface is in a window");
    let renderer = native.renderer().map_or("none".to_owned(), |renderer| {
        renderer.type_().name().to_owned()
    });
    let scale = native.surface().map_or(0.0, |surface| surface.scale());
    // Presentation intervals from the compositor's feedback, where GDK still holds the timings.
    let mut presented = Vec::new();
    let mut previous: Option<i64> = None;
    for counter in &recorder.counters {
        match clock
            .timings(*counter)
            .filter(|timings| timings.is_complete())
            .map(|timings| timings.presentation_time())
        {
            Some(time) if time > 0 => {
                if let Some(previous) = previous {
                    presented.push((time - previous) as f64 / 1e3);
                }
                previous = Some(time);
            }
            _ => previous = None,
        }
    }
    let refresh_ms = clock.refresh_info(clock.frame_time()).0 as f64 / 1e3;
    // A frame that took more than one and a half refresh intervals missed at least one vblank.
    let missed = recorder
        .intervals_ms
        .iter()
        .filter(|interval| **interval > refresh_ms * 1.5)
        .count();
    println!(
        "{{\"label\":\"{label}\",\"renderer\":\"{renderer}\",\"scale\":{scale},\"rows\":{},\"size\":[{},{}],\"line_height\":{},\"refresh_interval_ms\":{refresh_ms},\"frames\":{},\"missed_frames\":{missed},\"frame_interval\":{},\"paint\":{},\"snapshot\":{},\"presented\":{},\"rows_drawn\":{},\"cache_misses\":{},\"per_fling\":{}}}",
        surface.row_count(),
        surface.width(),
        surface.height(),
        surface.line_height(),
        recorder.intervals_ms.len(),
        Stats::of(&recorder.intervals_ms).json(),
        Stats::of(&recorder.paint_ms).json(),
        Stats::of(
            &recorder
                .snapshot_us
                .iter()
                .map(|us| us / 1e3)
                .collect::<Vec<_>>()
        )
        .json(),
        Stats::of(&presented).json(),
        recorder.rows_drawn,
        recorder.cache_misses,
        per_fling_json(&recorder.per_fling),
    );
}

fn per_fling_json(flings: &[(f64, usize, usize)]) -> String {
    let entries: Vec<String> = flings
        .iter()
        .map(|(start, frames, missed)| format!("[{start:.3},{frames},{missed}]"))
        .collect();
    format!("[{}]", entries.join(","))
}

// ── Statistics ────────────────────────────────────────────────────────────────

struct Stats {
    count: usize,
    min: f64,
    p50: f64,
    p95: f64,
    p99: f64,
    max: f64,
}

impl Stats {
    fn of(values: &[f64]) -> Self {
        let mut sorted = values.to_vec();
        sorted.sort_by(f64::total_cmp);
        // Nearest-rank percentile.
        let rank = |p: f64| {
            sorted
                .get(((p * sorted.len() as f64).ceil() as usize).saturating_sub(1))
                .copied()
                .unwrap_or(0.0)
        };
        Self {
            count: sorted.len(),
            min: sorted.first().copied().unwrap_or(0.0),
            p50: rank(0.50),
            p95: rank(0.95),
            p99: rank(0.99),
            max: sorted.last().copied().unwrap_or(0.0),
        }
    }

    fn json(&self) -> String {
        format!(
            "{{\"n\":{},\"min\":{:.4},\"p50\":{:.4},\"p95\":{:.4},\"p99\":{:.4},\"max\":{:.4}}}",
            self.count, self.min, self.p50, self.p95, self.p99, self.max
        )
    }
}
