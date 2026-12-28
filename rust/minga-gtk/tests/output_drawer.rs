//! Exercises committed Messages, Warnings, and Install Output `StructuredListDrawer` frames through native GTK controls on a private display.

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
use minga_gtk::surface::drawers::StructuredListDrawer;
use minga_gtk::surface::{Chrome, IntentSink, Presented, Surface, SurfaceKind};
use minga_model::{Frame, FrameEnd, Model, Status};
use minga_reference::build::theme;
use minga_reference::frame::Frame as ReferenceFrame;
use minga_wire::Command;
use minga_wire::generated::enums::{
    StructuredListControlKind, StructuredListGlyph, StructuredListPlacement, StructuredListStatus,
    StructuredListSurface, StructuredListTone,
};
use minga_wire::generated::messages::{
    GuiStructuredList, StructuredListControl, StructuredListRow,
};
use minga_wire::outbound::{GuiAction, Outbound};

const CHILD: &str = "MINGA_OUTPUT_DRAWER_TEST_CHILD";
const CAPTURE_DIR: &str = "MINGA_CAPTURE_DIR";
const OFFER: u64 = 71;
const VIEWPORT_REPLAY: &str = include_str!("../../../test/fixtures/output_drawer_viewport.tsv");
const REPLAY_ROW_PREFIX: &str = "Viewport replay row #";

const FLAG_SELECTION_ONLY_WHEN_FOCUSED: u8 = 0x02;
const FLAG_FOLLOW: u8 = 0x08;
const FLAG_RESIZABLE: u8 = 0x10;
const FLAG_CONTIGUOUS_IDS: u8 = 0x20;
const FLAG_SELECTABLE_TEXT: u8 = 0x40;
const FLAG_FILTERS_CHANGED: u8 = 0x80;
const ROW_TINTED: u8 = 0x04;
const ROW_EDGE_MARK: u8 = 0x08;
const ROW_ACTIONABLE: u8 = 0x10;
const CONTROL_ACTIVE: u8 = 0x01;

fn main() {
    if let Ok(private_display) = std::env::var(CHILD) {
        gtk::init().expect("private GTK display");
        gtk::Settings::default()
            .expect("GTK settings")
            .set_gtk_enable_animations(false);
        exercise_drawer();
        exercise_install_output();
        exercise_viewport_replay(&private_display);
        return;
    }
    let server = xserver::XServer::start();
    let output = ProcessCommand::new(std::env::current_exe().expect("test binary"))
        .env(CHILD, &server.display)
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
    drawer: Rc<StructuredListDrawer>,
    frame_seq: u32,
}

impl Session {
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
        self.chrome = staged.expect("drawer frame committed").chrome;
        self.drawer.present(Presented {
            committed: self.model.committed(),
            chrome: &self.chrome,
        });
    }
}

fn output_controls(
    level_label: &[u8],
    subsystem_label: &[u8],
    query: &[u8],
    filters_changed: bool,
    follow: bool,
    title: &[u8],
) -> Vec<StructuredListControl> {
    let mut controls = vec![
        StructuredListControl {
            kind: StructuredListControlKind::Filter,
            key: b"l".to_vec(),
            label: b"Levels".to_vec(),
            value: level_label.to_vec(),
            action_id: b"open_levels".to_vec(),
            accessibility_label: b"Levels".to_vec(),
            ..StructuredListControl::default()
        },
        StructuredListControl {
            kind: StructuredListControlKind::Filter,
            key: b"s".to_vec(),
            label: b"Sources".to_vec(),
            value: subsystem_label.to_vec(),
            action_id: b"open_subsystems".to_vec(),
            accessibility_label: b"Sources".to_vec(),
            ..StructuredListControl::default()
        },
        StructuredListControl {
            kind: StructuredListControlKind::Filter,
            key: b"/".to_vec(),
            label: b"Search".to_vec(),
            value: query.to_vec(),
            action_id: b"open_query".to_vec(),
            accessibility_label: b"Search messages".to_vec(),
            ..StructuredListControl::default()
        },
    ];
    if filters_changed {
        controls.push(StructuredListControl {
            kind: StructuredListControlKind::Toolbar,
            key: b"r".to_vec(),
            label: b"Reset filters".to_vec(),
            action_id: b"reset_filters".to_vec(),
            accessibility_label: b"Reset filters".to_vec(),
            ..StructuredListControl::default()
        });
    }
    controls.push(StructuredListControl {
        kind: StructuredListControlKind::Toolbar,
        key: b"G".to_vec(),
        label: if follow {
            b"Following".as_slice()
        } else {
            b"Latest".as_slice()
        }
        .to_vec(),
        action_id: b"follow_latest".to_vec(),
        accessibility_label: if follow {
            b"Following the latest output".as_slice()
        } else {
            b"Jump to latest output".as_slice()
        }
        .to_vec(),
        flags: if follow { 0 } else { CONTROL_ACTIVE },
        ..StructuredListControl::default()
    });
    controls.push(StructuredListControl {
        kind: StructuredListControlKind::Toolbar,
        key: b"q".to_vec(),
        label: b"Close".to_vec(),
        action_id: b"close".to_vec(),
        accessibility_label: [b"Close ".as_slice(), title].concat(),
        ..StructuredListControl::default()
    });
    controls
}

