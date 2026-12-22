//! Single-pane, opt-in Release probe for bench/gtk_response.py. All timestamps are GLib
//! monotonic seconds. Neither snapshot nor after-paint is presentation feedback.

use std::cell::RefCell;
use std::path::PathBuf;
use std::rc::{Rc, Weak};
use std::time::Duration;

use gtk::prelude::*;
use gtk::{gdk, glib};
use gtk4 as gtk;
use serde_json::{Value, json};

use crate::editor::{EditorSource, EditorView, PointerEvent};
use crate::shell::intents::IntentSink;
use crate::surface::editor::EditorSurface;

#[derive(Default)]
struct Trace {
    events: Vec<Value>,
    frame: (u32, u32),
    installed: Option<(Weak<dyn EditorSource>, (u32, u32))>,
    timings: Vec<gdk::FrameTimings>,
}

thread_local! {
    static TRACE: RefCell<Option<Trace>> = const { RefCell::new(None) };
}

// The feature-enabled binary can also be launched as an ordinary editor. Build
// events only inside this callback, not before checking for a running replay.
fn with_trace(f: impl FnOnce(&mut Trace)) {
    TRACE.with_borrow_mut(|slot| {
        if let Some(trace) = slot {
            f(trace);
        }
    });
}

fn now() -> f64 {
    glib::monotonic_time() as f64 / 1e6
}

// Used only by the replay and its frame-clock callbacks.
fn record(event: Value) {
    with_trace(|trace| trace.events.push(event));
}

pub fn commit(generation: u32, frame: u32, input: u32, drawer: bool) {
    with_trace(|trace| {
        let t = now();
        trace.frame = (generation, frame);
        trace.events.push(
            json!({"kind":"apply", "t":t, "generation":generation, "frame":frame, "input":input, "drawer":drawer}),
        );
    });
}

fn state(source: &dyn EditorSource) -> Value {
    json!({
        "cursor":source.caret().map(|c| (c.row, c.col)),
        "beam":source.caret().is_some_and(|c| c.shape == minga_wire::hand::set_cursor_shape::CursorShape::Beam),
        "selection":source.selection().map(|s| (format!("{:?}", s.kind), s.start_row, s.start_col, s.end_row, s.end_col)),
        "top":source.top_row(),
        "inserted":source.row(0).is_some_and(|r| r.text.starts_with("x000 one two")),
    })
}

pub(crate) fn source(source: &Rc<dyn EditorSource>) {
    with_trace(|trace| {
        let t = now();
        trace.installed = Some((Rc::downgrade(source), trace.frame));
        trace.events.push(
            json!({"kind":"source", "t":t, "id":trace.frame, "state":state(source.as_ref())}),
        );
    });
}

pub(crate) fn queued(reason: &str) {
    with_trace(|trace| {
        trace
            .events
            .push(json!({"kind":"queue", "t":now(), "reason":reason}))
    });
}

pub(crate) fn snapshot(view: &EditorView, source: &Rc<dyn EditorSource>, offset: f64, pitch: f64) {
    with_trace(|trace| {
        let t = now();
        if let Some((installed, id)) = &trace.installed
            && installed.ptr_eq(&Rc::downgrade(source))
        {
            let clock = view.frame_clock().unwrap().frame_counter();
            trace.events.push(
                json!({"kind":"snapshot", "t":t, "id":id, "clock":clock, "offset":offset / pitch, "state":state(source.as_ref())}),
            );
        }
    });
}

async fn pause(ms: u64) {
    glib::timeout_future(Duration::from_millis(ms)).await;
}

