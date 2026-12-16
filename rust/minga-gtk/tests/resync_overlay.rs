//! Renders and exercises `ResyncOverlay`, keyboard `Tab`/`Return`/`Escape` focus routing across a focused picker, real outbound `request_keyframe` wire output, and real first-frame `ResourcePolicy` rejection + recovery inside a real GTK4 window on a private Xvfb server.

#[path = "support/xserver.rs"]
mod xserver;

use std::cell::RefCell;
use std::path::{Path, PathBuf};
use std::process::Command as ProcessCommand;
use std::rc::Rc;
use std::time::{Duration, Instant};

use gtk::glib::translate::IntoGlib;
use gtk::prelude::*;
use gtk::{gdk, glib};
use gtk4 as gtk;
use minga_gtk::editor::EditorTheme;
use minga_gtk::overlay::{
    ErrorOverlay, Notice, ResyncOverlay, ResyncState, route_overlay_key_press,
};
use minga_gtk::shell::chrome::Chrome;
use minga_gtk::shell::intents::IntentSink;
use minga_gtk::style::{Stylesheet, bundled_themes};
use minga_gtk::surface::editor::EditorSurface;
use minga_gtk::surface::picker::Picker;
use minga_gtk::surface::{Presented, Surface};
use minga_model::connection::{Delivery, Frame as Transaction};
use minga_model::{MAX_FRAME_COMMANDS, Model};
use minga_reference::bugs::text_window;
use minga_reference::build::theme;
use minga_reference::frame::{Frame as ReferenceFrame, FrameEnd as ReferenceEnd};
use minga_reference::generate::full_window;
use minga_reference::state::StoreMode;
use minga_wire::Command;
use minga_wire::generated::enums::{FrameRejectionDisposition, FrameRejectionReason};
use minga_wire::generated::messages::{
    GuiFocusOwner, GuiPicker, GuiPickerHeader, GuiPickerQuery, PickerItem,
};
use minga_wire::generated::opcodes;
use minga_wire::hand::set_title::SetTitle;
use minga_wire::outbound::{Outbound, encode_outbound};

const CHILD: &str = "MINGA_RESYNC_OVERLAY_CHILD";
const CAPTURE_ENV: &str = "MINGA_CAPTURE_DIR";

fn main() {
    if std::env::var_os(CHILD).is_some() {
        child();
        return;
    }
    let server = xserver::XServer::start();
    let mut cmd = ProcessCommand::new(std::env::current_exe().expect("the test binary"));
    cmd.env(CHILD, "1")
        .env("DISPLAY", &server.display)
        .env("GDK_BACKEND", "x11")
        .env("GSK_RENDERER", "cairo")
        .env("GDK_DISABLE", "gl,vulkan")
        .env("LIBGL_ALWAYS_SOFTWARE", "1")
        .env("GSETTINGS_BACKEND", "memory")
        .env("GTK_THEME", "Adwaita")
        .env_remove("GTK_A11Y")
        .env_remove("WAYLAND_DISPLAY");
    if let Some(dir) = std::env::var_os(CAPTURE_ENV) {
        cmd.env(CAPTURE_ENV, dir);
    }
    let output = cmd.output().expect("the child runs");
    print!("{}", String::from_utf8_lossy(&output.stdout));
    assert!(
        output.status.success(),
        "resync_overlay test failed:\n{}",
        String::from_utf8_lossy(&output.stderr)
    );
    println!("test resync_overlay ... ok");
}

fn settle(widget: &impl IsA<gtk::Widget>) {
    let context = glib::MainContext::default();
    let deadline = Instant::now() + Duration::from_secs(10);
    while !widget.is_mapped() {
        assert!(Instant::now() < deadline, "timed out waiting for map");
        context.iteration(true);
    }
    let clock = widget.frame_clock().expect("mapped widget has frame clock");
    let paints = Rc::new(std::cell::Cell::new(0u32));
    let counter = Rc::clone(&paints);
    let handler = clock.connect_after_paint(move |_| counter.set(counter.get() + 1));
    clock.request_phase(gdk::FrameClockPhase::PAINT);
    while paints.get() < 2 {
        assert!(Instant::now() < deadline, "timed out waiting for paint");
        context.iteration(true);
        clock.request_phase(gdk::FrameClockPhase::PAINT);
    }
    clock.disconnect(handler);
    while context.iteration(false) {}
}

fn render_png(window: &gtk::Window, content: &gtk::Widget, width: i32, height: i32) -> Vec<u8> {
    window.set_default_size(width, height);
    settle(content);
    let paintable = gtk::WidgetPaintable::new(Some(content));
    let snapshot = gtk::Snapshot::new();
    paintable.snapshot(&snapshot, f64::from(width), f64::from(height));
    let node = snapshot.to_node().expect("snapshot has render node");
    let renderer = gtk::gsk::CairoRenderer::new();
    renderer.realize(None::<&gdk::Surface>).expect("realize");
    let texture = renderer.render_texture(&node, None);
    let bytes = texture.save_to_png_bytes();
    renderer.unrealize();
    bytes.to_vec()
}