fn exercise_drawer() {
    let sent = Rc::new(RefCell::new(Vec::<(u8, u64, Vec<u8>, u64)>::new()));
    let expected_offer = Rc::new(Cell::new(OFFER));
    let active_offer = Rc::clone(&expected_offer);
    let target = Rc::clone(&sent);
    let sink = IntentSink::new(move |message| {
        if let Outbound::GuiAction(GuiAction::SurfaceAction {
            surface_id,
            offer,
            action_id,
            row_id,
        }) = message
        {
            assert_eq!(
                (*surface_id, *offer),
                (StructuredListSurface::Output.to_wire(), active_offer.get())
            );
            target
                .borrow_mut()
                .push((*surface_id, *offer, action_id.clone(), *row_id));
        }
        true
    });
    let drawer = Rc::new(StructuredListDrawer::new(SurfaceKind::OutputDrawer, sink));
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

    let messages = GuiStructuredList {
        surface_id: StructuredListSurface::Output,
        placement: StructuredListPlacement::Drawer,
        offer: OFFER,
        focused: 1,
        flags: FLAG_RESIZABLE | FLAG_SELECTABLE_TEXT,
        height_percent: 40,
        selected_id: 33,
        anchor_id: 31,
        title: b"Messages".to_vec(),
        controls: output_controls(
            b"Info and up",
            b"All sources",
            b"",
            false,
            false,
            b"Messages",
        ),
        replace_rows: 1,
        first_retained_id: 31,
        rows: vec![
            out_row(31, StructuredListGlyph::Info, b"Editor ready", b"", false),
            out_row(
                32,
                StructuredListGlyph::Warning,
                b"Language server restarting",
                b"",
                false,
            ),
            out_row(
                33,
                StructuredListGlyph::Error,
                b"Save failed",
                b"  output_test.ex:12: save/1\n  output_test.ex:4: run/0",
                true,
            ),
        ],
        ..GuiStructuredList::default()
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
    let sid = StructuredListSurface::Output.to_wire();
    for (key, action) in [
        ("l", b"open_levels".as_slice()),
        ("s", b"open_subsystems".as_slice()),
        ("/", b"open_query".as_slice()),
        ("G", b"follow_latest".as_slice()),
    ] {
        control(&drawer_widget, key).emit_clicked();
        assert_eq!(sent.take(), [(sid, OFFER, action.to_vec(), 0)]);
    }
    embedded_nul_preserves_message_and_trace_suffix(&mut session, &window, &messages);
    control(&drawer_widget, "Save failed").emit_clicked();
    assert_eq!(sent.take(), [(sid, OFFER, b"select".to_vec(), 33)]);
    let visit = find_widget(&drawer_widget, &|widget| {
        widget.is::<gtk::Button>()
            && widget.tooltip_text().as_deref() == Some("Open where this came from (Enter)")
    })
    .and_downcast::<gtk::Button>()
    .expect("source-bearing row has a source button");
    visit.emit_clicked();
    assert_eq!(sent.take(), [(sid, OFFER, b"visit".to_vec(), 33)]);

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

    let appended = GuiStructuredList {
        replace_rows: 2,
        first_retained_id: 32,
        rows: vec![out_row(
            34,
            StructuredListGlyph::Info,
            b"Output arrived after the error",
            b"",
            false,
        )],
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

    let empty = GuiStructuredList {
        title: b"Warnings".to_vec(),
        flags: FLAG_RESIZABLE | FLAG_SELECTABLE_TEXT | FLAG_FILTERS_CHANGED,
        controls: output_controls(
            b"Warnings and errors",
            b"All sources",
            b"not in this log",
            true,
            false,
            b"Warnings",
        ),
        rows: vec![],
        selected_id: 0,
        anchor_id: 0,
        replace_rows: 1,
        ..messages.clone()
    };
    session.show(empty);
    paint(&window);
    assert!(label_within(&drawer_widget, "No matching messages").is_some());
    assert!(label_within(&drawer_widget, "Save failed").is_none());
    control(&drawer_widget, "r").emit_clicked();
    assert_eq!(sent.take(), [(sid, OFFER, b"reset_filters".to_vec(), 0)]);
    control(&drawer_widget, "q").emit_clicked();
    assert_eq!(sent.take(), [(sid, OFFER, b"close".to_vec(), 0)]);
    assert!(
        drawer_widget.is_visible(),
        "a click cannot close an uncommitted drawer"
    );
    session.show(GuiStructuredList {
        surface_id: StructuredListSurface::Output,
        placement: StructuredListPlacement::Drawer,
        offer: 0,
        replace_rows: 1,
        ..GuiStructuredList::default()
    });
    assert!(!drawer_widget.is_visible());

    let reopened = GuiStructuredList {
        title: b"Messages".to_vec(),
        offer: OFFER + 1,
        flags: FLAG_RESIZABLE | FLAG_SELECTABLE_TEXT,
        selected_id: 1,
        anchor_id: 0,
        rows: std::iter::once(out_row(
            1,
            StructuredListGlyph::Error,
            b"Error from notification",
            b"",
            false,
        ))
        .chain(
            (2..=90)
                .map(|id| out_row(id, StructuredListGlyph::Info, b"Newer messages", b"", false)),
        )
        .collect(),
        first_retained_id: 1,
        replace_rows: 1,
        ..messages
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

fn exercise_install_output() {
    let sent = Rc::new(RefCell::new(Vec::<(u8, u64, Vec<u8>, u64)>::new()));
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
    let drawer = Rc::new(StructuredListDrawer::new(
        SurfaceKind::InstallOutputDrawer,
        sink,
    ));
    let drawer_widget = drawer.widget();
    let mut session = Session {
        model: Model::default(),
        chrome: Chrome::default(),
        drawer,
        frame_seq: 0,
    };
    let window = gtk::Window::builder()
        .child(&drawer_widget)
        .default_width(800)
        .default_height(400)
        .build();
    let themes = bundled_themes().expect("bundled colors");
    let _stylesheet = Stylesheet::install(&WidgetExt::display(&window), &themes[0].roles);
    session.drawer.set_available_height(400);
    window.present();

    let sid = StructuredListSurface::InstallOutput.to_wire();
    let failed = GuiStructuredList {
        surface_id: StructuredListSurface::InstallOutput,
        placement: StructuredListPlacement::Drawer,
        offer: 5,
        focused: 1,
        flags: FLAG_SELECTION_ONLY_WHEN_FOCUSED | FLAG_CONTIGUOUS_IDS,
        status: StructuredListStatus::Error,
        status_label: b"Failed".to_vec(),
        selected_id: 2,
        marked_id: 2,
        title: b"demo_ext".to_vec(),
        footer_caption: b"install output".to_vec(),
        controls: vec![
            StructuredListControl {
                kind: StructuredListControlKind::Footer,
                key: b"r".to_vec(),
                label: b"retry".to_vec(),
                action_id: b"retry".to_vec(),
                accessibility_label: b"Retry the install".to_vec(),
                ..StructuredListControl::default()
            },
            StructuredListControl {
                kind: StructuredListControlKind::Footer,
                key: b"q".to_vec(),
                label: b"close".to_vec(),
                action_id: b"close".to_vec(),
                accessibility_label: b"Close install output".to_vec(),
                ..StructuredListControl::default()
            },
        ],
        replace_rows: 1,
        first_retained_id: 1,
        rows: vec![
            StructuredListRow {
                id: 1,
                title: b"Compiling demo_ext".to_vec(),
                ..StructuredListRow::default()
            },
            StructuredListRow {
                id: 2,
                title: b"error: boom".to_vec(),
                ..StructuredListRow::default()
            },
        ],
        ..GuiStructuredList::default()
    };
    session.show(failed);
    paint(&window);
    assert!(label_within(&drawer_widget, "demo_ext").is_some());
    assert!(label_within(&drawer_widget, "Failed").is_some());
    assert!(label_within(&drawer_widget, "install output").is_some());
    control(&drawer_widget, "error: boom").emit_clicked();
    assert_eq!(sent.take(), [(sid, 5, b"select".to_vec(), 2)]);
    control(&drawer_widget, "retry").emit_clicked();
    assert_eq!(sent.take(), [(sid, 5, b"retry".to_vec(), 0)]);
    control(&drawer_widget, "close").emit_clicked();
    assert_eq!(sent.take(), [(sid, 5, b"close".to_vec(), 0)]);
    window.close();
}

#[derive(Debug, Default)]
struct ViewportReports {
    scroll_away: Option<(u64, u32)>,
    observed: Option<(u64, u32)>,
}

fn exercise_viewport_replay(private_display: &str) {
    let reports = Rc::new(RefCell::new(ViewportReports::default()));
    let target = Rc::clone(&reports);
    let sink = IntentSink::new(move |message| {
        if let Outbound::GuiAction(GuiAction::SurfaceActionPayload {
            surface_id,
            offer,
            action_id,
            row_id,
            aux_id,
            payload,
        }) = message
            && matches!(action_id.as_slice(), b"scroll_away" | b"observe_viewport")
        {
            assert_eq!(
                (*surface_id, *offer),
                (StructuredListSurface::Output.to_wire(), OFFER)
            );
            assert!(payload.is_empty());
            let counter = u32::try_from(*aux_id).expect("viewport payload carries a u32 counter");
            let mut reports = target.borrow_mut();
            if action_id == b"scroll_away" {
                let previous = reports.scroll_away.map_or(0, |(_, sequence)| sequence);
                assert!(counter > previous, "native scroll sequence did not advance");
                reports.scroll_away = Some((*row_id, counter));
            } else {
                reports.observed = Some((*row_id, counter));
            }
        }
        true
    });
    let drawer = Rc::new(StructuredListDrawer::new(SurfaceKind::OutputDrawer, sink));
    let drawer_widget = drawer.widget();
    let mut session = Session {
        model: Model::default(),
        chrome: Chrome::default(),
        drawer,
        frame_seq: 0,
    };
    let window = gtk::Window::builder()
        .child(&drawer_widget)
        .decorated(false)
        .default_width(800)
        .default_height(360)
        .build();
    let themes = bundled_themes().expect("bundled colors");
    let _stylesheet = Stylesheet::install(&WidgetExt::display(&window), &themes[0].roles);
    session.drawer.set_available_height(360);
    window.present();

    let list_view = || {
        find_widget(&drawer_widget, &|widget| widget.is::<gtk::ListView>())
            .and_downcast::<gtk::ListView>()
            .expect("replay output list")
    };
    let mut generation = 0;
    let mut acknowledged = 0;
    let mut prior_scroll_sequence = None;
    for line in VIEWPORT_REPLAY.lines() {
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        let columns: Vec<_> = line.split('\t').collect();
        let previous_motion = reports.borrow().scroll_away;
        let (label, edge, row_id) = match columns.as_slice() {
            [
                "frame",
                label,
                replace,
                retained,
                first,
                last,
                follow,
                resume,
                ack,
                edge,
                row,
            ] => {
                let follow = match *follow {
                    "0" => false,
                    "1" => true,
                    _ => panic!("{label}: invalid follow flag {follow:?}"),
                };
                let first: u64 = first.parse().expect("first new row ID");
                let last = last.parse().expect("last new row ID");
                let scroll_sequence = match *ack {
                    "zero" => 0,
                    "prior" => prior_scroll_sequence.expect("previous native scroll-away sequence"),
                    "latest" => {
                        previous_motion
                            .expect("native scroll-away before acknowledgment")
                            .1
                    }
                    _ => panic!("{label}: invalid acknowledgment {ack:?}"),
                };
                assert!(
                    scroll_sequence >= acknowledged,
                    "{label}: acknowledgment regressed"
                );
                acknowledged = scroll_sequence;
                generation = resume.parse().expect("resume generation");
                session.show(GuiStructuredList {
                    surface_id: StructuredListSurface::Output,
                    placement: StructuredListPlacement::Drawer,
                    offer: OFFER,
                    focused: 1,
                    flags: FLAG_RESIZABLE
                        | FLAG_SELECTABLE_TEXT
                        | if follow { FLAG_FOLLOW } else { 0 },
                    height_percent: 40,
                    title: b"Messages".to_vec(),
                    controls: output_controls(
                        b"Info and up",
                        b"All sources",
                        b"",
                        false,
                        follow,
                        b"Messages",
                    ),
                    replace_rows: replace.parse().expect("row update kind"),
                    first_retained_id: retained.parse().expect("first retained row ID"),
                    resume_generation: generation,
                    scroll_sequence,
                    rows: (first..=last)
                        .filter(|&id| id != 0)
                        .map(|id| StructuredListRow {
                            id,
                            glyph: StructuredListGlyph::Info,
                            title: format!("{REPLAY_ROW_PREFIX}{id}").into_bytes(),
                            ..StructuredListRow::default()
                        })
                        .collect(),
                    ..GuiStructuredList::default()
                });
                (
                    *label,
                    *edge,
                    row.parse().expect("expected viewport row ID"),
                )
            }
            ["hold", label, row] => {
                prior_scroll_sequence = previous_motion.map(|(_, sequence)| sequence);
                wheel_to_oldest(&window, &list_view(), private_display);
                (*label, "top", row.parse().expect("expected held row ID"))
            }
            _ => panic!("invalid viewport replay step: {line:?}"),
        };
        assert_replay_viewport(
            &window,
            &list_view(),
            &reports,
            label,
            (edge, row_id),
            generation,
        );
        let motion = reports.borrow().scroll_away;
        if columns[0] == "hold" {
            assert_ne!(
                motion, previous_motion,
                "{label}: native wheel motion emitted no new scroll_away"
            );
            assert_eq!(
                motion.map(|(held, _)| held),
                Some(row_id),
                "{label}: wrong native held row"
            );
        } else {
            assert_eq!(
                motion, previous_motion,
                "{label}: a committed frame emitted scroll_away without wheel input"
            );
        }
    }
    window.close();
}

fn wheel_to_oldest(window: &gtk::Window, list: &gtk::ListView, private_display: &str) {
    let surface = window
        .surface()
        .and_downcast::<gdk_x11::X11Surface>()
        .expect("replay window on private X11 display");
    let bounds = list.compute_bounds(window).expect("allocated output list");
    let scale = surface.scale_factor() as f32;
    let x = ((bounds.x() + bounds.width() / 2.0) * scale) as i32;
    let y = ((bounds.y() + bounds.height() / 2.0) * scale) as i32;
    let output = ProcessCommand::new("xdotool")
        .env("DISPLAY", private_display)
        .args([
            "mousemove",
            "--window",
            &surface.xid().to_string(),
            &x.to_string(),
            &y.to_string(),
        ])
        .args(["click", "--repeat", "30", "--delay", "0", "4"])
        .output()
        .expect("xdotool must be installed for native viewport replay");
    assert!(
        output.status.success(),
        "xdotool wheel input: {}",
        String::from_utf8_lossy(&output.stderr)
    );
}

fn assert_replay_viewport(
    window: &gtk::Window,
    list: &gtk::ListView,
    reports: &RefCell<ViewportReports>,
    label: &str,
    (edge, row_id): (&str, u64),
    generation: u32,
) {
    let adjustment = list.vadjustment().expect("native list adjustment");
    for attempt in 1..=4 {
        paint(window);
        let visible = laid_out_replay_rows(list);
        let at_end = adjustment.value() + adjustment.page_size() >= adjustment.upper() - 1.0;
        let reports = reports.borrow();
        if let Some((first, last)) = visible
            && match edge {
                "top" => {
                    !at_end && first == row_id && reports.observed == Some((row_id, generation))
                }
                "held" => {
                    !at_end
                        && (first..=last).contains(&row_id)
                        && reports.observed == Some((row_id, generation))
                }
                "bottom" => {
                    at_end && last == row_id && reports.observed == Some((first, generation))
                }
                _ => panic!("{label}: invalid viewport edge {edge:?}"),
            }
        {
            return;
        }
        assert!(
            attempt < 4,
            "{label}: expected {edge} row {row_id} at generation {generation}; visible={visible:?}, at_end={at_end}, {reports:?}",
        );
    }
}

fn laid_out_replay_rows(list: &gtk::ListView) -> Option<(u64, u64)> {
    let mut ids =
        std::iter::successors(list.first_child(), gtk::Widget::next_sibling).filter_map(|row| {
            let bounds = row
                .is_mapped()
                .then(|| row.compute_bounds(list))
                .flatten()?;
            if bounds.height() <= 0.0
                || bounds.y() >= list.height() as f32
                || bounds.y() + bounds.height() <= 0.0
            {
                return None;
            }
            let label = find_widget(&row, &|widget| {
                widget
                    .downcast_ref::<gtk::Label>()
                    .is_some_and(|label| label.label().starts_with(REPLAY_ROW_PREFIX))
            })
            .and_downcast::<gtk::Label>()?;
            Some(
                label
                    .label()
                    .strip_prefix(REPLAY_ROW_PREFIX)?
                    .parse::<u64>()
                    .expect("replay row ID"),
            )
        });
    let first = ids.next()?;
    Some(ids.fold((first, first), |(min, max), id| (min.min(id), max.max(id))))
}

fn embedded_nul_preserves_message_and_trace_suffix(
    session: &mut Session,
    window: &gtk::Window,
    messages: &GuiStructuredList,
) {
    let mut with_nul = messages.clone();
    with_nul.rows[2].title = b"Save failed\0permission denied".to_vec();
    with_nul.rows[2].subtitle = b"  stack trace\0: save/1".to_vec();
    session.show(with_nul);
    paint(window);
    let root = session.drawer.widget();
    assert!(label_within(&root, "Save failed\u{FFFD}permission denied").is_some());
    assert!(label_within(&root, "stack trace\u{FFFD}: save/1").is_some());
    session.show(messages.clone());
    paint(window);
}

fn out_row(
    id: u64,
    glyph: StructuredListGlyph,
    title: &[u8],
    subtitle: &[u8],
    actionable: bool,
) -> StructuredListRow {
    let tone = match glyph {
        StructuredListGlyph::Warning => StructuredListTone::Warning,
        StructuredListGlyph::Error => StructuredListTone::Error,
        _ => StructuredListTone::None,
    };
    let mut flags = match glyph {
        StructuredListGlyph::Warning | StructuredListGlyph::Error => ROW_TINTED | ROW_EDGE_MARK,
        _ => 0,
    };
    if actionable {
        flags |= ROW_ACTIONABLE;
    }
    StructuredListRow {
        id,
        glyph,
        tone,
        flags,
        title: title.to_vec(),
        subtitle: subtitle.to_vec(),
        badge: b"Editor".to_vec(),
        meta: b"10:00:01".to_vec(),
        ..StructuredListRow::default()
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
