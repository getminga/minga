//! Exercises dismissal against committed popup frames on a private GTK display.

#[path = "support/xserver.rs"]
mod xserver;

use std::cell::{Cell, RefCell};
use std::process::Command as ProcessCommand;
use std::rc::Rc;
use std::time::{Duration, Instant};

use gtk::prelude::*;
use gtk4 as gtk;
use minga_gtk::style::metrics::spacing;
use minga_gtk::style::{Stylesheet, bundled_themes};
use minga_gtk::surface::drawers::StructuredListDrawer;
use minga_gtk::surface::notifications::{NotificationStack, anchor_stack};
use minga_gtk::surface::popups::Popup;
use minga_gtk::surface::tasks_drawer::TasksDrawer;
use minga_gtk::surface::{Chrome, IntentSink, Presented, Surface, SurfaceKind};
use minga_model::{Frame, FrameEnd, Model, Status};
use minga_reference::build::theme;
use minga_reference::frame::Frame as ReferenceFrame;
use minga_wire::Command;
use minga_wire::generated::enums::{
    NotificationLevel, PopoverBlockKind, PopoverCardSurface, PopoverPlacement,
    StructuredListPlacement, StructuredListSurface,
};
use minga_wire::generated::messages::{
    GuiNotifications, GuiPopoverCard, GuiStructuredList, GuiTasksDrawer, NotificationCard,
    NotificationCardAction, PopoverBlock,
};
use minga_wire::outbound::{GuiAction, Outbound};

const CHILD: &str = "MINGA_POPUPS_TEST_CHILD";

fn main() {
    if std::env::var_os(CHILD).is_some() {
        gtk::init().expect("private GTK display");
        gtk::Settings::default()
            .expect("GTK settings")
            .set_gtk_enable_animations(false);
        dismissal_waits_for_the_committed_frame();
        return;
    }
    let server = xserver::XServer::start();
    let output = ProcessCommand::new(std::env::current_exe().expect("test binary"))
        .env(CHILD, "1")
        .env("DISPLAY", &server.display)
        .env("GDK_BACKEND", "x11")
        .env("GSK_RENDERER", "cairo")
        .env("GDK_DISABLE", "gl,vulkan")
        .env_remove("WAYLAND_DISPLAY")
        .output()
        .expect("GTK test process runs");
    assert!(
        output.status.success(),
        "GTK popup test failed:\n{}",
        String::from_utf8_lossy(&output.stderr)
    );
    println!("test popups ... ok");
}

