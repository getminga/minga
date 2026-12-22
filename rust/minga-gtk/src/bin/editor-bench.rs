//! Measures the editor widget's frames on a real desktop with GDK's frame clock: scrolling and typing in a 100,000-row file, and a light load of one keystroke every 250 ms.
//!
//! It is for a person at a desktop with a GPU, never for CI: it refuses GTK's software renderer, because a frame time measured there says nothing about the app. Run it as
//!
//!   cargo run --release -p minga-gtk --bin editor-bench -- --scenario scroll|type|light [--seconds N]
//!
//! and, for scale 2 on a scale-1 monitor, under X11 with `GDK_BACKEND=x11 GDK_SCALE=2`. It prints the renderer, the scale, and the median and 99th percentile of the presented frame interval and of the time the frame clock spent laying out and painting each frame.
//!
//! The source here is a bench-local `EditorSource` over rows held in memory, so a frame costs what the widget costs and not what decoding a 100,000-row packet would.

use std::{
    cell::{Cell, RefCell},
    collections::HashMap,
    process::ExitCode,
    rc::Rc,
};

use gtk::{gdk, glib, prelude::*};
use gtk4 as gtk;
use minga_gtk::editor::{
    EditorSource, EditorView, scenes,
    source::{Caret, GutterCell, GutterLayout, LineNumberStyle, Row, SpanStyle},
    theme::rgb24,
};
use minga_gtk::style::Rgb;
use minga_wire::hand::set_cursor_shape::CursorShape;

const ROWS: usize = 100_000;
const WIDTH: i32 = 1200;
const HEIGHT: i32 = 800;
/// How fast the scroll scenario moves: a steady fling.
const SCROLL_ROWS_PER_SECOND: f64 = 120.0;
/// The light load: one keystroke every 250 ms, idle between.
const LIGHT_KEY_INTERVAL_MS: u64 = 250;

#[derive(Clone)]
struct BenchRow {
    id: u64,
    hash: u32,
    text: String,
    spans: Vec<SpanStyle>,
}

impl BenchRow {
    fn from_spec(spec: &minga_gtk::editor::wire_source::RowSpec) -> BenchRow {
        BenchRow {
            id: spec.row_id,
            hash: spec.content_hash,
            text: spec.text.clone(),
            spans: spec
                .spans
                .iter()
                .map(|&(start_col, end_col, fg, bg, attrs)| SpanStyle {
                    start_col,
                    end_col,
                    fg: (fg != 0).then(|| rgb24(fg)),
                    bg: (bg != 0).then(|| rgb24(bg)),
                    attrs,
                    font_weight: 0,
                    font_id: 0,
                })
                .collect(),
        }
    }
}

#[derive(Clone)]
struct BenchSource {
    rows: Rc<Vec<BenchRow>>,
    edits: Rc<HashMap<usize, BenchRow>>,
    top: usize,
    caret: (usize, u16),
}

impl BenchSource {
    fn row_at(&self, index: usize) -> Option<&BenchRow> {
        self.edits.get(&index).or_else(|| self.rows.get(index))
    }
}

impl EditorSource for BenchSource {
    fn row_count(&self) -> usize {
        self.rows.len()
    }

    fn row(&self, index: usize) -> Option<Row<'_>> {
        let row = self.row_at(index)?;
        Some(Row {
            row_id: row.id,
            content_hash: row.hash,
            row_type: 0,
            text: row.text.as_str().into(),
            spans: row.spans.clone(),
            inline_objects: Vec::new(),
        })
    }

    fn row_identity(&self, index: usize) -> Option<(u64, u32)> {
        self.row_at(index).map(|r| (r.id, r.hash))
    }

    fn top_row(&self) -> usize {
        self.top
    }

    fn caret(&self) -> Option<Caret> {
        Some(Caret {
            row: self.caret.0,
            col: self.caret.1,
            shape: CursorShape::Beam,
        })
    }

    fn cursorline(&self) -> Option<(usize, Rgb)> {
        Some((self.caret.0, rgb24(scenes::frappe::CURSORLINE)))
    }

    fn gutter_layout(&self) -> GutterLayout {
        GutterLayout {
            line_number_width: 7,
            sign_col_width: 2,
        }
    }

    fn gutter(&self, index: usize) -> GutterCell {
        GutterCell::numbered(index as u32, self.caret.0 as u32, LineNumberStyle::Absolute)
    }
}

#[derive(Clone, Copy, PartialEq)]
enum Scenario {
    Scroll,
    Type,
    Light,
}

