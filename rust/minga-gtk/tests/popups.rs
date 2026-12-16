//! Exercises dismissal against committed popup frames on a private GTK display.

#[path = "support/xserver.rs"]
mod xserver;

use std::cell::RefCell;
use std::process::Command as ProcessCommand;
use std::rc::Rc;

use gtk::prelude::*;
use gtk4 as gtk;
use minga_gtk::surface::popups::Popup;
use minga_gtk::surface::{Chrome, IntentSink, Presented, Surface, SurfaceKind};
use minga_model::{Frame, FrameEnd, Model, Status};
use minga_reference::build::theme;
use minga_reference::frame::Frame as ReferenceFrame;
use minga_wire::Command;
use minga_wire::generated::messages::{GuiNotifications, NotificationCard};
use minga_wire::hand::gui_float_popup::{FloatPopup, GuiFloatPopup};
use minga_wire::outbound::{GuiAction, Outbound};

const CHILD: &str = "MINGA_POPUPS_TEST_CHILD";

fn main() {
    if std::env::var_os(CHILD).is_some() {
        gtk::init().expect("private GTK display");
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
    let notices = Popup::new(SurfaceKind::Notifications, sink.clone());
    let float = Popup::new(SurfaceKind::FloatPopup, sink);
    let notices_widget = notices.widget();
    let float_widget = float.widget();
    let dismiss_notice = close_button(&notices_widget);
    let dismiss_float = close_button(&float_widget);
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
    let old = notification(b"first error", true);
    let latest = notification(b"second warning", true);
    let running = notification(b"work in progress", false);
    present(
        1,
        0,
        vec![
            theme(1),
            notifications(vec![old.clone(), latest, running.clone()]),
            Command::GuiFloatPopup(GuiFloatPopup::Visible(FloatPopup {
                width: 30,
                height: 4,
                title: b"Help".to_vec(),
                lines: vec![b"Help text".to_vec()],
            })),
        ],
    );
    present(2, 1, vec![]);
    assert!(notices_widget.is_visible() && dismiss_notice.is_visible());
    assert!(float_widget.is_visible() && dismiss_float.is_visible());
    dismiss_notice.emit_clicked();
    dismiss_float.emit_clicked();
    assert!(notices_widget.is_visible() && float_widget.is_visible());
    assert_eq!(
        actions.take(),
        [
            GuiAction::NotificationDismiss {
                id: b"second warning".to_vec(),
            },
            GuiAction::FloatPopupDismiss,
        ]
    );

    present(
        3,
        2,
        vec![
            notifications(vec![old, running.clone()]),
            Command::GuiFloatPopup(GuiFloatPopup::Hidden),
        ],
    );
    assert!(!float_widget.is_visible());
    dismiss_notice.emit_clicked();
    assert_eq!(
        actions.take(),
        [GuiAction::NotificationDismiss {
            id: b"first error".to_vec(),
        }]
    );
    present(4, 3, vec![notifications(vec![running])]);
    assert!(notices_widget.is_visible() && !dismiss_notice.is_visible());
    present(5, 4, vec![notifications(vec![])]);
    assert!(!notices_widget.is_visible());
}

fn close_button(widget: &gtk::Widget) -> gtk::Button {
    widget
        .first_child()
        .and_then(|header| header.last_child())
        .and_downcast::<gtk::Button>()
        .expect("popup has a close button")
}

fn notification(id: &[u8], dismissable: bool) -> NotificationCard {
    NotificationCard {
        id: id.to_vec(),
        flags: u8::from(dismissable),
        ..NotificationCard::default()
    }
}

fn notifications(notifications: Vec<NotificationCard>) -> Command {
    Command::GuiNotifications(GuiNotifications {
        version: 2,
        notifications,
    })
}