fn dismissal_waits_for_the_committed_frame() {
    let _stylesheet = Stylesheet::install(
        &gtk::gdk::Display::default().expect("private display"),
        &bundled_themes().expect("bundled themes")[1].roles,
    );
    let actions = Rc::new(RefCell::new(Vec::new()));
    let sink = IntentSink::new({
        let actions = Rc::clone(&actions);
        move |message| {
            let Outbound::GuiAction(action) = message else {
                panic!("unexpected message: {message:?}");
            };
            if !matches!(
                action,
                GuiAction::SurfaceActionPayload { ref action_id, .. }
                    if action_id == b"observe_viewport"
            ) {
                actions.borrow_mut().push(action.clone());
            }
            true
        }
    });
    let notices = NotificationStack::new(sink.clone());
    let float = Popup::new(SurfaceKind::FloatPopup, sink.clone());
    let diagnostics = Rc::new(StructuredListDrawer::new(
        SurfaceKind::DiagnosticsDrawer,
        sink.clone(),
    ));
    let messages = Rc::new(StructuredListDrawer::new(
        SurfaceKind::OutputDrawer,
        sink.clone(),
    ));
    let tasks = TasksDrawer::new(sink);
    let notices_widget = notices.widget();
    let float_widget = float.widget();
    let diagnostics_widget = diagnostics.widget();
    let messages_widget = messages.widget();
    let tasks_widget = tasks.widget();
    let window = gtk::Window::builder()
        .default_width(340)
        .default_height(440)
        .build();
    let overlay = gtk::Overlay::builder().vexpand(true).build();
    let editor = gtk::Box::new(gtk::Orientation::Vertical, 0);
    let entry = gtk::Entry::new();
    editor.append(&entry);
    overlay.set_child(Some(&editor));
    float_widget.set_halign(gtk::Align::Center);
    float_widget.set_valign(gtk::Align::Start);
    overlay.add_overlay(&float_widget);
    overlay.add_overlay(&notices_widget);
    anchor_stack(&overlay, &notices_widget, Vec::new());
    let drawers = gtk::Box::new(gtk::Orientation::Vertical, 0);
    drawers.append(&diagnostics_widget);
    drawers.append(&tasks_widget);
    drawers.append(&messages_widget);
    let split = gtk::Box::new(gtk::Orientation::Vertical, 0);
    split.append(&overlay);
    split.append(&drawers);
    window.set_child(Some(&split));
    window.present();
    entry.grab_focus();
    let mut model = Model::default();
    let mut chrome = Chrome::default();
    let mut present = |seq, base, commands| {
        let frame = ReferenceFrame::committed(1, seq, base, commands);
        let minga_reference::FrameEnd::Commit(end) = frame.end() else {
            unreachable!("committed frame")
        };
        let (status, staged) = model.apply_checked(
            &Frame {
                begin: frame.begin(),
                commands: frame.commands(),
                end: FrameEnd::Commit(end),
            },
            |next, frame| chrome.stage(next, frame),
        );
        assert!(matches!(status, Some(Status::Applied(_))), "{status:?}");
        chrome = staged.expect("frame applied").chrome;
        let presented = Presented {
            committed: model.committed(),
            chrome: &chrome,
        };
        notices.present(presented);
        float.present(presented);
        diagnostics.present(presented);
        messages.present(presented);
        tasks.present(presented);
    };
    let mut folded = notification(b"older error", true);
    folded.actions[0].label = b"Open Messages for the workspace"
        .iter()
        .copied()
        .cycle()
        .take(140)
        .collect();
    let mut old = notification(b"first error", true);
    old.body = b"This long notification wraps in a narrow editor pane. ".repeat(24);
    let mut latest = notification(b"second warning", true);
    latest.body.clone_from(&old.body);
    let mut running = notification(b"work in progress", false);
    running.level = NotificationLevel::Progress;
    present(
        1,
        0,
        vec![
            theme(1),
            notifications(vec![folded.clone(), old.clone(), latest, running.clone()]),
            Command::GuiPopoverCard(GuiPopoverCard {
                surface_id: PopoverCardSurface::FloatPopup,
                card_id: 0,
                offer: 5,
                placement: PopoverPlacement::Floating,
                flags: 0x05,
                title: b"Help".to_vec(),
                blocks: vec![PopoverBlock {
                    kind: PopoverBlockKind::Paragraph,
                    text: b"Help text".to_vec(),
                    ..PopoverBlock::default()
                }],
                ..GuiPopoverCard::default()
            }),
        ],
    );
    present(2, 1, vec![]);
    let dismiss_float = find_button(&float_widget, |btn| {
        btn.tooltip_text().as_deref() == Some("Close popup")
    })
    .expect("floating popup has a close button");
    assert!(float_widget.is_visible() && dismiss_float.is_visible());
    let focus = GtkWindowExt::focus(&window);
    assert!(focus.is_some());
    let close = |title: &str| {
        let card = card_with_title(&notices_widget, title).expect("visible card");
        find_button(&card, |button| {
            button.tooltip_text().as_deref() == Some("Dismiss notification")
        })
    };
    assert!(card_with_title(&notices_widget, "older error").is_none());
    let more = find_button(&notices_widget, |btn| {
        btn.tooltip_text().as_deref() == Some("Open Messages")
    })
    .expect("overflow offers Messages");
    assert!(
        find_widget(more.upcast_ref(), &|widget| {
            widget
                .downcast_ref::<gtk::Label>()
                .is_some_and(|label| label.label() == "+1 more")
        })
        .is_some()
    );
    paint(&window);
    assert_above(&notices_widget, &overlay, overlay.height() as f32);
    let scroll = find_widget(&notices_widget, &|widget| {
        widget.is::<gtk::ScrolledWindow>()
    })
    .and_downcast::<gtk::ScrolledWindow>()
    .expect("scrollable cards");
    let scroll_y = scroll.vadjustment();
    assert!(scroll_y.page_size() > 0.0 && scroll_y.value() > 0.0);
    assert_eq!(scroll_y.value(), scroll_y.upper() - scroll_y.page_size());
    assert_hit_target(&more, &notices_widget, &window);
    more.emit_clicked();
    assert_eq!(
        actions.take(),
        [GuiAction::ExecuteCommand {
            name: b"view_messages".to_vec(),
        }]
    );
    assert!(close("work in progress").is_none());
    close("first error")
        .expect("older visible card is dismissible")
        .emit_clicked();
    dismiss_float.emit_clicked();
    assert!(card_with_title(&notices_widget, "first error").is_some() && float_widget.is_visible());
    assert_eq!(GtkWindowExt::focus(&window), focus);
    assert_eq!(
        actions.take(),
        [
            GuiAction::NotificationDismiss {
                id: b"first error".to_vec(),
            },
            GuiAction::SurfaceAction {
                surface_id: 130,
                offer: 5,
                action_id: b"close".to_vec(),
                row_id: 0,
            },
        ]
    );

    present(
        3,
        2,
        vec![
            notifications(vec![
                folded.clone(),
                notification(b"second warning", true),
                running.clone(),
            ]),
            Command::GuiPopoverCard(GuiPopoverCard {
                surface_id: PopoverCardSurface::FloatPopup,
                card_id: 0,
                offer: 0,
                ..GuiPopoverCard::default()
            }),
        ],
    );
    assert!(!float_widget.is_visible());
    assert!(card_with_title(&notices_widget, "first error").is_none());
    let restored = card_with_title(&notices_widget, "older error").expect("folded card returned");
    let recovery = find_button(&restored, |button| {
        button.has_css_class("minga-notification-action")
    })
    .expect("visible recovery action");
    paint(&window);
    assert!(!more.is_mapped());
    assert_hit_target(&recovery, &notices_widget, &window);
    assert_hit_target(
        &close("older error").expect("dismiss is reachable"),
        &notices_widget,
        &window,
    );
    recovery.emit_clicked();
    assert_eq!(
        actions.take(),
        [GuiAction::NotificationAction {
            id: b"older error".to_vec(),
            action_id: b"messages".to_vec(),
        }]
    );
    messages.set_available_height(split.height());
    present(
        4,
        3,
        vec![
            notifications(vec![notification(b"second warning", true), running.clone()]),
            Command::GuiStructuredList(GuiStructuredList {
                surface_id: StructuredListSurface::Output,
                placement: StructuredListPlacement::Drawer,
                offer: 1,
                flags: 0x10 | 0x40,
                replace_rows: 1,
                title: b"Messages".to_vec(),
                height_percent: 40,
                ..GuiStructuredList::default()
            }),
        ],
    );
    paint(&window);
    assert!(card_with_title(&notices_widget, "older error").is_none());
    assert!(card_with_title(&notices_widget, "work in progress").is_some());
    assert!(messages_widget.is_mapped());
    let messages_top = messages_widget.compute_bounds(&split).unwrap().y();
    assert_above(&notices_widget, &split, messages_top);

    tasks.set_available_height(split.height());
    present(
        5,
        4,
        vec![
            Command::GuiStructuredList(GuiStructuredList {
                surface_id: StructuredListSurface::Output,
                placement: StructuredListPlacement::Drawer,
                offer: 0,
                replace_rows: 1,
                ..GuiStructuredList::default()
            }),
            Command::GuiTasksDrawer(GuiTasksDrawer {
                visible: 1,
                title: b"Tasks".to_vec(),
                ..GuiTasksDrawer::default()
            }),
        ],
    );
    paint(&window);
    assert!(!messages_widget.is_mapped() && tasks_widget.is_mapped());
    let tasks_top = tasks_widget.compute_bounds(&split).unwrap().y();
    assert_above(&notices_widget, &split, tasks_top);

    diagnostics.set_available_height(split.height());
    present(
        6,
        5,
        vec![
            Command::GuiTasksDrawer(GuiTasksDrawer::default()),
            Command::GuiStructuredList(GuiStructuredList {
                offer: 1,
                ..GuiStructuredList::default()
            }),
        ],
    );
    paint(&window);
    assert!(!tasks_widget.is_mapped() && diagnostics_widget.is_mapped());
    let diagnostics_top = diagnostics_widget.compute_bounds(&split).unwrap().y();
    assert_above(&notices_widget, &split, diagnostics_top);

    present(
        7,
        6,
        vec![Command::GuiStructuredList(GuiStructuredList::default())],
    );
    paint(&window);
    assert!(!diagnostics_widget.is_mapped());
    assert_above(&notices_widget, &split, split.height() as f32);

    gtk::Settings::default()
        .expect("GTK settings")
        .set_gtk_enable_animations(true);
    let visible_again = vec![
        folded,
        notification(b"second warning", true),
        running.clone(),
    ];
    present(8, 7, vec![notifications(visible_again.clone())]);
    let mut newly_folded = visible_again.clone();
    newly_folded.push(notification(b"new arrival", true));
    present(9, 8, vec![notifications(newly_folded)]);
    assert!(card_with_title(&notices_widget, "older error").is_none());
    present(10, 9, vec![notifications(visible_again)]);
    assert!(card_with_title(&notices_widget, "older error").is_some());
    present(11, 10, vec![notifications(vec![running])]);
    assert!(notices_widget.is_visible() && close("work in progress").is_none());
    present(12, 11, vec![notifications(vec![])]);
    assert!(!notices_widget.is_visible());
    window.close();
}

