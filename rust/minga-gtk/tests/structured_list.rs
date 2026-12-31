//! Exercises Diagnostics and Quickfix `StructuredListDrawer` frames on a private X11 display.

#[path = "support/xserver.rs"]
mod xserver;

use std::cell::{Cell, RefCell};
use std::process::Command as ProcessCommand;
use std::rc::Rc;
use std::time::{Duration, Instant};

use gtk::glib::translate::IntoGlib;
use gtk::prelude::*;
use gtk::{gdk, glib};
use gtk4 as gtk;
use minga_gtk::style::{Stylesheet, bundled_themes};
use minga_gtk::surface::drawers::{
    StructuredListDrawer, route_query_entry_key_press, row_accessible_label,
};
use minga_gtk::surface::{Chrome, IntentSink, Presented, Surface, SurfaceKind};
use minga_model::{Frame, FrameEnd, Model, Status};
use minga_reference::build::theme;
use minga_reference::frame::Frame as ReferenceFrame;
use minga_wire::Command;
use minga_wire::generated::enums::{
    StructuredListControlKind, StructuredListGlyph, StructuredListPlacement, StructuredListSurface,
    StructuredListTone,
};
use minga_wire::generated::messages::{
    EmptyList, EmptyListAction, GuiFocusOwner, GuiStructuredList, StructuredListControl,
    StructuredListHint, StructuredListRow,
};
use minga_wire::outbound::{GuiAction, Outbound};

const CHILD: &str = "MINGA_STRUCTURED_LIST_TEST_CHILD";
const FLAG_REQUIRES_FOCUS_FOR_HIT_TESTING: u8 = 0x01;
const FLAG_SELECTION_ONLY_WHEN_FOCUSED: u8 = 0x02;
const FLAG_SHOW_CURRENT_ARROW: u8 = 0x04;
const ROW_TITLE_ACCENT: u8 = 0x01;
const ROW_TITLE_TRUNCATE_HEAD: u8 = 0x02;
const ROW_TINTED: u8 = 0x04;
const ROW_EDGE_MARK: u8 = 0x08;

