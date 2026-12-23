//! Verifies the shared GTK4 popover card surface (`gui_popover_card`, `0xBC`).

#[path = "support/xserver.rs"]
mod xserver;

use std::cell::RefCell;
use std::process::Command as ProcessCommand;
use std::rc::Rc;

use gtk::prelude::*;
use gtk4 as gtk;
use minga_gtk::style::{Stylesheet, bundled_themes};
use minga_gtk::surface::panels::Panel;
use minga_gtk::surface::popover_card::AnchorMetrics;
use minga_gtk::surface::popups::Popup;
use minga_gtk::surface::{Chrome, IntentSink, Presented, Surface, SurfaceKind};
use minga_model::{Frame, FrameEnd, Model, Status};
use minga_reference::build::theme;
use minga_reference::frame::Frame as ReferenceFrame;
use minga_wire::Command;
use minga_wire::generated::enums::{
    PopoverBlockKind, PopoverCardSurface, PopoverPlacement, PopoverTone,
};
use minga_wire::generated::messages::{GuiPopoverCard, PopoverAction, PopoverBlock, PopoverSpan};
use minga_wire::outbound::{GuiAction, Outbound};

const CHILD: &str = "MINGA_POPOVER_CARD_TEST_CHILD";

fn main() {
    if std::env::var_os(CHILD).is_some() {
        gtk::init().expect("private GTK display");
        gtk::Settings::default()
            .expect("GTK settings")
            .set_gtk_enable_animations(false);
        verify_popover_cards();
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
        "GTK popover_card test failed:\n{}",
        String::from_utf8_lossy(&output.stderr)
    );
    println!("test popover_card ... ok");
}