fn paint(widget: &impl IsA<gtk::Widget>) {
    let done = Rc::new(Cell::new(false));
    let clock = widget.frame_clock().expect("frame clock for test window");
    let handler = clock.connect_after_paint({
        let done = Rc::clone(&done);
        move |_| done.set(true)
    });
    clock.request_phase(gtk::gdk::FrameClockPhase::PAINT);
    let context = gtk::glib::MainContext::default();
    let deadline = Instant::now() + Duration::from_secs(2);
    while !done.get() {
        assert!(
            Instant::now() < deadline,
            "GTK did not paint the test window"
        );
        context.iteration(true);
    }
    clock.disconnect(handler);
}

fn assert_hit_target(button: &gtk::Button, stack: &gtk::Widget, window: &gtk::Window) {
    assert!(button.is_mapped());
    let bounds = button.compute_bounds(stack).expect("control in stack");
    assert!(
        bounds.x() >= 0.0
            && bounds.y() >= 0.0
            && bounds.width() > 0.0
            && bounds.height() > 0.0
            && bounds.x() + bounds.width() <= stack.width() as f32
            && bounds.y() + bounds.height() <= stack.height() as f32,
        "{bounds:?} is clipped inside a {}×{} stack",
        stack.width(),
        stack.height(),
    );
    let bounds = button.compute_bounds(window).expect("control in window");
    let picked = window
        .pick(
            f64::from(bounds.x() + bounds.width() / 2.0),
            f64::from(bounds.y() + bounds.height() / 2.0),
            gtk::PickFlags::DEFAULT,
        )
        .expect("control center is pickable");
    assert!(picked == *button.upcast_ref::<gtk::Widget>() || picked.is_ancestor(button));
}