/// Words in GTK's GL or Vulkan device report that name a software rasterizer.
const SOFTWARE_DEVICES: [&str; 5] = [
    "llvmpipe",
    "lavapipe",
    "softpipe",
    "swrast",
    "software rasterizer",
];

/// Refuses settings that force software rendering before GTK starts.
fn refuse_software_environment() -> Result<(), String> {
    let set = |name: &str| {
        std::env::var(name)
            .ok()
            .filter(|v| !v.is_empty() && v != "0")
    };
    if let Some(v) = set("LIBGL_ALWAYS_SOFTWARE") {
        return Err(format!("LIBGL_ALWAYS_SOFTWARE={v} forces software GL"));
    }
    if let Some(v) =
        set("GALLIUM_DRIVER").filter(|v| SOFTWARE_DEVICES.iter().any(|d| v.contains(d)))
    {
        return Err(format!("GALLIUM_DRIVER={v} is a software driver"));
    }
    if let Some(v) = set("GSK_RENDERER").filter(|v| v.contains("cairo")) {
        return Err(format!("GSK_RENDERER={v} is the software renderer"));
    }
    Ok(())
}

/// Runs the measurement in a child with GDK's GL and Vulkan reports turned on, so the parent can read which device GTK used and refuse a software one. The child's output passes through; the device lines are printed once.
fn supervise() -> Result<(), String> {
    let exe = std::env::current_exe().map_err(|e| e.to_string())?;
    let debug = match std::env::var("GDK_DEBUG") {
        Ok(v) if !v.is_empty() => format!("{v},opengl,vulkan"),
        _ => "opengl,vulkan".into(),
    };
    let output = std::process::Command::new(exe)
        .args(std::env::args().skip(1))
        .env("MINGA_BENCH_CHILD", "1")
        .env("GDK_DEBUG", debug)
        .stdin(std::process::Stdio::null())
        .output()
        .map_err(|e| e.to_string())?;
    let stderr = String::from_utf8_lossy(&output.stderr);
    let stdout = String::from_utf8_lossy(&output.stdout);
    // GDK prints some device reports to stdout and some to stderr, so both are read.
    let report = |l: &&str| {
        let l = l.to_lowercase();
        !l.contains("extension available")
            && !l.contains("vk_")
            && (l.contains("vendor")
                || l.contains("device")
                || l.contains("renderer")
                || l.contains("gl_"))
    };
    for line in stderr.lines().chain(stdout.lines()).filter(report) {
        println!("gdk: {}", line.trim());
    }
    if let Some(line) = stderr.lines().chain(stdout.lines()).find(|l| {
        SOFTWARE_DEVICES
            .iter()
            .any(|d| l.to_lowercase().contains(d))
    }) {
        return Err(format!(
            "GTK used a software device ({}); these numbers would say nothing about the app",
            line.trim()
        ));
    }
    for line in stdout
        .lines()
        .filter(|l| l.starts_with("renderer=") || l.starts_with("built ") || l.contains(": n="))
    {
        println!("{line}");
    }
    if !output.status.success() {
        let tail: Vec<&str> = stderr.lines().rev().take(5).collect();
        return Err(format!(
            "the measurement failed: {}",
            tail.into_iter().rev().collect::<Vec<_>>().join(" | ")
        ));
    }
    Ok(())
}

fn main() -> ExitCode {
    let result = refuse_software_environment().and_then(|()| {
        if std::env::var_os("MINGA_BENCH_CHILD").is_some() {
            run()
        } else {
            supervise()
        }
    });
    match result {
        Ok(()) => ExitCode::SUCCESS,
        Err(message) => {
            eprintln!("editor-bench: {message}");
            ExitCode::FAILURE
        }
    }
}

fn percentile(sorted: &[f64], p: f64) -> f64 {
    if sorted.is_empty() {
        return f64::NAN;
    }
    let rank = ((p / 100.0) * (sorted.len() - 1) as f64).round() as usize;
    sorted[rank.min(sorted.len() - 1)]
}

fn summary(name: &str, mut values: Vec<f64>) -> Result<(), String> {
    if values.is_empty() {
        return Err(format!(
            "{name}: no frames were presented with a presentation time, so there is nothing to report"
        ));
    }
    values.sort_by(f64::total_cmp);
    println!(
        "{name}: n={} median={:.2} ms p99={:.2} ms max={:.2} ms",
        values.len(),
        percentile(&values, 50.0),
        percentile(&values, 99.0),
        values.last().copied().unwrap_or(f64::NAN)
    );
    Ok(())
}

