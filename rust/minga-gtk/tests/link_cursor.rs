//! Headless Xvfb GTK4 tests for `Effect::LinkCursor` pointer cursor transitions (#6761).

#[path = "support/xserver.rs"]
mod xserver;

use std::process::Command as ProcessCommand;

use gtk::prelude::*;
use gtk::{gdk, glib};
use gtk4 as gtk;
use minga_gtk::editor::HoveredCapsule;
use minga_gtk::editor::text::CapsuleKind;
use minga_gtk::shell::chrome::{Chrome, Effect};
use minga_gtk::shell::intents::IntentSink;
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
use minga_wire::hand::set_link_cursor::SetLinkCursor;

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

fn child() {
    gtk::init().expect("GTK initializes on private Xvfb");
    let editor = EditorSurface::new(IntentSink::new(|_| true));
    let window = gtk::Window::builder()
        .default_width(800)
        .default_height(600)
        .child(&editor.widget())
        .build();
    window.present();
    while glib::MainContext::default().iteration(false) {}

    let mut model = Model::new();
    let chrome = Chrome::default();

    // 1. Initial frame with LinkCursor(true) sets pointer cursor on the active EditorView.
    let (chrome, effects) = stage_with_link_cursor(&mut model, &chrome, 1, true);
    assert!(effects.contains(&Effect::LinkCursor(true)));
    editor.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    editor.set_link_cursor(true);
    let view = editor.active_view().expect("active EditorView exists");
    assert!(editor.link_cursor());
    assert!(view.link_cursor());
    if gdk::Cursor::from_name("pointer", None).is_some() {
        assert_eq!(
            view.cursor().and_then(|c| c.name()).as_deref(),
            Some("pointer")
        );
    }

    // 2. Capsule hover enter + leave must not clear an active LinkCursor.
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

    // 3. Subsequent frame with LinkCursor(false) restores the default editor cursor.
    let (chrome, effects) = stage_with_link_cursor(&mut model, &chrome, 2, false);
    assert!(effects.contains(&Effect::LinkCursor(false)));
    editor.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    editor.set_link_cursor(false);
    assert!(!editor.link_cursor());
    assert!(!view.link_cursor());
    assert!(view.cursor().is_none());
}