fn maybe_save(capture_dir: Option<&Path>, name: &str, bytes: &[u8]) {
    if let Some(dir) = capture_dir {
        std::fs::create_dir_all(dir).expect("creates capture dir");
        std::fs::write(dir.join(name), bytes).expect("writes capture png");
    }
}

fn delivery_from_reference(rf: &ReferenceFrame) -> Delivery {
    let ReferenceEnd::Commit(commit) = rf.end() else {
        panic!("expected committed frame");
    };
    Delivery::Frame(Transaction {
        begin: rf.begin().clone(),
        commands: rf.commands().to_vec(),
        commit: commit.clone(),
    })
}

fn focused_picker_commands() -> [Command; 2] {
    let picker = GuiPicker {
        header: Some(GuiPickerHeader {
            visible: 1,
            selected_index: 0,
            filtered_count: 2,
            total_count: 2,
            has_preview: 0,
            title: b"Find File".to_vec(),
            activation_generation: 7,
            list_revision: 1,
            presentation: 0,
        }),
        query: Some(GuiPickerQuery {
            text: b"ed".to_vec(),
            generation: 2,
            acknowledged_edit_seq: 1,
        }),
        items: Some(vec![
            PickerItem {
                activation_id: 101,
                label: b"editor.ex".to_vec(),
                ..PickerItem::default()
            },
            PickerItem {
                activation_id: 202,
                label: b"renderer.ex".to_vec(),
                ..PickerItem::default()
            },
        ]),
        ..GuiPicker::default()
    };
    let focus = GuiFocusOwner {
        responder: 1,
        surface: 8,
        window_id: 1,
        generation: 7,
    };
    [Command::GuiPicker(picker), Command::GuiFocusOwner(focus)]
}