fn assert_above(stack: &gtk::Widget, parent: &impl IsA<gtk::Widget>, anchor_top: f32) {
    let bounds = stack.compute_bounds(parent).expect("stack is mounted");
    assert!(stack.is_mapped() && bounds.height() > 0.0);
    assert_eq!(
        bounds.y() + bounds.height(),
        anchor_top - spacing::MD as f32,
        "notification stack must sit one gap above the drawer or pane edge",
    );
}

fn find_widget(root: &gtk::Widget, matches: &impl Fn(&gtk::Widget) -> bool) -> Option<gtk::Widget> {
    if matches(root) {
        return Some(root.clone());
    }
    let mut child = root.first_child();
    while let Some(widget) = child {
        if let Some(found) = find_widget(&widget, matches) {
            return Some(found);
        }
        child = widget.next_sibling();
    }
    None
}

fn find_button(root: &gtk::Widget, matches: impl Fn(&gtk::Button) -> bool) -> Option<gtk::Button> {
    find_widget(root, &|widget| {
        widget.downcast_ref::<gtk::Button>().is_some_and(&matches)
    })
    .and_downcast()
}

fn card_with_title(root: &gtk::Widget, title: &str) -> Option<gtk::Widget> {
    let label = find_widget(root, &|widget| {
        widget
            .downcast_ref::<gtk::Label>()
            .is_some_and(|label| label.label() == title)
    })?;
    let mut parent = label.parent();
    while let Some(widget) = parent {
        if widget.has_css_class("minga-notification") {
            return Some(widget);
        }
        parent = widget.parent();
    }
    None
}

fn notification(id: &[u8], dismissable: bool) -> NotificationCard {
    NotificationCard {
        id: id.to_vec(),
        title: id.to_vec(),
        level: NotificationLevel::Error,
        flags: u8::from(dismissable),
        actions: vec![NotificationCardAction {
            id: b"messages".to_vec(),
            label: b"Messages".to_vec(),
            key: b"SPC b m".to_vec(),
        }],
        ..NotificationCard::default()
    }
}

fn notifications(notifications: Vec<NotificationCard>) -> Command {
    Command::GuiNotifications(GuiNotifications {
        version: 2,
        notifications,
    })
}