fn main() {
    if std::env::var_os(CHILD).is_some() {
        gtk::init().expect("private GTK display");
        gtk::Settings::default()
            .expect("GTK settings")
            .set_gtk_enable_animations(false);
        exercise_drawers();
        exercise_snapshot_filter();
        exercise_snapshot_row_capture();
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
        .expect("GTK structured list test process runs");
    assert!(
        output.status.success(),
        "GTK structured list test failed:\n{}\n{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
    println!("test structured_list ... ok");
}

struct Session {
    model: Model,
    chrome: Chrome,
    drawer: Rc<StructuredListDrawer>,
    frame_seq: u32,
}

impl Session {
    fn new(kind: SurfaceKind, sink: IntentSink) -> Self {
        Self {
            model: Model::default(),
            chrome: Chrome::default(),
            drawer: Rc::new(StructuredListDrawer::new(kind, sink)),
            frame_seq: 0,
        }
    }

    fn show(&mut self, list: GuiStructuredList) {
        let mut commands = Vec::new();
        if self.frame_seq == 0 {
            commands.push(theme(1));
        }
        if list.surface_id == StructuredListSurface::SnapshotDrawer {
            commands.push(Command::GuiFocusOwner(GuiFocusOwner {
                surface: if list.focused != 0 { 21 } else { 0 },
                window_id: 1,
                ..GuiFocusOwner::default()
            }));
        }
        commands.push(Command::GuiStructuredList(list));
        let frame = ReferenceFrame::committed(1, self.frame_seq + 1, self.frame_seq, commands);
        let minga_reference::FrameEnd::Commit(end) = frame.end() else {
            unreachable!("committed test frame")
        };
        let (status, staged) = self.model.apply_staged(
            &Frame {
                begin: frame.begin(),
                commands: frame.commands(),
                end: FrameEnd::Commit(end),
            },
            |next, frame| self.chrome.stage(next, frame),
        );
        assert!(matches!(status, Some(Status::Applied(_))), "{status:?}");
        self.frame_seq += 1;
        self.chrome = staged.expect("structured list frame committed").chrome;
        self.drawer.present(Presented {
            committed: self.model.committed(),
            chrome: &self.chrome,
        });
    }
}

type SentAction = (u8, u64, Vec<u8>, u64);

fn recording_sink() -> (IntentSink, Rc<RefCell<Vec<SentAction>>>) {
    let sent = Rc::new(RefCell::new(Vec::new()));
    let target = Rc::clone(&sent);
    let sink = IntentSink::new(move |message| {
        if let Outbound::GuiAction(GuiAction::SurfaceAction {
            surface_id,
            offer,
            action_id,
            row_id,
        }) = message
        {
            target
                .borrow_mut()
                .push((*surface_id, *offer, action_id.clone(), *row_id));
        }
        true
    });
    (sink, sent)
}

fn exercise_snapshot_filter() {
    let edits = Rc::new(RefCell::new(Vec::new()));
    let clicks = Rc::new(RefCell::new(Vec::new()));
    let sink = {
        let edits = Rc::clone(&edits);
        let clicks = Rc::clone(&clicks);
        IntentSink::new(move |message| {
            match message {
                Outbound::GuiAction(GuiAction::SurfaceAction {
                    offer,
                    action_id,
                    row_id,
                    ..
                }) => {
                    clicks
                        .borrow_mut()
                        .push((*offer, action_id.clone(), *row_id));
                }
                Outbound::GuiAction(GuiAction::SurfaceActionPayload {
                    offer,
                    action_id,
                    row_id,
                    aux_id,
                    payload,
                    ..
                }) => {
                    edits.borrow_mut().push((
                        *offer,
                        action_id.clone(),
                        *row_id,
                        *aux_id,
                        payload.clone(),
                    ));
                }
                _ => {}
            }
            true
        })
    };
    let mut session = Session::new(SurfaceKind::SnapshotDrawer, sink);
    let widget = session.drawer.widget();
    let editor = gtk::Button::with_label("Editor focus");
    let content = gtk::Box::new(gtk::Orientation::Vertical, 0);
    content.append(&editor);
    content.append(&widget);
    let window = gtk::Window::builder()
        .child(&content)
        .default_width(500)
        .default_height(350)
        .build();
    session.drawer.set_available_height(350);
    window.present();

    let frame = |row_offer, filter_offer: Option<u64>, active| {
        let mut controls = vec![StructuredListControl {
            kind: StructuredListControlKind::Filter,
            action_id: b"set_query".to_vec(),
            accessibility_label: b"Filter snapshot".to_vec(),
            flags: u8::from(active),
            ..Default::default()
        }];
        if let Some(token) = filter_offer {
            controls.push(StructuredListControl {
                kind: StructuredListControlKind::Filter,
                action_id: b"filter_offer".to_vec(),
                value: token.to_string().into_bytes(),
                flags: 2,
                ..Default::default()
            });
        }
        GuiStructuredList {
            surface_id: StructuredListSurface::SnapshotDrawer,
            placement: StructuredListPlacement::Drawer,
            offer: row_offer,
            focused: u8::from(filter_offer.is_some()),
            title: b"Identical list".to_vec(),
            controls,
            replace_rows: 1,
            rows: vec![StructuredListRow {
                id: 1,
                title: b"One".to_vec(),
                ..Default::default()
            }],
            ..Default::default()
        }
    };

    session.show(frame(10, Some(41), false));
    paint(&window);
    editor.grab_focus();
    let entry = snapshot_entry(&widget);
    assert!(!session.drawer.query_entry_focused());
    assert!(entry.grab_focus());
    entry.set_text("x");

    // The publication barrier is the synchronous show call. No editor echo/activation
    // has been delivered, but this is still the very same native filter session.
    session.show(frame(11, Some(41), false));
    assert_eq!(
        snapshot_entry(&widget),
        entry,
        "row replacement remounted the same F"
    );
    assert!(session.drawer.query_entry_focused());
    assert_eq!(entry.text().as_str(), "x");
    entry.set_text("xy");
    let controllers = entry.observe_controllers();
    let navigation = (0..controllers.n_items())
        .filter_map(|i| controllers.item(i))
        .filter_map(|object| object.downcast::<gtk::EventControllerKey>().ok())
        .find(|controller| controller.propagation_phase() == gtk::PropagationPhase::Capture)
        .expect("capturing navigation controller");
    assert!(navigation.emit_by_name::<bool>(
        "key-pressed",
        &[
            &gdk::Key::Down.into_glib(),
            &0u32,
            &gdk::ModifierType::empty()
        ],
    ));
    assert_eq!(
        route_query_entry_key_press(
            &[Rc::clone(&session.drawer)],
            || {
                assert!(editor.grab_focus());
            },
            gdk::Key::Return,
            gdk::ModifierType::empty()
        ),
        Some(glib::Propagation::Stop),
    );

    let first_edits = edits.borrow();
    assert_eq!(
        first_edits.last(),
        Some(&(41, b"set_query".to_vec(), 0, 0, b"xy".to_vec()))
    );
    assert!(first_edits.iter().all(|(offer, _, _, _, _)| *offer == 41));
    drop(first_edits);
    assert!(clicks.borrow().contains(&(11, b"select_next".to_vec(), 0)));
    assert!(
        clicks
            .borrow()
            .contains(&(41, b"finish_filter".to_vec(), 0))
    );

    let mut metadata = frame(11, Some(41), true);
    metadata.replace_rows = 0;
    metadata.rows.clear();
    session.show(metadata.clone());
    assert_eq!(
        snapshot_entry(&widget),
        entry,
        "metadata refresh remounted the same F"
    );
    assert_eq!(entry.text().as_str(), "xy");
    assert!(!session.drawer.query_entry_focused());
    assert!(
        !entry.grab_focus(),
        "late active F reacquired focus after Return"
    );
    let edit_count = edits.borrow().len();
    let click_count = clicks.borrow().len();
    entry.set_text("queued text after Return");
    entry.emit_by_name::<()>("activate", &[]);
    assert_eq!(edits.borrow().len(), edit_count);
    assert_eq!(clicks.borrow().len(), click_count);
    metadata.controls[0].flags = 0;
    metadata.controls[1].value = b"42".to_vec();
    session.show(metadata);
    let replacement = snapshot_entry(&widget);
    assert_ne!(replacement, entry);
    assert!(entry.parent().is_none());
    assert!(!session.drawer.query_entry_focused());
    assert!(
        replacement.text().is_empty(),
        "unaccepted F draft leaked into G"
    );

    assert!(replacement.grab_focus());
    session.show(frame(12, None, false));
    let entry = snapshot_entry(&widget);
    assert_ne!(entry, replacement);
    assert!(!session.drawer.query_entry_focused());
    assert!(!entry.is_sensitive());
    assert!(!entry.grab_focus(), "a blurred field accepted native focus");
    pointer_button(&window, entry.upcast_ref(), "click");
    assert!(!session.drawer.query_entry_focused());

    let mut shown = frame(12, Some(43), false);
    shown.controls[0].value = b"committed query".to_vec();
    session.show(shown.clone());
    assert!(!session.drawer.query_entry_focused());
    assert!(snapshot_entry(&widget).is_sensitive());
    let old_clear = snapshot_clear(&widget);
    let sent = clicks.borrow().len();
    pointer_button(&window, old_clear.upcast_ref(), "mousedown");
    shown.controls[1].value = b"44".to_vec();
    session.show(shown.clone()); // Release at the same position, with no intervening hide.
    let clear = snapshot_clear(&widget);
    let entry = snapshot_entry(&widget);
    assert_ne!(clear, old_clear);
    pointer_button(&window, clear.upcast_ref(), "mouseup");
    assert_eq!(entry.text().as_str(), "committed query");
    assert_eq!(
        clicks.borrow().len(),
        sent,
        "late release cleared replacement G"
    );

    pointer_button(&window, clear.upcast_ref(), "mousedown");
    pointer_button(&window, editor.upcast_ref(), "mouseup");
    assert_eq!(
        clicks.borrow().len(),
        sent,
        "cancelled clear sent an intent"
    );
    assert_eq!(entry.text().as_str(), "committed query");

    pointer_button(&window, clear.upcast_ref(), "click");
    assert_eq!(
        clicks.borrow().last(),
        Some(&(44, b"clear_filter".to_vec(), 0))
    );
    assert!(entry.text().is_empty());

    let mut late = shown.clone();
    late.controls[0].flags = 1;
    session.show(late);
    assert!(!session.drawer.query_entry_focused());
    assert!(
        !entry.grab_focus(),
        "late active F reacquired focus after Clear"
    );
    assert!(entry.text().is_empty());

    shown.controls[1].value = b"45".to_vec();
    session.show(shown.clone());
    let clear = snapshot_clear(&widget);
    let entry = snapshot_entry(&widget);
    paint(&window);
    gtk::Settings::default()
        .unwrap()
        .set_gtk_enable_animations(true);
    let sent = clicks.borrow().len();
    assert!(WidgetExt::activate(&clear));
    assert_eq!(
        clicks.borrow().len(),
        sent,
        "GTK activation must still be pending"
    );

    // Commit G while the native activation timer and a retained text callback
    // still name the F widgets. No application event runs between these steps.
    shown.controls[1].value = b"46".to_vec();
    session.show(shown.clone());
    let live = snapshot_entry(&widget);
    let live_clear = snapshot_clear(&widget);
    assert_ne!(live, entry);
    assert_ne!(live_clear, clear);
    assert!(entry.parent().is_none());
    assert!(clear.parent().is_none());
    assert!(live.grab_focus());
    live.set_text("G draft");
    let edit_count = edits.borrow().len();
    entry.set_text("late native text for F");
    assert_eq!(edits.borrow().len(), edit_count);
    assert_eq!(live.text().as_str(), "G draft");

    // An attached button's own real GTK activation completes after the old one
    // would fire, even if unparenting cancelled the old animation entirely.
    await_activation(&editor);
    assert_eq!(clicks.borrow().len(), sent);
    assert_eq!(live.text().as_str(), "G draft");
    await_activation(&live_clear);
    assert_eq!(
        clicks.borrow().last(),
        Some(&(46, b"clear_filter".to_vec(), 0))
    );
    assert!(live.text().is_empty());

    shown.controls[1].value = b"47".to_vec();
    session.show(shown.clone());
    let live = snapshot_entry(&widget);
    let live_clear = snapshot_clear(&widget);
    assert!(live_clear.grab_focus());
    let sent = clicks.borrow().len();
    await_clicked(&live_clear, || {
        let surface = window
            .surface()
            .and_downcast::<gdk_x11::X11Surface>()
            .expect("native replay display");
        let output = ProcessCommand::new("xdotool")
            .args(["windowfocus", &surface.xid().to_string(), "key", "space"])
            .output()
            .expect("xdotool keyboard activation");
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
    });
    assert_eq!(clicks.borrow().len(), sent + 1);
    assert_eq!(
        clicks.borrow().last(),
        Some(&(47, b"clear_filter".to_vec(), 0))
    );
    assert!(live.text().is_empty());

    shown.offer = 13;
    shown.controls[1].value = b"48".to_vec();
    shown.rows.clear();
    shown.empty = EmptyList {
        title: b"No matches".to_vec(),
        actions: vec![EmptyListAction {
            id: b"clear_filter".to_vec(),
            label: b"Clear query filter".to_vec(),
            ..Default::default()
        }],
        ..Default::default()
    };
    session.show(shown.clone());
    let empty_clear = |widget: &gtk::Widget| {
        let mut labels = Vec::new();
        collect_widgets(
            widget,
            &|child| {
                child
                    .downcast_ref::<gtk::Label>()
                    .is_some_and(|l| l.label() == "Clear query filter")
            },
            &mut labels,
        );
        labels
            .pop()
            .unwrap()
            .ancestor(gtk::Button::static_type())
            .and_downcast::<gtk::Button>()
            .unwrap()
    };
    let old_empty = empty_clear(&widget);
    paint(&window);
    await_activation(&old_empty);
    assert_eq!(
        clicks.borrow().last(),
        Some(&(48, b"clear_filter".to_vec(), 0))
    );
    shown.controls[1].value = b"49".to_vec();
    session.show(shown);
    let sent = clicks.borrow().len();
    old_empty.emit_clicked();
    assert_eq!(
        clicks.borrow().len(),
        sent,
        "old empty action acquired replacement authority"
    );
    paint(&window);
    await_activation(&empty_clear(&widget));
    assert_eq!(
        clicks.borrow().last(),
        Some(&(49, b"clear_filter".to_vec(), 0))
    );
    window.close();
    while glib::MainContext::default().iteration(false) {}
}

fn exercise_snapshot_row_capture() {
    let (sink, sent) = recording_sink();
    let mut session = Session::new(SurfaceKind::SnapshotDrawer, sink);
    let widget = session.drawer.widget();
    let window = gtk::Window::builder()
        .child(&widget)
        .default_width(550)
        .default_height(350)
        .build();
    session.drawer.set_available_height(350);
    window.present();

    let frame = |offer, studio_id, action_id: &[u8], label: &[u8]| {
        let mut rows = vec![
            StructuredListRow {
                id: studio_id,
                title: b"studio".to_vec(),
                actions: vec![StructuredListControl {
                    kind: StructuredListControlKind::RowAction,
                    label: label.to_vec(),
                    action_id: action_id.to_vec(),
                    ..Default::default()
                }],
                ..Default::default()
            },
            StructuredListRow {
                id: 6 - studio_id,
                title: b"build".to_vec(),
                ..Default::default()
            },
        ];
        rows.sort_unstable_by_key(|row| row.id);
        GuiStructuredList {
            surface_id: StructuredListSurface::SnapshotDrawer,
            placement: StructuredListPlacement::Drawer,
            offer,
            focused: 1,
            selected_id: studio_id,
            title: b"Remote Hosts".to_vec(),
            replace_rows: 1,
            rows,
            ..Default::default()
        }
    };

    let capture = |label: &str| {
        paint(&window);
        let mut buttons = Vec::new();
        collect_widgets(
            &widget,
            &|child| {
                child
                    .downcast_ref::<gtk::Button>()
                    .is_some_and(|button| button.label().as_deref() == Some(label))
            },
            &mut buttons,
        );
        assert_eq!(buttons.len(), 1);
        let button = buttons.pop().unwrap().downcast::<gtk::Button>().unwrap();
        await_clicked(&button, || {
            pointer_button(&window, button.upcast_ref(), "click")
        });
    };

    session.show(frame(31, 2, b"opaque-before-reorder", b"Cancel"));
    capture("Cancel");
    // Keep the outbound action in the recording sink until the replacement frame
    // is committed. Publishing a new row cannot rewrite the captured coordinates.
    session.show(frame(32, 4, b"opaque-after-reorder", b"Disconnect"));
    capture("Disconnect");
    assert_eq!(
        *sent.borrow(),
        [
            (8, 31, b"opaque-before-reorder".to_vec(), 2),
            (8, 32, b"opaque-after-reorder".to_vec(), 4),
        ]
    );
    window.close();
}

fn snapshot_entry(root: &gtk::Widget) -> gtk::Entry {
    let mut entries = Vec::new();
    collect_widgets(root, &|child| child.is::<gtk::Entry>(), &mut entries);
    entries.pop().unwrap().downcast::<gtk::Entry>().unwrap()
}

fn snapshot_clear(root: &gtk::Widget) -> gtk::Button {
    let mut buttons = Vec::new();
    collect_widgets(
        root,
        &|child| {
            child
                .downcast_ref::<gtk::Button>()
                .is_some_and(|btn| btn.label().as_deref() == Some("×"))
        },
        &mut buttons,
    );
    buttons.pop().unwrap().downcast::<gtk::Button>().unwrap()
}

fn await_activation(button: &gtk::Button) {
    await_clicked(button, || assert!(WidgetExt::activate(button)));
}

fn await_clicked(button: &gtk::Button, activate: impl FnOnce()) {
    let complete = Rc::new(Cell::new(false));
    let completed = Rc::clone(&complete);
    let handler = button.connect_clicked(move |_| completed.set(true));
    activate();
    let expired = Rc::new(Cell::new(false));
    let deadline = Rc::clone(&expired);
    let watchdog = glib::timeout_add_local_once(Duration::from_secs(3), move || deadline.set(true));
    let context = glib::MainContext::default();
    while !complete.get() && !expired.get() {
        context.iteration(true);
    }
    if !expired.get() {
        watchdog.remove();
    }
    button.disconnect(handler);
    assert!(
        complete.get(),
        "attached GtkButton activation did not complete"
    );
}

fn pointer_button(window: &gtk::Window, target: &gtk::Widget, operation: &str) {
    paint(window);
    let surface = window
        .surface()
        .and_downcast::<gdk_x11::X11Surface>()
        .expect("native replay display");
    let bounds = target
        .compute_bounds(window)
        .expect("allocated pointer target");
    let scale = surface.scale_factor() as f32;
    let x = ((bounds.x() + bounds.width() / 2.0) * scale) as i32;
    let y = ((bounds.y() + bounds.height() / 2.0) * scale) as i32;
    let output = ProcessCommand::new("xdotool")
        .args([
            "mousemove",
            "--window",
            &surface.xid().to_string(),
            &x.to_string(),
            &y.to_string(),
        ])
        .args([operation, "1"])
        .output()
        .expect("xdotool must be installed for native drawer replay");
    assert!(
        output.status.success(),
        "{operation}: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    paint(window);
}

fn exercise_drawers() {
    let (diag_sink, diag_sent) = recording_sink();
    let (qf_sink, qf_sent) = recording_sink();
    let mut diagnostics = Session::new(SurfaceKind::DiagnosticsDrawer, diag_sink);
    let mut quickfix = Session::new(SurfaceKind::QuickfixDrawer, qf_sink);

    let diag_widget = diagnostics.drawer.widget();
    let qf_widget = quickfix.drawer.widget();

    let content = gtk::Box::new(gtk::Orientation::Vertical, 0);
    content.add_css_class("minga-surface");
    content.append(&diag_widget);
    content.append(&qf_widget);

    let window = gtk::Window::builder()
        .child(&content)
        .default_width(960)
        .default_height(640)
        .build();
    let themes = bundled_themes().expect("bundled colors");
    let _stylesheet = Stylesheet::install(&WidgetExt::display(&window), &themes[0].roles);
    diagnostics.drawer.set_available_height(640);
    quickfix.drawer.set_available_height(640);
    window.present();

    let diag_rows = vec![
        StructuredListRow {
            id: 10,
            glyph: StructuredListGlyph::Error,
            tone: StructuredListTone::Error,
            flags: ROW_TINTED | ROW_EDGE_MARK,
            title: b"undefined function foo/0".to_vec(),
            badge: b"expert".to_vec(),
            meta: b"12:4".to_vec(),
            ..StructuredListRow::default()
        },
        StructuredListRow {
            id: 20,
            glyph: StructuredListGlyph::Warning,
            tone: StructuredListTone::Warning,
            flags: ROW_TINTED | ROW_EDGE_MARK,
            title: b"unused variable bar".to_vec(),
            badge: b"elixir".to_vec(),
            meta: b"18:2".to_vec(),
            ..StructuredListRow::default()
        },
    ];
    let diag_focused = GuiStructuredList {
        surface_id: StructuredListSurface::Diagnostics,
        placement: StructuredListPlacement::Drawer,
        offer: 7,
        focused: 1,
        flags: FLAG_REQUIRES_FOCUS_FOR_HIT_TESTING,
        selected_id: 10,
        title: b"Diagnostics".to_vec(),
        hints: vec![StructuredListHint {
            key: b"q".to_vec(),
            label: b"close".to_vec(),
            action_id: b"close".to_vec(),
            accessibility_label: b"Close Diagnostics".to_vec(),
        }],
        replace_rows: 1,
        rows: diag_rows.clone(),
        ..GuiStructuredList::default()
    };

    // 1. Focused Diagnostics row click emits visit with displayed offer and row id.
    diagnostics.show(diag_focused.clone());
    paint(&window);
    assert_eq!(
        row_accessible_label(&diag_rows[0], false),
        "Error, undefined function foo/0, expert, 12:4"
    );
    let diag_buttons = row_buttons(&diag_widget);
    assert_eq!(diag_buttons.len(), 2);
    diag_buttons[1].emit_clicked();
    assert_eq!(diag_sent.take(), vec![(0, 7, b"visit".to_vec(), 20)]);

    // 2. Header close sends row_id = 0.
    hint_button(&diag_widget, "q").emit_clicked();
    assert_eq!(diag_sent.take(), vec![(0, 7, b"close".to_vec(), 0)]);

    // 3. Empty-state recovery action sends row_id = 0.
    diagnostics.show(GuiStructuredList {
        offer: 8,
        empty: EmptyList {
            glyph: Vec::new(),
            title: b"No problems reported.".to_vec(),
            why: b"expert reported no problems.".to_vec(),
            selected: 0,
            actions: vec![EmptyListAction {
                id: b"lsp_restart".to_vec(),
                key: b"r".to_vec(),
                label: b"Restart language server".to_vec(),
            }],
        },
        replace_rows: 1,
        rows: Vec::new(),
        ..diag_focused.clone()
    });
    paint(&window);
    assert_eq!(row_buttons(&diag_widget).len(), 1);
    row_buttons(&diag_widget)[0].emit_clicked();
    assert_eq!(diag_sent.take(), vec![(0, 8, b"lsp_restart".to_vec(), 0)]);

    // 4. Unfocused Diagnostics ignores clicks (both hit-testing and programmatic).
    diagnostics.show(GuiStructuredList {
        offer: 9,
        focused: 0,
        empty: EmptyList::default(),
        replace_rows: 1,
        rows: diag_rows,
        ..diag_focused
    });
    paint(&window);
    assert!(!diag_widget.can_target());
    for button in row_buttons(&diag_widget) {
        button.emit_clicked();
    }
    hint_button(&diag_widget, "q").emit_clicked();
    assert!(diag_sent.borrow().is_empty());

    // Hide diagnostics so Quickfix occupies the full test window height cleanly.
    diagnostics.show(GuiStructuredList {
        surface_id: StructuredListSurface::Diagnostics,
        offer: 0,
        replace_rows: 1,
        ..GuiStructuredList::default()
    });

    // 5. Unfocused Quickfix accepts clicks, and metadata-only updates move selection and
    // current arrow without rebuilding row widgets.
    let qf_rows = vec![
        quickfix_row(1, b"lib/one.ex:1", b"first match"),
        quickfix_row(2, b"lib/two.ex:2", b"second match"),
        quickfix_row(3, b"lib/three.ex:3", b"third match"),
    ];
    let qf_base = GuiStructuredList {
        surface_id: StructuredListSurface::Quickfix,
        placement: StructuredListPlacement::Drawer,
        offer: 12,
        focused: 1,
        flags: FLAG_SELECTION_ONLY_WHEN_FOCUSED | FLAG_SHOW_CURRENT_ARROW,
        selected_id: 1,
        current_id: 1,
        title: b"Quickfix 3".to_vec(),
        hints: vec![StructuredListHint {
            key: b"q".to_vec(),
            label: b"close".to_vec(),
            action_id: b"close".to_vec(),
            accessibility_label: b"Close Quickfix".to_vec(),
        }],
        replace_rows: 1,
        rows: qf_rows.clone(),
        ..GuiStructuredList::default()
    };
    quickfix.show(qf_base.clone());
    paint(&window);
    assert_eq!(
        row_accessible_label(&qf_rows[0], true),
        "lib/one.ex:1, first match, current"
    );
    assert_eq!(
        row_accessible_label(&qf_rows[1], false),
        "lib/two.ex:2, second match"
    );

    let before_buttons = row_buttons(&qf_widget);
    assert_eq!(before_buttons.len(), 3);
    let before_ptrs: Vec<usize> = before_buttons.iter().map(|b| b.as_ptr() as usize).collect();
    assert!(before_buttons[0].has_css_class("minga-structured-list-selected"));
    assert!(before_buttons[0].has_css_class("minga-structured-list-current"));
    assert_eq!(leading_text(&before_buttons[0]), "→");
    assert_eq!(leading_text(&before_buttons[1]), "");

    quickfix.show(GuiStructuredList {
        selected_id: 2,
        current_id: 3,
        replace_rows: 0,
        rows: Vec::new(),
        ..qf_base.clone()
    });
    paint(&window);

    let after_buttons = row_buttons(&qf_widget);
    let after_ptrs: Vec<usize> = after_buttons.iter().map(|b| b.as_ptr() as usize).collect();
    assert_eq!(
        after_ptrs, before_ptrs,
        "metadata-only update must not rebuild row widgets"
    );
    assert!(!after_buttons[0].has_css_class("minga-structured-list-selected"));
    assert!(after_buttons[1].has_css_class("minga-structured-list-selected"));
    assert!(!after_buttons[0].has_css_class("minga-structured-list-current"));
    assert!(after_buttons[2].has_css_class("minga-structured-list-current"));
    assert_eq!(leading_text(&after_buttons[0]), "");
    assert_eq!(leading_text(&after_buttons[2]), "→");

    // Unfocused Quickfix accepts both row and header clicks.
    quickfix.show(GuiStructuredList {
        focused: 0,
        selected_id: 2,
        current_id: 3,
        replace_rows: 0,
        rows: Vec::new(),
        ..qf_base.clone()
    });
    paint(&window);
    assert!(qf_widget.can_target());
    let unfocused_buttons = row_buttons(&qf_widget);
    assert!(!unfocused_buttons[1].has_css_class("minga-structured-list-selected"));
    unfocused_buttons[0].emit_clicked();
    hint_button(&qf_widget, "q").emit_clicked();
    assert_eq!(
        qf_sent.take(),
        vec![(1, 12, b"visit".to_vec(), 1), (1, 12, b"close".to_vec(), 0),]
    );

    // 6. Large list (10,000 rows) creates a bounded number of row widgets.
    let large_rows: Vec<StructuredListRow> = (1..=10_000u64)
        .map(|id| {
            quickfix_row(
                id,
                format!("lib/file_{id}.ex:{id}").as_bytes(),
                format!("match line {id}").as_bytes(),
            )
        })
        .collect();
    let large = GuiStructuredList {
        offer: 99,
        selected_id: 1,
        current_id: 1,
        title: b"Quickfix 10000".to_vec(),
        replace_rows: 1,
        rows: large_rows,
        ..qf_base
    };
    quickfix.show(large.clone());
    paint(&window);

    let initial_count = row_buttons(&qf_widget).len();
    assert!(
        initial_count > 0 && initial_count < 100,
        "expected bounded row widgets for 10,000 rows, got {initial_count}"
    );

    quickfix.show(GuiStructuredList {
        selected_id: 2,
        current_id: 2,
        replace_rows: 0,
        rows: Vec::new(),
        ..large
    });
    paint(&window);

    let moved_count = row_buttons(&qf_widget).len();
    assert!(
        moved_count > 0 && moved_count < 100,
        "expected bounded row widgets after selection move, got {moved_count}"
    );

    // 7. Secondary-click (button 3) on a drawer row emits surface_action "act_menu"
    // without blocking primary click ("visit").
    qf_sent.borrow_mut().clear();
    let mut containers = Vec::new();
    collect_widgets(
        &qf_widget,
        &|w| w.has_css_class("minga-structured-list-row-container"),
        &mut containers,
    );
    let first_container = containers.first().expect("quickfix row container");
    let controllers = first_container.observe_controllers();
    let secondary = (0..controllers.n_items())
        .filter_map(|i| controllers.item(i))
        .filter_map(|o| o.downcast::<gtk::GestureClick>().ok())
        .find(|g| g.button() == gdk::BUTTON_SECONDARY)
        .expect("drawer row has secondary click gesture");
    secondary.emit_by_name::<()>("pressed", &[&1i32, &12.0f64, &12.0f64]);
    let first_btn = row_buttons(&qf_widget)
        .into_iter()
        .next()
        .expect("row button");
    first_btn.emit_clicked();
    assert_eq!(
        qf_sent.borrow().as_slice(),
        &[
            (
                StructuredListSurface::Quickfix.to_wire(),
                99,
                b"act_menu".to_vec(),
                1
            ),
            (
                StructuredListSurface::Quickfix.to_wire(),
                99,
                b"visit".to_vec(),
                1
            ),
        ]
    );

    window.close();
}

fn quickfix_row(id: u64, title: &[u8], subtitle: &[u8]) -> StructuredListRow {
    StructuredListRow {
        id,
        glyph: StructuredListGlyph::None,
        tone: StructuredListTone::Accent,
        flags: ROW_TITLE_ACCENT | ROW_TITLE_TRUNCATE_HEAD,
        title: title.to_vec(),
        subtitle: subtitle.to_vec(),
        ..StructuredListRow::default()
    }
}

fn collect_widgets(
    widget: &gtk::Widget,
    matches: &impl Fn(&gtk::Widget) -> bool,
    out: &mut Vec<gtk::Widget>,
) {
    if !widget.is_visible() || !widget.is_child_visible() {
        return;
    }
    if matches(widget) {
        out.push(widget.clone());
    }
    let mut child = widget.first_child();
    while let Some(current) = child {
        collect_widgets(&current, matches, out);
        child = current.next_sibling();
    }
}

fn row_buttons(root: &gtk::Widget) -> Vec<gtk::Button> {
    let mut found = Vec::new();
    collect_widgets(
        root,
        &|widget| widget.is::<gtk::Button>() && widget.has_css_class("minga-structured-list-row"),
        &mut found,
    );
    found
        .into_iter()
        .map(|w| w.downcast::<gtk::Button>().expect("row button"))
        .collect()
}

fn hint_button(root: &gtk::Widget, key: &str) -> gtk::Button {
    let mut found = Vec::new();
    collect_widgets(
        root,
        &|widget| {
            widget
                .downcast_ref::<gtk::Label>()
                .is_some_and(|label| label.label() == key)
        },
        &mut found,
    );
    found
        .into_iter()
        .find_map(|label| label.ancestor(gtk::Button::static_type()))
        .and_downcast::<gtk::Button>()
        .unwrap_or_else(|| panic!("no hint button for {key:?}"))
}

fn leading_text(button: &gtk::Button) -> String {
    button
        .first_child()
        .and_then(|line| line.first_child())
        .and_downcast::<gtk::Label>()
        .map(|label| label.label().to_string())
        .unwrap_or_default()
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
