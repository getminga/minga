//! Exercises dismissal against committed popup frames on a private GTK display.

#[path = "support/xserver.rs"]
mod xserver;

use std::cell::{Cell, RefCell};
use std::process::Command as ProcessCommand;
use std::rc::Rc;
use std::time::{Duration, Instant};

use gtk::prelude::*;
use gtk4 as gtk;
use minga_gtk::surface::notifications::{NotificationStack, anchor_stack};
use minga_gtk::surface::popups::Popup;
use minga_gtk::surface::{Chrome, IntentSink, Presented, Surface, SurfaceKind};
use minga_model::{Frame, FrameEnd, Model, Status};
use minga_reference::build::theme;
use minga_reference::frame::Frame as ReferenceFrame;
use minga_wire::Command;
use minga_wire::generated::enums::NotificationLevel;
use minga_wire::generated::messages::{GuiNotifications, NotificationCard, NotificationCardAction};
use minga_wire::hand::gui_float_popup::{FloatPopup, GuiFloatPopup};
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
    let actions = Rc::new(RefCell::new(Vec::new()));
    let sink = IntentSink::new({
        let actions = Rc::clone(&actions);
        move |message| {
            let Outbound::GuiAction(action) = message else {
                panic!("unexpected message: {message:?}");
            };
            actions.borrow_mut().push(action.clone());
            true
        }
    });
    let notices = NotificationStack::new(sink.clone());
    let float = Popup::new(SurfaceKind::FloatPopup, sink);
    let notices_widget = notices.widget();
    let float_widget = float.widget();
    let dismiss_float = find_button(&float_widget, |btn| {
        btn.tooltip_text().as_deref() == Some("Close popup")
    })
    .expect("floating popup has a close button");
    let window = gtk::Window::builder()
        .default_width(340)
        .default_height(440)
        .build();
    let overlay = gtk::Overlay::new();
    let editor = gtk::Entry::new();
    overlay.set_child(Some(&editor));
    overlay.add_overlay(&notices_widget);
    anchor_stack(&overlay, &notices_widget);
    window.set_child(Some(&overlay));
    window.present();
    editor.grab_focus();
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
    };
    let mut folded = notification(b"older error", true);
    folded.actions[0].label = b"Open Messages for the workspace"
        .iter()
        .copied()
        .cycle()
        .take(140)
        .collect();
    let old = notification(b"first error", true);
    let latest = notification(b"second warning", true);
    let mut running = notification(b"work in progress", false);
    running.level = NotificationLevel::Progress;
    present(
        1,
        0,
        vec![
            theme(1),
            notifications(vec![folded.clone(), old.clone(), latest, running.clone()]),
            Command::GuiFloatPopup(GuiFloatPopup::Visible(FloatPopup {
                width: 30,
                height: 4,
                title: b"Help".to_vec(),
                lines: vec![b"Help text".to_vec()],
            })),
        ],
    );
    present(2, 1, vec![]);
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
            GuiAction::FloatPopupDismiss,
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
            Command::GuiFloatPopup(GuiFloatPopup::Hidden),
        ],
    );
    assert!(!float_widget.is_visible());
    assert!(card_with_title(&notices_widget, "first error").is_none());
    let restored = card_with_title(&notices_widget, "older error").expect("folded card returned");
    let recovery = find_button(&restored, |button| {
        button.has_css_class("minga-notification-action")
    })
    .expect("visible recovery action");
    paint(&overlay);
    assert_in_view(&recovery, &notices_widget);
    assert_in_view(
        &close("older error").expect("dismiss is reachable"),
        &notices_widget,
    );
    recovery.emit_clicked();
    assert_eq!(
        actions.take(),
        [GuiAction::NotificationAction {
            id: b"older error".to_vec(),
            action_id: b"messages".to_vec(),
        }]
    );
    gtk::Settings::default()
        .expect("GTK settings")
        .set_gtk_enable_animations(true);
    let visible_again = vec![
        folded,
        notification(b"second warning", true),
        running.clone(),
    ];
    let mut newly_folded = visible_again.clone();
    newly_folded.push(notification(b"new arrival", true));
    present(4, 3, vec![notifications(newly_folded)]);
    assert!(card_with_title(&notices_widget, "older error").is_none());
    present(5, 4, vec![notifications(visible_again)]);
    assert!(card_with_title(&notices_widget, "older error").is_some());
    present(6, 5, vec![notifications(vec![running])]);
    assert!(notices_widget.is_visible() && close("work in progress").is_none());
    present(7, 6, vec![notifications(vec![])]);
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

fn assert_in_view(widget: &impl IsA<gtk::Widget>, stack: &gtk::Widget) {
    let bounds = widget
        .compute_bounds(stack)
        .expect("control is mounted in the stack");
    assert!(
        bounds.x() >= 0.0
            && bounds.width() > 0.0
            && bounds.x() + bounds.width() <= stack.width() as f32,
        "{bounds:?} is clipped inside a {}-pixel stack",
        stack.width(),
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
