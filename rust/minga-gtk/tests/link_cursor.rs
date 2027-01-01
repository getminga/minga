//! Headless Xvfb GTK4 tests for `Effect::LinkCursor` pointer cursor transitions (#6761).

#[path = "support/xserver.rs"]
mod xserver;

use std::cell::RefCell;
use std::process::Command as ProcessCommand;
use std::rc::Rc;
use std::time::Duration;

use gtk::prelude::*;
use gtk::{gdk, glib};
use gtk4 as gtk;
use minga_gtk::editor::HoveredCapsule;
use minga_gtk::editor::text::CapsuleKind;
use minga_gtk::shell::chrome::{Chrome, Effect};
use minga_gtk::shell::intents::IntentSink;
use minga_gtk::shell::keys::mods;
use minga_gtk::surface::editor::EditorSurface;
use minga_gtk::surface::{Presented, Surface};
use minga_model::{Frame, FrameEnd, Model, Status};
use minga_reference::bugs::text_window;
use minga_reference::build::theme;
use minga_reference::frame::{Frame as ReferenceFrame, FrameEnd as ReferenceEnd};
use minga_reference::generate::full_window;
use minga_reference::state::StoreMode;
use minga_wire::Command;
use minga_wire::generated::messages::{GuiFocusOwner, GuiWindowContentGeometry, Rect};
use minga_wire::hand::gui_text_presentation::GuiTextPresentation;
use minga_wire::hand::set_link_cursor::SetLinkCursor;
use minga_wire::outbound::Outbound;

const CHILD: &str = "MINGA_LINK_CURSOR_TEST_CHILD";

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
        .env("GTK_A11Y", "none")
        .env_remove("WAYLAND_DISPLAY");
    let output = cmd.output().expect("the child runs");
    print!("{}", String::from_utf8_lossy(&output.stdout));
    assert!(
        output.status.success(),
        "link_cursor widget test failed:\n{}",
        String::from_utf8_lossy(&output.stderr)
    );
    println!("test link_cursor ... ok");
}

fn stage_with_link_cursor(
    model: &mut Model,
    chrome: &Chrome,
    seq: u32,
    active: bool,
) -> (Chrome, Vec<Effect>) {
    let mut win = text_window(1, seq, StoreMode::Windowed, &["def foo, do: :ok"]);
    let rect = Rect {
        row: 0,
        col: 0,
        width: 80,
        height: 24,
    };
    win.geometry = Some(GuiWindowContentGeometry {
        window_id: 1,
        total_rect: rect.clone(),
        content_rect: rect.clone(),
        text_rect: rect.clone(),
        gutter_rect: Rect::default(),
        clip_rect: rect,
        viewport_rows: 24,
        viewport_cols: 80,
        viewport_total_lines: 1,
        viewport_total_visual_rows: 1,
        ..GuiWindowContentGeometry::default()
    });
    let rf = ReferenceFrame::committed(
        1,
        seq,
        seq.saturating_sub(1),
        vec![
            theme(1),
            full_window(&win),
            Command::GuiTextPresentation(GuiTextPresentation {
                window_id: 1,
                presentation_id: u64::from(seq),
            }),
            Command::GuiFocusOwner(GuiFocusOwner {
                surface: 0,
                responder: 0,
                window_id: 1,
                generation: seq,
            }),
            Command::SetLinkCursor(SetLinkCursor { active }),
        ],
    );
    let ReferenceEnd::Commit(end) = rf.end() else {
        unreachable!("committed frame")
    };
    let (status, staged) = model.apply_staged(
        &Frame {
            begin: rf.begin(),
            commands: rf.commands(),
            end: FrameEnd::Commit(end),
        },
        |next, frame| chrome.stage(next, frame),
    );
    assert!(matches!(status, Some(Status::Applied(_))), "{status:?}");
    let staged = staged.expect("frame applied");
    (staged.chrome, staged.effects)
}

fn pump(ms: u64) {
    let done = Rc::new(std::cell::Cell::new(false));
    let flag = Rc::clone(&done);
    glib::timeout_add_local_once(Duration::from_millis(ms), move || {
        flag.set(true);
    });
    while !done.get() {
        glib::MainContext::default().iteration(true);
    }
}

fn xdotool(args: &[&str]) {
    let output = ProcessCommand::new("xdotool")
        .args(args)
        .output()
        .expect("xdotool must be installed for link_cursor tests");
    assert!(
        output.status.success(),
        "xdotool {args:?} failed: {}",
        String::from_utf8_lossy(&output.stderr)
    );
}