fn verify_popover_cards() {
    let _stylesheet = Stylesheet::install(
        &gtk::gdk::Display::default().expect("private display"),
        &bundled_themes().expect("bundled themes")[1].roles,
    );
    let actions = Rc::new(RefCell::new(Vec::new()));
    let sink = IntentSink::new({
        let actions = Rc::clone(&actions);
        move |message| {
            if let Outbound::GuiAction(action) = message {
                actions.borrow_mut().push(action.clone());
            }
            true
        }
    });

    let hover = Popup::new(SurfaceKind::Hover, sink.clone());
    hover.set_anchor_provider(|| AnchorMetrics {
        cell_width: 8.0,
        cell_height: 16.0,
        origin_x: 20.0,
        origin_y: 40.0,
    });
    let sig = Popup::new(SurfaceKind::SignatureHelp, sink.clone());
    let ext = Panel::new(SurfaceKind::Extension, sink);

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
        hover.present(presented);
        sig.present(presented);
        ext.present(presented);
    };

    // Frame 1: hover with action + link span + fallback text block, signature help, and two extension panels.
    present(
        1,
        0,
        vec![
            theme(1),
            Command::GuiPopoverCard(GuiPopoverCard {
                surface_id: PopoverCardSurface::Hover,
                card_id: 0,
                offer: 10,
                placement: PopoverPlacement::AnchoredBelow,
                anchor_row: 2,
                anchor_col: 4,
                flags: 0x13,
                actions: vec![PopoverAction {
                    action_id: b"copy".to_vec(),
                    label: b"Copy".to_vec(),
                    key: b"y".to_vec(),
                    accessibility_label: b"Copy docs".to_vec(),
                    tone: PopoverTone::Accent,
                }],
                blocks: vec![
                    PopoverBlock {
                        kind: PopoverBlockKind::Paragraph,
                        text: b"fallback ignored".to_vec(),
                        spans: vec![PopoverSpan {
                            tone: PopoverTone::Accent,
                            flags: 0x18,
                            link_id: 7,
                            text: b"Read docs".to_vec(),
                        }],
                        ..PopoverBlock::default()
                    },
                    PopoverBlock {
                        kind: PopoverBlockKind::Paragraph,
                        text: b"plain fallback".to_vec(),
                        ..PopoverBlock::default()
                    },
                ],
                ..GuiPopoverCard::default()
            }),
            Command::GuiPopoverCard(GuiPopoverCard {
                surface_id: PopoverCardSurface::SignatureHelp,
                card_id: 0,
                offer: 20,
                placement: PopoverPlacement::AnchoredAbove,
                title: b"Map.put(map, key, val)".to_vec(),
                badge: b"1/2".to_vec(),
                ..GuiPopoverCard::default()
            }),
            Command::GuiPopoverCard(GuiPopoverCard {
                surface_id: PopoverCardSurface::ExtensionPanel,
                card_id: 101,
                offer: 101,
                placement: PopoverPlacement::DockBottom,
                title: b"Panel A".to_vec(),
                blocks: vec![PopoverBlock {
                    kind: PopoverBlockKind::Progress,
                    label: b"Build".to_vec(),
                    text: b"150%".to_vec(),
                    value: 15_000,
                    ..PopoverBlock::default()
                }],
                ..GuiPopoverCard::default()
            }),
            Command::GuiPopoverCard(GuiPopoverCard {
                surface_id: PopoverCardSurface::ExtensionPanel,
                card_id: 202,
                offer: 202,
                placement: PopoverPlacement::DockRight,
                title: b"Panel B".to_vec(),
                blocks: vec![PopoverBlock {
                    kind: PopoverBlockKind::Paragraph,
                    text: b"still open".to_vec(),
                    ..PopoverBlock::default()
                }],
                ..GuiPopoverCard::default()
            }),
        ],
    );

    assert!(hover.widget().is_visible());
    assert!(sig.widget().is_visible());
    assert!(ext.widget().is_visible());
    assert!(hover.position_in_overlay(400, 300).is_some());

    // Spans render instead of fallback text; plain fallback renders when spans are empty.
    assert!(find_label(&hover.widget(), "Read docs").is_some());
    assert!(find_label(&hover.widget(), "fallback ignored").is_none());
    assert!(find_label(&hover.widget(), "plain fallback").is_some());

    // Progress > 10000 clamps to 1.0.
    let progress = find_widget(&ext.widget(), &|w| w.is::<gtk::ProgressBar>())
        .and_downcast::<gtk::ProgressBar>()
        .expect("progress bar");
    assert_eq!(progress.fraction(), 1.0);

    // Click action and link buttons.
    find_button(&hover.widget(), |b| b.has_css_class("minga-popover-action"))
        .expect("action button")
        .emit_clicked();
    find_button(&hover.widget(), |b| b.has_css_class("minga-popover-link"))
        .expect("link button")
        .emit_clicked();
    assert_eq!(
        actions.take(),
        vec![
            GuiAction::SurfaceAction {
                surface_id: 128,
                offer: 10,
                action_id: b"copy".to_vec(),
                row_id: 0,
            },
            GuiAction::SurfaceAction {
                surface_id: 128,
                offer: 10,
                action_id: b"link".to_vec(),
                row_id: 7,
            },
        ]
    );

    // Hide Panel A only: Panel B remains visible.
    present(
        2,
        1,
        vec![Command::GuiPopoverCard(GuiPopoverCard {
            surface_id: PopoverCardSurface::ExtensionPanel,
            card_id: 101,
            offer: 0,
            ..GuiPopoverCard::default()
        })],
    );
    assert!(ext.widget().is_visible());
    assert!(find_label(&ext.widget(), "Panel A").is_none());
    assert!(find_label(&ext.widget(), "Panel B").is_some());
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

fn find_label(root: &gtk::Widget, text: &str) -> Option<gtk::Label> {
    find_widget(root, &|w| {
        w.downcast_ref::<gtk::Label>()
            .is_some_and(|l| l.label() == text)
    })
    .and_downcast()
}

fn find_button(root: &gtk::Widget, matches: impl Fn(&gtk::Button) -> bool) -> Option<gtk::Button> {
    find_widget(root, &|w| {
        w.downcast_ref::<gtk::Button>().is_some_and(&matches)
    })
    .and_downcast()
}