fn run() -> Result<(), String> {
    let mut scenario = Scenario::Scroll;
    let mut seconds = 10.0;
    let mut it = std::env::args().skip(1);
    while let Some(arg) = it.next() {
        match arg.as_str() {
            "--scenario" => {
                scenario = match it.next().as_deref() {
                    Some("scroll") => Scenario::Scroll,
                    Some("type") => Scenario::Type,
                    Some("light") => Scenario::Light,
                    other => return Err(format!("no scenario {other:?}")),
                }
            }
            "--seconds" => {
                seconds = it
                    .next()
                    .and_then(|s| s.parse().ok())
                    .ok_or("--seconds needs a number")?
            }
            other => return Err(format!("unknown argument {other}")),
        }
    }
    gtk::init().map_err(|e| format!("no display ({e})"))?;

    let rows: Vec<BenchRow> = scenes::large_file(ROWS)
        .iter()
        .map(BenchRow::from_spec)
        .collect();
    let source = Rc::new(RefCell::new(BenchSource {
        rows: Rc::new(rows),
        edits: Rc::new(HashMap::new()),
        top: 0,
        caret: (10, 4),
    }));

    let view = EditorView::new();
    let window = gtk::Window::new();
    window.set_title(Some("Minga editor bench"));
    window.set_default_size(WIDTH, HEIGHT);
    window.set_child(Some(&view));
    view.set_source(Rc::new(source.borrow().clone()));
    window.present();
    view.grab_focus();

    let main_loop = glib::MainLoop::new(None, false);
    let intervals = Rc::new(RefCell::new(Vec::<f64>::new()));
    let work = Rc::new(RefCell::new(Vec::<f64>::new()));
    let latencies = Rc::new(RefCell::new(Vec::<f64>::new()));
    let started = Rc::new(Cell::new(None::<i64>));
    let last_presented = Rc::new(Cell::new(None::<i64>));
    let paint_start = Rc::new(Cell::new(0i64));
    let pending_key = Rc::new(Cell::new(None::<i64>));
    let used_frame_time = Rc::new(Cell::new(false));

    // Wait for the first frame, then report the renderer and start.
    let realized = Rc::new(Cell::new(false));
    {
        let realized = Rc::clone(&realized);
        let main_loop = main_loop.clone();
        view.add_tick_callback(move |_, _| {
            realized.set(true);
            main_loop.quit();
            glib::ControlFlow::Break
        });
    }
    main_loop.run();
    let renderer = view
        .native()
        .and_then(|n| n.renderer())
        .ok_or("no renderer")?;
    let renderer_name = renderer.type_().name().to_string();
    if renderer_name.contains("Cairo") {
        return Err(format!(
            "the renderer is {renderer_name}; frame times on the software renderer say nothing about the app"
        ));
    }
    let clock = view.frame_clock().ok_or("no frame clock")?;
    println!(
        "renderer={renderer_name} scale={} display={} size={}x{} rows={ROWS}",
        view.scale_factor(),
        gdk::Display::default().map_or_else(String::new, |d| d.type_().name().to_string()),
        view.width(),
        view.height()
    );

    {
        let paint_start = Rc::clone(&paint_start);
        clock.connect_before_paint(move |_| paint_start.set(glib::monotonic_time()));
    }
    {
        let work = Rc::clone(&work);
        let paint_start = Rc::clone(&paint_start);
        let intervals = Rc::clone(&intervals);
        let latencies = Rc::clone(&latencies);
        let last_presented = Rc::clone(&last_presented);
        let pending_key = Rc::clone(&pending_key);
        let started = Rc::clone(&started);
        let used_frame_time = Rc::clone(&used_frame_time);
        clock.connect_after_paint(move |clock| {
            if started.get().is_none() {
                return;
            }
            let painted = glib::monotonic_time();
            work.borrow_mut()
                .push((painted - paint_start.get()) as f64 / 1000.0);
            // Light load: from the keystroke to the end of the paint that shows it, which is when GTK hands the frame to the compositor.
            if let Some(key) = pending_key.get() {
                latencies.borrow_mut().push((painted - key) as f64 / 1000.0);
                pending_key.set(None);
            }
            // Timings complete a frame or two later; read the newest complete one. The interval is between presentation times when the compositor reports them, and otherwise between frame clock frame times, which the compositor's frame callbacks pace, so a dropped frame shows either way.
            let counter = clock.frame_counter();
            let mut back = 1;
            while back < 4 && counter >= back {
                if let Some(t) = clock.timings(counter - back)
                    && t.is_complete()
                {
                    let presented = t.presentation_time();
                    let stamp = if presented > 0 {
                        presented
                    } else {
                        used_frame_time.set(true);
                        t.frame_time()
                    };
                    if last_presented.get().is_none_or(|p| stamp > p) {
                        if let Some(p) = last_presented.get() {
                            intervals.borrow_mut().push((stamp - p) as f64 / 1000.0);
                        }
                        last_presented.set(Some(stamp));
                    }
                    break;
                }
                back += 1;
            }
        });
    }

    started.set(Some(glib::monotonic_time()));
    let deadline = glib::monotonic_time() + (seconds * 1e6) as i64;
    // A frame clock that stops ticking must not hang the run: stop a second after the deadline whatever happened, and report what was measured.
    {
        let main_loop = main_loop.clone();
        glib::timeout_add_local_once(
            std::time::Duration::from_secs_f64(seconds + 1.0),
            move || {
                eprintln!("editor-bench: the deadline passed without the scenario ending it");
                main_loop.quit();
            },
        );
    }
    let type_row = |s: &mut BenchSource| {
        let (row, col) = s.caret;
        let mut edits = (*s.edits).clone();
        let base = s.row_at(row).cloned().ok_or("no row")?;
        let mut typed = base.clone();
        let at = typed
            .text
            .char_indices()
            .nth(col as usize)
            .map_or(typed.text.len(), |(b, _)| b);
        typed.text.insert(at, 'x');
        if let Some(last) = typed.spans.last_mut() {
            last.end_col += 1;
        }
        typed.hash = typed.hash.wrapping_mul(31).wrapping_add(col as u32 + 1);
        edits.insert(row, typed);
        s.edits = Rc::new(edits);
        s.caret.1 = col + 1;
        Ok::<(), &str>(())
    };

    match scenario {
        Scenario::Scroll | Scenario::Type => {
            let source = Rc::clone(&source);
            let main_loop = main_loop.clone();
            let last = Cell::new(None::<i64>);
            view.add_tick_callback(move |view, clock| {
                let now = clock.frame_time();
                if now >= deadline {
                    main_loop.quit();
                    return glib::ControlFlow::Break;
                }
                let pitch = view.cell_metrics().map_or(16.0, |m| m.pitch);
                let mut s = source.borrow_mut();
                match scenario {
                    Scenario::Scroll => {
                        let dt = last.get().map_or(0.0, |l| (now - l) as f64 / 1e6);
                        let mut offset = view.local_offset() + dt * SCROLL_ROWS_PER_SECOND * pitch;
                        // The BEAM catches up every whole row: commit a new top and keep the remainder as the local offset.
                        if offset >= pitch {
                            let whole = (offset / pitch).floor();
                            s.top = (s.top + whole as usize) % (ROWS - 100);
                            s.caret.0 = s.top + 10;
                            offset -= whole * pitch;
                            view.set_source(Rc::new(s.clone()));
                        }
                        view.set_local_offset(offset);
                    }
                    _ => {
                        let _ = type_row(&mut s);
                        if s.caret.1 > 70 {
                            s.caret = (s.caret.0 + 1, 4);
                        }
                        view.set_source(Rc::new(s.clone()));
                    }
                }
                last.set(Some(now));
                glib::ControlFlow::Continue
            });
        }
        Scenario::Light => {
            let source = Rc::clone(&source);
            let main_loop = main_loop.clone();
            let view = view.clone();
            let pending_key = Rc::clone(&pending_key);
            glib::timeout_add_local(
                std::time::Duration::from_millis(LIGHT_KEY_INTERVAL_MS),
                move || {
                    if glib::monotonic_time() >= deadline {
                        main_loop.quit();
                        return glib::ControlFlow::Break;
                    }
                    let mut s = source.borrow_mut();
                    let _ = type_row(&mut s);
                    pending_key.set(Some(glib::monotonic_time()));
                    view.set_source(Rc::new(s.clone()));
                    view.restart_blink();
                    glib::ControlFlow::Continue
                },
            );
        }
    }
    main_loop.run();

    let (nodes, shapes) = view.build_counts();
    println!("built {nodes} row nodes and shaped {shapes} rows");
    match scenario {
        Scenario::Light => summary("keystroke to frame submitted", latencies.take())?,
        _ => summary(
            if used_frame_time.get() {
                "frame interval (frame clock frame_time; no presentation times)"
            } else {
                "frame interval (presentation_time)"
            },
            intervals.take(),
        )?,
    }
    summary("frame clock work, before_paint to after_paint", work.take())?;
    window.destroy();
    Ok(())
}