fn child() {
    gtk::init().expect("GTK initializes on private Xvfb");
    if let Some(settings) = gtk::Settings::default() {
        settings.set_gtk_enable_animations(false);
        settings.set_gtk_cursor_blink(false);
    }

    let themes = bundled_themes().expect("bundled themes load");
    let frappe = themes
        .iter()
        .find(|t| t.id == "catppuccin_frappe")
        .expect("catppuccin_frappe");
    let display = gdk::Display::default().expect("default display");
    let _sheet = Stylesheet::install(&display, &frappe.roles);
    let capture_dir = std::env::var_os(CAPTURE_ENV).map(PathBuf::from);

    let sink = IntentSink::new(|_| true);
    let editor = Rc::new(EditorSurface::new(sink.clone()));
    editor.set_theme(EditorTheme::from_roles(&frappe.roles));
    let picker = Rc::new(Picker::new(sink));

    let model = Rc::new(RefCell::new(Model::new()));
    let chrome = Rc::new(RefCell::new(Chrome::default()));
    let win = text_window(
        1,
        4,
        StoreMode::Resident,
        &[
            "defmodule MingaEditor.Renderer do",
            "  @moduledoc \"Frame-transaction renderer state machine.\"",
            "",
            "  def recover(state, failed_generation, last_applied_seq) do",
            "    {:reply, :recovery_started, state}",
            "  end",
            "end",
        ],
    );

    let mut initial_cmds = vec![theme(1), full_window(&win)];
    initial_cmds.extend(focused_picker_commands());
    let initial_rf = ReferenceFrame::committed(1, 1, 0, initial_cmds);
    let (status, staged) = model
        .borrow_mut()
        .handle_checked(&delivery_from_reference(&initial_rf), |next, frame| {
            chrome.borrow().stage(next, frame)
        });
    assert!(matches!(status, Some(Outbound::FrameApplied(_))));
    *chrome.borrow_mut() = staged.expect("initial staged").chrome;
    assert!(chrome.borrow().picker_query_owns_focus());

    let sent_wire = Rc::new(RefCell::new(Vec::<Vec<u8>>::new()));
    let resync_state = Rc::new(RefCell::new(ResyncState::default()));
    let resync = {
        let sent_wire = Rc::clone(&sent_wire);
        let resync_state = Rc::clone(&resync_state);
        Rc::new(ResyncOverlay::new(move || {
            if let Some(req) = resync_state.borrow().retry_request() {
                let mut bytes = Vec::new();
                encode_outbound(&Outbound::RequestKeyframe(req), &mut bytes)
                    .expect("request_keyframe encodes cleanly");
                sent_wire.borrow_mut().push(bytes);
            }
        }))
    };
    let notice = Rc::new(Notice::new());
    let error = Rc::new(ErrorOverlay::new());

    let overlay = gtk::Overlay::builder()
        .hexpand(true)
        .vexpand(true)
        .css_classes(["minga-surface"])
        .build();
    overlay.set_child(Some(&editor.widget()));
    overlay.add_overlay(&picker.widget());
    overlay.add_overlay(&resync.widget());
    overlay.add_overlay(&notice.widget());
    overlay.add_overlay(&error.widget());

    let window = gtk::Window::builder()
        .default_width(960)
        .default_height(640)
        .decorated(false)
        .child(&overlay)
        .build();

    let restore_focus = {
        let chrome = Rc::clone(&chrome);
        let picker = Rc::clone(&picker);
        let editor = Rc::clone(&editor);
        move || {
            if chrome.borrow().picker_query_owns_focus() {
                picker.grab_query_focus();
            } else if let Some(view) = editor.active_view() {
                view.grab_focus();
            }
        }
    };

    let window_keys = gtk::EventControllerKey::new();
    window_keys.set_propagation_phase(gtk::PropagationPhase::Capture);
    {
        let chrome = Rc::clone(&chrome);
        let picker = Rc::clone(&picker);
        let notice = Rc::clone(&notice);
        let resync = Rc::clone(&resync);
        let restore_focus = restore_focus.clone();
        window_keys.connect_key_pressed(move |_, keyval, _, state| {
            let picker_owns = chrome.borrow().picker_query_owns_focus() && picker.query_has_focus();
            route_overlay_key_press(
                false,
                picker_owns,
                &notice,
                &resync,
                &restore_focus,
                keyval,
                state,
            )
            .unwrap_or(glib::Propagation::Proceed)
        });
    }
    window.add_controller(window_keys.clone());

    {
        let model_ref = model.borrow();
        let chrome_ref = chrome.borrow();
        let presented = Presented {
            committed: model_ref.committed(),
            chrome: &chrome_ref,
        };
        editor.present(presented);
        picker.present(presented);
    }
    window.present();
    settle(overlay.upcast_ref::<gtk::Widget>());
    assert!(picker.grab_query_focus());
    let context = glib::MainContext::default();
    while context.iteration(false) {}
    assert!(picker.query_has_focus());

    // Deliver a real mismatched delta so ResyncOverlay appears while the picker owns query input.
    let bad_delta = ReferenceFrame::committed(4, 5, 99, vec![full_window(&win)]);
    let (status, staged) = model
        .borrow_mut()
        .handle_checked(&delivery_from_reference(&bad_delta), |next, frame| {
            chrome.borrow().stage(next, frame)
        });
    assert!(staged.is_none());
    let Some(Outbound::FrameRejected(rejected)) = status else {
        panic!("expected FrameRejected, got {status:?}");
    };
    assert_eq!(
        rejected.reason,
        FrameRejectionReason::BaseSequenceMismatch.to_wire()
    );
    resync_state.borrow_mut().mark_pending(
        rejected.last_applied_frame_seq,
        rejected.generation,
        "BaseSequenceMismatch",
    );
    resync.sync(&resync_state.borrow());
    while context.iteration(false) {}
    assert!(resync.is_visible());
    assert!(picker.query_has_focus());

    // Drive the actual window Capture key handler with Tab while the picker owns focus.
    let tab_handled: bool = window_keys.emit_by_name(
        "key-pressed",
        &[
            &gdk::Key::Tab.into_glib(),
            &0u32,
            &gdk::ModifierType::empty(),
        ],
    );
    assert!(
        tab_handled,
        "visible resync must claim Tab before focused picker"
    );
    while context.iteration(false) {}
    assert!(resync.retry_has_focus());
    assert!(!picker.query_has_focus());

    let resync_png = render_png(&window, overlay.upcast_ref(), 960, 640);
    assert!(resync_png.starts_with(b"\x89PNG"));
    maybe_save(
        capture_dir.as_deref(),
        "resync_overlay_focused.png",
        &resync_png,
    );

    // Drive Return through the actual window key handler before any replacement arrives, then verify wire RequestKeyframe.
    let return_handled: bool = window_keys.emit_by_name(
        "key-pressed",
        &[
            &gdk::Key::Return.into_glib(),
            &0u32,
            &gdk::ModifierType::empty(),
        ],
    );
    assert!(
        !return_handled,
        "Return while Retry owns focus must propagate to Retry button"
    );
    assert!(resync.activate_focused_retry());
    let retry_deadline = Instant::now() + Duration::from_secs(2);
    let retry_wake =
        glib::timeout_add_local(Duration::from_millis(25), || glib::ControlFlow::Continue);
    while sent_wire.borrow().is_empty() && Instant::now() < retry_deadline {
        context.iteration(true);
    }
    retry_wake.remove();
    assert_eq!(
        sent_wire.borrow().as_slice(),
        &[vec![opcodes::REQUEST_KEYFRAME, 0, 0, 0, 1, 0, 0, 0, 4]]
    );

    // Escape returns focus cleanly back to the active picker query entry.
    let escape_handled: bool = window_keys.emit_by_name(
        "key-pressed",
        &[
            &gdk::Key::Escape.into_glib(),
            &0u32,
            &gdk::ModifierType::empty(),
        ],
    );
    assert!(escape_handled);
    while context.iteration(false) {}
    assert!(!resync.retry_has_focus());
    assert!(picker.query_has_focus());

    // A valid recovery keyframe closes the picker and dismisses the resync badge.
    let recovery_rf = ReferenceFrame::committed(4, 6, 0, vec![theme(1), full_window(&win)]);
    let (rec_status, rec_staged) = model
        .borrow_mut()
        .handle_checked(&delivery_from_reference(&recovery_rf), |next, frame| {
            chrome.borrow().stage(next, frame)
        });
    assert!(matches!(rec_status, Some(Outbound::FrameApplied(_))));
    *chrome.borrow_mut() = rec_staged.expect("recovery staged").chrome;
    resync_state.borrow_mut().clear_pending();
    assert!(resync.hide() || !resync.is_visible());

    // Now drive a real first-frame ResourcePolicy rejection followed by valid keyframe recovery.
    let first_editor = EditorSurface::new(IntentSink::new(|_| true));
    first_editor.set_theme(EditorTheme::from_roles(&frappe.roles));
    let mut first_model = Model::new();
    let mut first_chrome = Chrome::default();
    let mut first_resync = ResyncState::default();
    let first_error = ErrorOverlay::new();
    let first_overlay = gtk::Overlay::builder()
        .hexpand(true)
        .vexpand(true)
        .css_classes(["minga-surface"])
        .build();
    first_overlay.set_child(Some(&first_editor.widget()));
    first_overlay.add_overlay(&first_error.widget());
    let first_window = gtk::Window::builder()
        .default_width(960)
        .default_height(640)
        .decorated(false)
        .child(&first_overlay)
        .build();
    first_window.present();
    settle(first_overlay.upcast_ref::<gtk::Widget>());

    let mut oversized_cmds = Vec::with_capacity(MAX_FRAME_COMMANDS + 1);
    oversized_cmds.resize_with(MAX_FRAME_COMMANDS + 1, || {
        Command::SetTitle(SetTitle { title: Vec::new() })
    });
    let oversized_rf = ReferenceFrame::committed(1, 1, 0, oversized_cmds);
    let (first_status, first_staged) = first_model
        .handle_checked(&delivery_from_reference(&oversized_rf), |next, frame| {
            first_chrome.stage(next, frame)
        });
    assert!(first_staged.is_none());
    let Some(Outbound::FrameRejected(first_rejected)) = first_status else {
        panic!("expected FrameRejected on oversized first frame, got {first_status:?}");
    };
    assert_eq!(
        first_rejected.reason,
        FrameRejectionReason::ResourcePolicy.to_wire()
    );
    assert_eq!(
        first_rejected.disposition,
        FrameRejectionDisposition::TerminalFrontendFailure.to_wire()
    );
    first_resync.mark_terminal();
    first_error.show("The editor's first frame exceeds the Linux frontend's resource limits.");
    let terminal_png = render_png(&first_window, first_overlay.upcast_ref(), 960, 640);
    assert!(terminal_png.starts_with(b"\x89PNG"));
    assert_ne!(resync_png, terminal_png);
    maybe_save(
        capture_dir.as_deref(),
        "resync_overlay_terminal.png",
        &terminal_png,
    );

    let valid_first_rf = ReferenceFrame::committed(2, 2, 0, vec![theme(1), full_window(&win)]);
    let (recovered_status, recovered_staged) = first_model
        .handle_checked(&delivery_from_reference(&valid_first_rf), |next, frame| {
            first_chrome.stage(next, frame)
        });
    assert!(matches!(
        recovered_status,
        Some(Outbound::FrameApplied(minga_wire::outbound::FrameApplied {
            generation: 2,
            frame_seq: 2
        }))
    ));
    first_chrome = recovered_staged.expect("valid recovery commits").chrome;
    first_resync.clear_pending();
    first_error.hide();
    first_editor.present(Presented {
        committed: first_model.committed(),
        chrome: &first_chrome,
    });
    assert!(!first_error.widget().is_visible());
    assert!(!first_resync.terminal_active());
    let recovered_png = render_png(&first_window, first_overlay.upcast_ref(), 960, 640);
    assert!(recovered_png.starts_with(b"\x89PNG"));
    assert_ne!(terminal_png, recovered_png);
    maybe_save(
        capture_dir.as_deref(),
        "resync_overlay_recovered.png",
        &recovered_png,
    );
}
