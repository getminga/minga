//! Exercises committed Messages and Warnings frames through native GTK controls on a private display.

#[path = "support/xserver.rs"]
mod xserver;

use std::cell::{Cell, RefCell};
use std::path::Path;
use std::process::Command as ProcessCommand;
use std::rc::Rc;
use std::time::{Duration, Instant};

use gtk::prelude::*;
use gtk::{gdk, glib, graphene};
use gtk4 as gtk;
use minga_gtk::style::{Stylesheet, bundled_themes};
use minga_gtk::surface::output_drawer::OutputDrawer;
use minga_gtk::surface::{Chrome, IntentSink, Presented, Surface};
use minga_model::{Frame, FrameEnd, Model, Status};
use minga_reference::build::theme;
use minga_reference::frame::Frame as ReferenceFrame;
use minga_wire::Command;
use minga_wire::generated::messages::{GuiOutputDrawer, OutputDrawerRow};
use minga_wire::outbound::{GuiAction, Outbound, OutputDrawerCommand};

const CHILD: &str = "MINGA_OUTPUT_DRAWER_TEST_CHILD";
const CAPTURE_DIR: &str = "MINGA_CAPTURE_DIR";
const OFFER: u64 = 71;
const STREAM: u32 = 23;

fn main() {
    if std::env::var_os(CHILD).is_some() {
        gtk::init().expect("private GTK display");
        gtk::Settings::default()
            .expect("GTK settings")
            .set_gtk_enable_animations(false);
        exercise_drawer();
        return;
    }
    let server = xserver::XServer::start();
    let output = ProcessCommand::new(std::env::current_exe().expect("test binary"))
        .env(CHILD, "1")
        .env("DISPLAY", &server.display)
        .env("GDK_BACKEND", "x11")
        .env("GSK_RENDERER", "cairo")
        .env("GDK_DISABLE", "gl,vulkan")
        .env("GTK_A11Y", "test")
        .env("G_DEBUG", "fatal-criticals")
        .env_remove("WAYLAND_DISPLAY")
        .output()
        .expect("GTK drawer test process runs");
    assert!(
        output.status.success(),
        "GTK output drawer test failed:\n{}\n{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
    println!("test output_drawer ... ok");
}

struct Session {
    model: Model,
    chrome: Chrome,
    drawer: Rc<OutputDrawer>,
    frame_seq: u32,
}

impl Session {
    fn show(&mut self, output: GuiOutputDrawer) {
        let mut commands = Vec::new();
        if self.frame_seq == 0 {
            commands.push(theme(1));
        }
        commands.push(Command::GuiOutputDrawer(output));
        let frame = ReferenceFrame::committed(1, self.frame_seq + 1, self.frame_seq, commands);
        let minga_reference::FrameEnd::Commit(end) = frame.end() else {
            unreachable!("committed test frame")
        };
        let (status, staged) = self.model.apply_checked(
            &Frame {
                begin: frame.begin(),
                commands: frame.commands(),
                end: FrameEnd::Commit(end),
            },
            |next, frame| self.chrome.stage(next, frame),
        );
        assert!(matches!(status, Some(Status::Applied(_))), "{status:?}");
        self.frame_seq += 1;
        self.chrome = staged.expect("drawer frame committed").chrome;
        self.drawer.present(Presented {
            committed: self.model.committed(),
            chrome: &self.chrome,
        });
    }
}

fn exercise_drawer() {
    let sent = Rc::new(RefCell::new(Vec::new()));
    let expected_offer = Rc::new(Cell::new(OFFER));
    let active_offer = Rc::clone(&expected_offer);
    let target = Rc::clone(&sent);
    let sink = IntentSink::new(move |message| {
        if let Outbound::GuiAction(GuiAction::OutputDrawerAction {
            offer,
            stream_instance,
            command,
        }) = message
        {
            assert_eq!((*offer, *stream_instance), (active_offer.get(), STREAM));
            if !matches!(command, OutputDrawerCommand::ObserveViewport { .. }) {
                target.borrow_mut().push(command.clone());
            }
        }
        true
    });
    let drawer = Rc::new(OutputDrawer::new(sink));
    let drawer_widget = drawer.widget();
    let mut session = Session {
        model: Model::default(),
        chrome: Chrome::default(),
        drawer,
        frame_seq: 0,
    };
    let content = gtk::Box::new(gtk::Orientation::Vertical, 0);
    content.add_css_class("minga-surface");
    let editor = gtk::Entry::builder()
        .text("Editor buffer")
        .vexpand(true)
        .valign(gtk::Align::Start)
        .build();
    content.append(&editor);
    content.append(&drawer_widget);
    let window = gtk::Window::builder()
        .child(&content)
        .default_width(980)
        .default_height(680)
        .build();
    let themes = bundled_themes().expect("bundled colors");
    let stylesheet = Stylesheet::install(&WidgetExt::display(&window), &themes[0].roles);
    session.drawer.set_available_height(680);
    window.present();
    editor.grab_focus();

    let messages = GuiOutputDrawer {
        offer: OFFER,
        stream_instance: STREAM,
        focused: 1,
        title: b"Messages".to_vec(),
        level_mask: 14,
        subsystem_mask: 255,
        selected_id: 33,
        height_percent: 40,
        replace_rows: 1,
        first_retained_id: 31,
        rows: vec![
            row(31, 1, b"Editor ready", false),
            row(32, 2, b"Language server restarting", false),
            row(
                33,
                3,
                b"Save failed\n  output_test.ex:12: save/1\n  output_test.ex:4: run/0",
                true,
            ),
        ],
        level_label: b"Info and up".to_vec(),
        subsystem_label: b"All sources".to_vec(),
        anchor_id: 31,
        ..GuiOutputDrawer::default()
    };
    session.show(messages.clone());
    paint(&window);
    for text in [
        "Messages",
        "Save failed",
        "output_test.ex:12: save/1",
        "Info and up",
        "All sources",
    ] {
        assert!(
            label_within(&drawer_widget, text).is_some(),
            "missing drawer text {text:?}"
        );
    }
    assert!(
        label_within(&drawer_widget, "r").is_none(),
        "default filters do not show Reset"
    );
    for (key, command) in [
        ("l", OutputDrawerCommand::OpenLevels),
        ("s", OutputDrawerCommand::OpenSubsystems),
        ("/", OutputDrawerCommand::OpenQuery),
        ("G", OutputDrawerCommand::FollowLatest),
    ] {
        control(&drawer_widget, key).emit_clicked();
        assert_eq!(sent.take(), [command]);
    }
    embedded_nul_preserves_message_and_trace_suffix(&mut session, &window, &messages);
    control(&drawer_widget, "Save failed").emit_clicked();
    assert_eq!(sent.take(), [OutputDrawerCommand::Select { row_id: 33 }]);
    let visit = find_widget(&drawer_widget, &|widget| {
        widget.is::<gtk::Button>()
            && widget.tooltip_text().as_deref() == Some("Open where this came from (Enter)")
    })
    .and_downcast::<gtk::Button>()
    .expect("source-bearing row has a source button");
    visit.emit_clicked();
    assert_eq!(sent.take(), [OutputDrawerCommand::Visit { row_id: 33 }]);

    if let Some(dir) = std::env::var_os(CAPTURE_DIR) {
        let dir = Path::new(&dir);
        std::fs::create_dir_all(dir).expect("capture directory");
        for theme in &themes {
            stylesheet.set_roles(&theme.roles);
            paint(&window);
            capture(
                &window,
                &content,
                &dir.join(format!("{}-messages.png", theme.id)),
            );
        }
    }

    window.set_default_size(340, 500);
    session.drawer.set_available_height(500);
    paint(&window);
    let close = control(&drawer_widget, "q");
    let close_bounds = close
        .compute_bounds(&drawer_widget)
        .expect("close button is inside the drawer");
    assert!(
        close_bounds.x() + close_bounds.width() <= drawer_widget.width() as f32,
        "Close is clipped at {close_bounds:?} in a {} px drawer",
        drawer_widget.width()
    );

    let appended = GuiOutputDrawer {
        replace_rows: 0,
        first_retained_id: 32,
        rows: vec![row(34, 1, b"Output arrived after the error", false)],
        ..messages.clone()
    };
    session.show(appended);
    paint(&window);
    assert!(
        label_within(&drawer_widget, "Editor ready").is_none(),
        "an expired row is still shown"
    );
    assert!(
        label_within(&drawer_widget, "Save failed").is_some(),
        "append erased the retained error"
    );

    // A filter replacement must remove the old rows and show an explicit empty state.
    let mut reopen_defaults = messages.clone();
    reopen_defaults.rows.clear();
    let empty = GuiOutputDrawer {
        title: b"Warnings".to_vec(),
        level_label: b"Warnings and errors".to_vec(),
        level_mask: 12,
        filters_changed: 1,
        query: b"not in this log".to_vec(),
        rows: vec![],
        selected_id: 0,
        anchor_id: 0,
        ..messages
    };
    session.show(empty);
    paint(&window);
    assert!(label_within(&drawer_widget, "No matching messages").is_some());
    assert!(label_within(&drawer_widget, "Save failed").is_none());
    if let Some(dir) = std::env::var_os(CAPTURE_DIR) {
        capture(
            &window,
            &content,
            &Path::new(&dir).join("warnings-narrow-empty.png"),
        );
    }
    control(&drawer_widget, "r").emit_clicked();
    assert_eq!(sent.take(), [OutputDrawerCommand::ResetFilters]);
    control(&drawer_widget, "q").emit_clicked();
    assert_eq!(sent.take(), [OutputDrawerCommand::Close]);
    assert!(
        drawer_widget.is_visible(),
        "a click cannot close an uncommitted drawer"
    );
    session.show(GuiOutputDrawer::default());
    assert!(!drawer_widget.is_visible());
    // Reopening from a notification selects an early row even if many newer
    // messages arrived before the first frame reported a viewport anchor.
    let reopened = GuiOutputDrawer {
        title: b"Messages".to_vec(),
        offer: OFFER + 1,
        follow: 0,
        selected_id: 1,
        anchor_id: 0,
        rows: std::iter::once(row(1, 3, b"Error from notification", false))
            .chain((2..=90).map(|id| row(id, 1, b"Newer messages", false)))
            .collect(),
        first_retained_id: 1,
        ..reopen_defaults
    };
    expected_offer.set(OFFER + 1);
    session.show(reopened);
    paint(&window);
    let error = label_within(&drawer_widget, "Error from notification")
        .expect("new messages pushed the notification error offscreen");
    let bounds = error.compute_bounds(&drawer_widget).expect("visible error");
    assert!(bounds.y() >= 0.0 && bounds.y() + bounds.height() <= drawer_widget.height() as f32);
    window.close();
}

fn embedded_nul_preserves_message_and_trace_suffix(
    session: &mut Session,
    window: &gtk::Window,
    messages: &GuiOutputDrawer,
) {
    let mut with_nul = messages.clone();
    with_nul.rows[2].text = b"Save failed\0permission denied\n  stack trace\0: save/1".to_vec();
    session.show(with_nul);
    paint(window);
    let root = session.drawer.widget();
    assert!(label_within(&root, "Save failed�permission denied").is_some());
    assert!(label_within(&root, "stack trace�: save/1").is_some());
    session.show(messages.clone());
    paint(window);
}

fn row(id: u32, level: u8, text: &[u8], has_source: bool) -> OutputDrawerRow {
    OutputDrawerRow {
        id,
        level,
        subsystem: 0,
        ts_secs: 36_000 + id,
        has_source: u8::from(has_source),
        text: text.to_vec(),
    }
}

fn find_widget(
    widget: &gtk::Widget,
    matches: &impl Fn(&gtk::Widget) -> bool,
) -> Option<gtk::Widget> {
    if !widget.is_visible() || !widget.is_child_visible() {
        return None;
    }
    if matches(widget) {
        return Some(widget.clone());
    }
    let mut child = widget.first_child();
    while let Some(current) = child {
        if let Some(found) = find_widget(&current, matches) {
            return Some(found);
        }
        child = current.next_sibling();
    }
    None
}

fn label_within(root: &gtk::Widget, text: &str) -> Option<gtk::Widget> {
    find_widget(root, &|widget| {
        widget.downcast_ref::<gtk::Label>().is_some_and(|label| {
            label.label().contains(text) && (text.len() > 1 || label.label() == text)
        })
    })
}

fn control(root: &gtk::Widget, label: &str) -> gtk::Button {
    label_within(root, label)
        .and_then(|widget| widget.ancestor(gtk::Button::static_type()))
        .and_downcast::<gtk::Button>()
        .unwrap_or_else(|| panic!("no button for {label:?}"))
}

fn paint(window: &gtk::Window) {
    let context = glib::MainContext::default();
    let deadline = Instant::now() + Duration::from_secs(3);
    while !window.is_mapped() {
        assert!(Instant::now() < deadline, "test window did not map");
        context.iteration(true);
    }
    let paints = Rc::new(Cell::new(0));
    let clock = window.frame_clock().expect("test window frame clock");
    let signal = clock.connect_after_paint({
        let paints = Rc::clone(&paints);
        move |_| paints.set(paints.get() + 1)
    });
    clock.request_phase(gdk::FrameClockPhase::PAINT);
    while paints.get() < 3 {
        assert!(Instant::now() < deadline, "test window did not paint");
        context.iteration(true);
        clock.request_phase(gdk::FrameClockPhase::PAINT);
    }
    clock.disconnect(signal);
    while context.iteration(false) {}
}

fn capture(window: &gtk::Window, content: &gtk::Box, path: &Path) {
    let snapshot = gtk::Snapshot::new();
    let width = content.width() as f32;
    let height = content.height() as f32;
    gtk::WidgetPaintable::new(Some(content)).snapshot(
        &snapshot,
        f64::from(width),
        f64::from(height),
    );
    let bounds = graphene::Rect::new(0.0, 0.0, width, height);
    window
        .renderer()
        .expect("native renderer")
        .render_texture(snapshot.to_node().expect("output snapshot"), Some(&bounds))
        .save_to_png(path)
        .expect("write output screenshot");
}