/// Replay only through this window's key controller and editor pointer callback. No
/// synthetic seat, global event injection, or dependence on the desktop keymap.
pub fn start(
    window: gtk::ApplicationWindow,
    editor: Rc<EditorSurface>,
    sink: IntentSink,
    keys: gtk::EventControllerKey,
    drawer: gtk::Widget,
) {
    let Some(path) = std::env::var_os("MINGA_RESPONSE_OUTPUT") else {
        return;
    };
    let out = PathBuf::from(path);
    TRACE.set(Some(Trace::default()));
    glib::spawn_future_local(async move {
        let plan: Vec<Value> =
            serde_json::from_slice(&std::fs::read(out.join("plan.json")).unwrap()).unwrap();
        let target: [i32; 2] =
            serde_json::from_str(&std::env::var("MINGA_RESPONSE_VIEWPORT").unwrap()).unwrap();
        let validation = std::env::var("MINGA_RESPONSE_PIXELS").as_deref() == Ok("1");
        let content = window.child().unwrap();
        let validation_view = validation.then(|| gtk::WidgetPaintable::new(Some(&content)));
        // Resize the actual client area. Never override what GTK reports to the BEAM.
        for _ in 0..50 {
            pause(100).await;
            let Some(source) = editor.active_source() else {
                continue;
            };
            let Some(g) = source.window().geometry() else {
                continue;
            };
            let Some(grid) = editor.grid() else { continue };
            // A wrapped reflow can take several turns. Never apply a delta calculated
            // from the previous allocation to the already resized window.
            if (grid.cols, grid.rows) != (g.total_rect.width, g.total_rect.height) {
                continue;
            }
            let rect = &g.text_rect;
            let dw = target[1] - i32::from(rect.width);
            let dh = target[0] - i32::from(rect.height);
            if dw == 0 && dh == 0 {
                break;
            }
            let m = editor.cell_metrics();
            window.set_default_size(
                window.width() + (f64::from(dw) * m.cell_w).round() as i32,
                window.height() + (f64::from(dh) * m.pitch).round() as i32,
            );
        }
        pause(1000).await;
        let view = editor.active_view().expect("no editor");
        let clock = view.frame_clock().unwrap();
        clock.connect_update(|c| {
            record(json!({"kind":"update", "t":now(), "clock":c.frame_counter()}))
        });
        clock.connect_after_paint(move |c| {
            record(json!({"kind":"paint", "t":now(), "clock":c.frame_counter(), "drawer":drawer.is_mapped()}));
            if let Some(timing) = c.current_timings() {
                with_trace(|trace| trace.timings.push(timing));
            }
        });
        window.connect_is_active_notify(|w| {
            if !w.is_active() {
                w.application().unwrap().quit();
            }
        });
        let m = editor.cell_metrics();
        let surface = window.surface().unwrap();
        let monitor = surface.display().monitor_at_surface(&surface).unwrap();
        let font = editor.font();
        let source = editor.active_source().unwrap();
        let g = source.window().geometry().unwrap();
        let text_x = f64::from(source.gutter_layout().cells()) * m.cell_w
            + crate::editor::GUTTER_LEFT_MARGIN
            + crate::editor::GUTTER_RIGHT_GAP;
        let origin = view
            .compute_point(&content, &gtk::graphene::Point::new(text_x as f32, 0.0))
            .unwrap();
        let info = json!({
            "origin":[origin.x(), origin.y()], "validation":validation,
            "rows":g.text_rect.height, "cols":g.text_rect.width, "totalLines":g.viewport_total_lines,
            "visualRows":g.viewport_total_visual_rows, "scale":window.scale_factor(),
            "foreground":window.is_active(), "refresh_mHz":monitor.refresh_rate(),
            "cell":[m.cell_w, m.pitch], "font":font.family, "fontSize":font.size_px,
            "renderer":window.renderer().unwrap().type_().name(), "backend":surface.type_().name(),
            "width":window.width(), "height":window.height(),
        });
        std::fs::write(out.join("window.json"), info.to_string()).unwrap();
        let mut checks = Vec::new();
        pause(300).await;
        let capture = |paintable: &gtk::WidgetPaintable| {
            let snapshot = gtk::Snapshot::new();
            paintable.snapshot(
                &snapshot,
                f64::from(paintable.intrinsic_width()),
                f64::from(paintable.intrinsic_height()),
            );
            snapshot.to_node().expect("no GSK content")
        };
        if let Some(visual) = &validation_view {
            checks.push((out.join("initial.png"), capture(visual)));
        }
        for (index, action) in plan.iter().enumerate() {
            let source = editor.active_source().unwrap();
            let rect = &source.window().geometry().unwrap().text_rect;
            if !window.is_active()
                || !view.has_focus()
                || [i32::from(rect.height), i32::from(rect.width)] != target
            {
                std::fs::write(
                    out.join("error.txt"),
                    format!(
                        "Lost focus or viewport at action {index}: {} rows, {} cols",
                        rect.height, rect.width
                    ),
                )
                .unwrap();
                window.application().unwrap().quit();
                return;
            }
            // Observe the next normal frame rather than forcing an extra redraw.
            let verify_drawer =
                !validation && matches!(action["case"].as_str(), Some("open" | "dismiss"));
            let paintable = verify_drawer.then(|| gtk::WidgetPaintable::new(Some(&content)));
            let mut step = 0;
            let mut send = |key: Option<gdk::Key>, pointer: Option<PointerEvent>| {
                record(json!({"kind":"input", "action":index, "step":step, "t":now()}));
                if let Some(key) = key {
                    let mods = if key == gdk::Key::V {
                        gdk::ModifierType::SHIFT_MASK
                    } else {
                        gdk::ModifierType::empty()
                    };
                    let prior = sink.last_key_seq();
                    keys.emit_by_name::<bool>("key-pressed", &[&key, &0u32, &mods]);
                    let input = sink.last_key_seq();
                    assert_ne!(prior, input);
                    record(json!({"kind":"key", "input":input, "t":now()}));
                } else {
                    view.replay_pointer(&pointer.unwrap());
                }
                record(json!({"kind":"dispatched", "t":now()}));
                step += 1;
            };
            match action["action"].as_str().unwrap() {
                "key" => {
                    let text = action["keys"]
                        .as_str()
                        .unwrap()
                        .replace("<Esc>", "\x1b")
                        .replace("<Space>", " ");
                    for ch in text.chars() {
                        let key = match ch {
                            '\x1b' => gdk::Key::Escape,
                            ' ' => gdk::Key::space,
                            _ => gdk::Key::from_name(ch.to_string()).unwrap(),
                        };
                        send(Some(key), None);
                        for _ in 0..action["repeat"].as_u64().unwrap_or(0) {
                            pause(24).await;
                            send(Some(key), None);
                        }
                    }
                }
                "drag" => {
                    let n = action["steps"].as_u64().unwrap();
                    let start = action["from"]["col"].as_f64().unwrap();
                    let distance = action["to"]["col"].as_f64().unwrap() - start;
                    let y = (action["from"]["row"].as_f64().unwrap() + 0.5) * m.pitch;
                    for i in 0..=n + 1 {
                        if i > 0 {
                            pause(action["intervalMs"].as_u64().unwrap()).await;
                        }
                        let x = text_x
                            + (start + distance * i.min(n) as f64 / n as f64 + 0.2) * m.cell_w;
                        let cell = view.cell_at(x, y);
                        let modifiers = gdk::ModifierType::empty();
                        let button = gdk::BUTTON_PRIMARY;
                        let pointer = if i == 0 {
                            PointerEvent::Press {
                                cell,
                                button,
                                n_press: 1,
                                modifiers,
                            }
                        } else if i > n {
                            PointerEvent::Release {
                                cell,
                                button,
                                modifiers,
                            }
                        } else {
                            PointerEvent::Drag {
                                cell,
                                modifiers,
                                edge: (0, 0),
                            }
                        };
                        send(None, Some(pointer));
                    }
                }
                "scroll" => {
                    let lines = action["lines"].as_u64().unwrap();
                    let mut total = 0.0;
                    for i in 0..=lines + 1 {
                        if i > 0 {
                            pause(action["intervalMs"].as_u64().unwrap()).await;
                        }
                        // DriverEvents.rowSteps: cross each row boundary in whole logical points.
                        let next = if i == 0 {
                            0.0
                        } else {
                            (i.min(lines) as f64 * m.pitch + 0.5).ceil()
                        };
                        send(
                            None,
                            Some(PointerEvent::Scroll {
                                dx: 0.0,
                                dy: next - total,
                                unit: gdk::ScrollUnit::Surface,
                                pitch: m.pitch,
                                cell_w: m.cell_w,
                            }),
                        );
                        total = next;
                    }
                }
                other => panic!("unsupported action {other}"),
            }
            pause(action["pause"].as_u64().unwrap()).await;
            // Keep the last render node of the pause as a correctness check, never as a timestamp.
            if let Some(paintable) = paintable {
                let name = format!("{}-{}.png", action["case"].as_str().unwrap(), action["run"]);
                checks.push((out.join(name), capture(&paintable)));
            } else if let Some(visual) = &validation_view
                && action["case"] != "reset"
            {
                checks.push((out.join(format!("{index}.png")), capture(visual)));
            }
        }
        // Keep readback and PNG encoding out of the measured event stream.
        for (path, node) in checks {
            window
                .renderer()
                .unwrap()
                .render_texture(node, None)
                .save_to_png(path)
                .unwrap();
        }
        let mut trace = TRACE.take().unwrap();
        for timing in trace.timings {
            trace.events.push(json!({"kind":"timing", "clock":timing.frame_counter(), "complete":timing.is_complete(),
                "refresh_us":timing.refresh_interval(), "presentation_us":timing.presentation_time()}));
        }
        std::fs::write(
            out.join("events.json"),
            serde_json::to_vec(&trace.events).unwrap(),
        )
        .unwrap();
        window.application().unwrap().quit();
    });
}

#[test]
fn ordinary_launch_does_not_keep_a_trace_or_retain_editor_sources() {
    let idle: Rc<dyn EditorSource> = Rc::new(crate::editor::source::EmptySource);
    commit(1, 1, 0, false);
    source(&idle);
    queued("source");
    assert_eq!(Rc::weak_count(&idle), 0);
    assert!(TRACE.take().is_none());
}