fn child() {
    gtk::init().expect("GTK initializes on private Xvfb");
    let sent: Rc<RefCell<Vec<Outbound>>> = Rc::new(RefCell::new(Vec::new()));
    let sent_sink = Rc::clone(&sent);
    let editor = EditorSurface::new(IntentSink::new(move |msg| {
        sent_sink.borrow_mut().push(msg.clone());
        true
    }));
    let window = gtk::Window::builder()
        .default_width(800)
        .default_height(600)
        .child(&editor.widget())
        .build();
    window.present();
    pump(120);

    let mut model = Model::new();
    let chrome = Chrome::default();

    // 1. Present a window with displayed text and focus the X11 window.
    let (chrome, effects) = stage_with_link_cursor(&mut model, &chrome, 1, false);
    assert!(effects.contains(&Effect::LinkCursor(false)));
    editor.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    pump(80);

    let view = editor.active_view().expect("active EditorView exists");
    let metrics = editor.cell_metrics();
    let native_window = window
        .surface()
        .and_downcast::<gdk_x11::X11Surface>()
        .expect("X11 surface in Xvfb");
    let xid = native_window.xid().to_string();
    xdotool(&["windowfocus", "--sync", &xid]);
    assert!(view.grab_focus());
    pump(60);

    // 2. Real X11 pointer motion over row 0 ("foo" around col 5) emits EditorTextEvent MOTION (2).
    let text_x = minga_gtk::editor::GUTTER_LEFT_MARGIN + minga_gtk::editor::GUTTER_RIGHT_GAP;
    let target_pt = view
        .compute_point(
            &window,
            &gtk::graphene::Point::new(
                (text_x + metrics.cell_w * 5.0) as f32,
                (metrics.pitch * 0.5) as f32,
            ),
        )
        .expect("compute_point into window");
    let px = (target_pt.x().round() as i32).max(1).to_string();
    let py = (target_pt.y().round() as i32).max(1).to_string();

    sent.borrow_mut().clear();
    xdotool(&["mousemove", "--window", &xid, &px, &py]);
    pump(80);
    assert!(
        sent.borrow().iter().any(|m| matches!(
            m,
            Outbound::EditorTextEvent(e)
                if e.event_type == 2 && e.modifiers == 0 && e.row_index == 0 && e.utf16_offset >= 3
        )),
        "expected plain EditorTextEvent motion on row 0, got: {:?}",
        sent.borrow()
    );

    // 3. Pressing Control_L while stationary over the link emits EditorTextEvent MOTION with CTRL.
    sent.borrow_mut().clear();
    xdotool(&["keydown", "Control_L"]);
    pump(80);
    assert!(
        sent.borrow().iter().any(|m| matches!(
            m,
            Outbound::EditorTextEvent(e)
                if e.event_type == 2
                    && (e.modifiers & mods::CTRL) != 0
                    && e.row_index == 0
                    && e.utf16_offset >= 3
        )),
        "expected Ctrl+hover EditorTextEvent motion, got: {:?}",
        sent.borrow()
    );

    // 4. Applying BEAM LinkCursor(true) updates the pointer cursor; capsule hover leaves it intact.
    let (chrome, effects) = stage_with_link_cursor(&mut model, &chrome, 2, true);
    assert!(effects.contains(&Effect::LinkCursor(true)));
    editor.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    editor.set_link_cursor(true);
    assert!(editor.link_cursor());
    assert!(view.link_cursor());
    if gdk::Cursor::from_name("pointer", None).is_some() {
        assert_eq!(
            view.cursor().and_then(|c| c.name()).as_deref(),
            Some("pointer")
        );
    }

    view.set_hovered_capsule(Some(HoveredCapsule {
        row: 0,
        object_id: 7,
        kind: CapsuleKind::Image,
        on_remove: false,
    }));
    view.set_hovered_capsule(None);
    assert!(view.link_cursor());
    if gdk::Cursor::from_name("pointer", None).is_some() {
        assert_eq!(
            view.cursor().and_then(|c| c.name()).as_deref(),
            Some("pointer")
        );
    }

    // 5. Releasing Control_L while stationary clears CTRL in emitted motion, and LinkCursor(false) clears cursor.
    sent.borrow_mut().clear();
    xdotool(&["keyup", "Control_L"]);
    pump(80);
    assert!(
        sent.borrow().iter().any(|m| matches!(
            m,
            Outbound::EditorTextEvent(e) if e.event_type == 2 && e.modifiers == 0
        )),
        "expected modifier release to emit EditorTextEvent motion with modifiers == 0, got: {:?}",
        sent.borrow()
    );

    let (chrome, effects) = stage_with_link_cursor(&mut model, &chrome, 3, false);
    assert!(effects.contains(&Effect::LinkCursor(false)));
    editor.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    editor.set_link_cursor(false);
    assert!(!editor.link_cursor());
    assert!(!view.link_cursor());
    assert!(view.cursor().is_none());

    // 6. Re-holding Ctrl and leaving the editor widget emits MouseEvent(-1, -1, NONE, 0, MOTION).
    xdotool(&["keydown", "Control_L"]);
    pump(60);
    sent.borrow_mut().clear();
    xdotool(&["mousemove", "1100", "900"]);
    pump(80);
    xdotool(&["keyup", "Control_L"]);
    pump(40);
    assert!(
        sent.borrow().iter().any(|m| matches!(
            m,
            Outbound::MouseEvent(e)
                if e.row == -1 && e.col == -1 && e.button == 3 && e.modifiers == 0 && e.event_type == 2
        )),
        "expected Leave MouseEvent(-1, -1, NONE, 0, MOTION), got: {:?}",
        sent.borrow()
    );
}
