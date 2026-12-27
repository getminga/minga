//! Exercises Diagnostics and Quickfix `StructuredListDrawer` frames on a private X11 display.

#[path = "support/xserver.rs"]
mod xserver;

use std::cell::{Cell, RefCell};
use std::process::Command as ProcessCommand;
use std::rc::Rc;
use std::time::{Duration, Instant};

use gtk::prelude::*;
use gtk::{gdk, glib};
use gtk4 as gtk;
use minga_gtk::style::{Stylesheet, bundled_themes};
use minga_gtk::surface::drawers::{StructuredListDrawer, row_accessible_label};
use minga_gtk::surface::{Chrome, IntentSink, Presented, Surface, SurfaceKind};
use minga_model::{Frame, FrameEnd, Model, Status};
use minga_reference::build::theme;
use minga_reference::frame::Frame as ReferenceFrame;
use minga_wire::Command;
use minga_wire::generated::enums::{
    StructuredListGlyph, StructuredListPlacement, StructuredListSurface, StructuredListTone,
};
use minga_wire::generated::messages::{
    EmptyList, EmptyListAction, GuiStructuredList, StructuredListHint, StructuredListRow,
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
        commands.push(Command::GuiStructuredList(list));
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
