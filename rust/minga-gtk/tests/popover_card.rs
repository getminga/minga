//! Verifies the shared GTK4 popover card surface (`gui_popover_card`, `0xBC`).

#[path = "support/xserver.rs"]
mod xserver;

use std::cell::{Cell, RefCell};
use std::process::Command as ProcessCommand;
use std::rc::Rc;
use std::time::{Duration, Instant};

use gtk::gdk;
use gtk::glib;
use gtk::prelude::*;
use gtk4 as gtk;
use minga_gtk::shell::focus::{ExtensionFocusStream, LocalExtensionFocus};
use minga_gtk::shell::intents::ExtensionFocusClass;
use minga_gtk::shell::keys::{self, KeyRoute};
use minga_gtk::style::{RoleColors, Stylesheet, bundled_themes};
use minga_gtk::surface::panels::{self, Panel};
use minga_gtk::surface::popover_card::AnchorMetrics;
use minga_gtk::surface::popups::Popup;
use minga_gtk::surface::{Chrome, IntentSink, Presented, Surface, SurfaceKind};
use minga_model::design_tokens::ColorRole;
use minga_model::{Frame, FrameEnd, Model, Status};
use minga_reference::build::{theme, theme_slots};
use minga_reference::frame::Frame as ReferenceFrame;
use minga_wire::Command;
use minga_wire::generated::enums::{
    FrameRejectionDisposition, FrameRejectionReason, PopoverBlockKind, PopoverCardSurface,
    PopoverExtentKind, PopoverPlacement, PopoverSize, PopoverTone,
};
use minga_wire::generated::messages::{
    GuiPopoverCard, PopoverAction, PopoverBlock, PopoverPayloadAction, PopoverSpan,
};
use minga_wire::hand::gui_theme::{GuiTheme, ThemeSlot};
use minga_wire::outbound::{GuiAction, Outbound, SURFACE_EXTENSION_CARD_FOCUS};

const CHILD: &str = "MINGA_POPOVER_CARD_TEST_CHILD";

fn main() {
    if std::env::var_os(CHILD).is_some() {
        gtk::init().expect("private GTK display");
        gtk::Settings::default()
            .expect("GTK settings")
            .set_gtk_enable_animations(false);
        verify_popover_cards();
        verify_extension_panel_payload_actions();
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
        &gdk::Display::default().expect("private display"),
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

    let hover = Rc::new(Popup::new(SurfaceKind::Hover, sink.clone()));
    hover.set_anchor_provider(|| AnchorMetrics {
        cell_width: 8.0,
        cell_height: 16.0,
        origin_x: 20.0,
        origin_y: 40.0,
        caret: None,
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
        let (status, staged) = model.apply_staged(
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
                actions: vec![
                    PopoverAction {
                        action_id: b"refresh".to_vec(),
                        label: b"Refresh build".to_vec(),
                        ..PopoverAction::default()
                    },
                    PopoverAction {
                        label: b"Run tests".to_vec(),
                        ..PopoverAction::default()
                    },
                ],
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
                actions: vec![
                    PopoverAction {
                        action_id: b"refresh".to_vec(),
                        label: b"Check release".to_vec(),
                        ..PopoverAction::default()
                    },
                    PopoverAction {
                        label: b"Deploy".to_vec(),
                        ..PopoverAction::default()
                    },
                ],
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
    assert!(ext_has_visible(&ext));
    assert!(hover.position_in_overlay(400, 300).is_some());

    // Spans render instead of fallback text; plain fallback renders when spans are empty.
    assert!(find_label(&hover.widget(), "Read docs").is_some());
    assert!(find_label(&hover.widget(), "fallback ignored").is_none());
    assert!(find_label(&hover.widget(), "plain fallback").is_some());

    // Progress > 10000 clamps to 1.0.
    let progress = find_in_ext(&ext, &|w| w.is::<gtk::ProgressBar>())
        .and_downcast::<gtk::ProgressBar>()
        .expect("progress bar");
    assert_eq!(progress.fraction(), 1.0);

    for (label, enabled) in [
        ("Run tests", false),
        ("Deploy", false),
        ("Refresh build", true),
        ("Check release", true),
    ] {
        let button = find_in_ext(&ext, &|w| {
            w.is::<gtk::Button>() && find_label(w, label).is_some()
        })
        .and_downcast::<gtk::Button>()
        .expect("panel action button");
        assert_eq!(button.is_sensitive(), enabled, "{label}");
        button.emit_clicked();
    }
    assert_eq!(
        actions.take(),
        vec![
            GuiAction::SurfaceAction {
                surface_id: 131,
                offer: 101,
                action_id: b"refresh".to_vec(),
                row_id: 0,
            },
            GuiAction::SurfaceAction {
                surface_id: 131,
                offer: 202,
                action_id: b"refresh".to_vec(),
                row_id: 0,
            },
        ]
    );

    // Click action button and activate Pango markup link.
    find_button(&hover.widget(), |b| b.has_css_class("minga-popover-action"))
        .expect("action button")
        .emit_clicked();
    let link_label = find_widget(&hover.widget(), &|w| {
        w.downcast_ref::<gtk::Label>()
            .is_some_and(|l| l.has_css_class("minga-popover-spans"))
    })
    .and_downcast::<gtk::Label>()
    .expect("markup span label");
    let _handled: bool = link_label.emit_by_name("activate-link", &[&"minga-popover://link/7"]);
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
    assert!(ext_has_visible(&ext));
    assert!(find_label_in_ext(&ext, "Panel A").is_none());
    assert!(find_label_in_ext(&ext, "Panel B").is_some());

    // Mount surfaces inside a 900x600 window to verify wrapping, scroll_offset, docking, hit-testing, and span colours.
    let window = gtk::Window::builder()
        .default_width(900)
        .default_height(600)
        .build();
    let overlay = gtk::Overlay::builder().hexpand(true).vexpand(true).build();
    let editor = gtk::Box::builder().hexpand(true).vexpand(true).build();
    ext.mount_editor_grid(&overlay, editor.upcast_ref());
    let hover_w = hover.widget();
    hover_w.set_halign(gtk::Align::Start);
    hover_w.set_valign(gtk::Align::Start);
    overlay.add_overlay(&hover_w);
    {
        let weak_hover = Rc::downgrade(&hover);
        let target = hover_w.downgrade();
        overlay.connect_get_child_position(move |pane, child| {
            let target = target.upgrade()?;
            if child != &target {
                return None;
            }
            weak_hover
                .upgrade()?
                .position_in_overlay(pane.width(), pane.height())
        });
    }
    ext.mount_on_overlay(&overlay);
    window.set_child(Some(&overlay));
    window.present();
    hover.set_available_height(600);
    ext.set_available_size(900, 600);

    // 1. Long spanned hover paragraph wraps within medium width (480px + padding).
    let long_text = b"This is a deliberately long spanned hover paragraph that exceeds 155 characters so we verify Pango markup wraps cleanly inside the medium popover card without widening past its cap.".to_vec();
    present(
        3,
        2,
        vec![
            Command::GuiPopoverCard(GuiPopoverCard {
                surface_id: PopoverCardSurface::Hover,
                card_id: 0,
                offer: 30,
                placement: PopoverPlacement::AnchoredBelow,
                size_hint: PopoverSize::Medium,
                blocks: vec![PopoverBlock {
                    kind: PopoverBlockKind::Paragraph,
                    spans: vec![PopoverSpan {
                        tone: PopoverTone::None,
                        text: long_text,
                        ..PopoverSpan::default()
                    }],
                    ..PopoverBlock::default()
                }],
                ..GuiPopoverCard::default()
            }),
            Command::GuiPopoverCard(GuiPopoverCard {
                surface_id: PopoverCardSurface::ExtensionPanel,
                card_id: 202,
                offer: 0,
                ..GuiPopoverCard::default()
            }),
        ],
    );
    paint(&window);
    let hover_card_w = hover_w.width();
    assert!(
        hover_card_w <= 540,
        "expected wrapped hover card <= 540px wide, got {hover_card_w}px"
    );
    let wrapped_label = find_widget(&hover_w, &|w| {
        w.downcast_ref::<gtk::Label>()
            .is_some_and(|l| l.has_css_class("minga-popover-spans"))
    })
    .and_downcast::<gtk::Label>()
    .expect("wrapped span label");
    assert!(
        wrapped_label.height() > 30,
        "expected wrapped label to span multiple lines, got {}px",
        wrapped_label.height()
    );

    // 2. scroll_offset scrolls the card body and preserves scroll across non-scroll rebuilds (Tab).
    let mut tall_blocks: Vec<PopoverBlock> = (0..40)
        .map(|i| PopoverBlock {
            kind: PopoverBlockKind::Paragraph,
            text: format!("Line {i}: hover documentation content").into_bytes(),
            ..PopoverBlock::default()
        })
        .collect();
    tall_blocks[0].spans = vec![PopoverSpan {
        tone: PopoverTone::Accent,
        link_id: 1,
        text: b"First link".to_vec(),
        ..PopoverSpan::default()
    }];
    present(
        4,
        3,
        vec![Command::GuiPopoverCard(GuiPopoverCard {
            surface_id: PopoverCardSurface::Hover,
            card_id: 0,
            offer: 40,
            placement: PopoverPlacement::AnchoredBelow,
            size_hint: PopoverSize::Medium,
            extent_kind: PopoverExtentKind::Lines,
            extent_value: 8,
            scroll_offset: 15,
            blocks: tall_blocks.clone(),
            ..GuiPopoverCard::default()
        })],
    );
    paint(&window);
    let scroller_y = find_widget(&hover_w, &|w| w.is::<gtk::ScrolledWindow>())
        .and_downcast::<gtk::ScrolledWindow>()
        .expect("hover scroller")
        .vadjustment()
        .value();
    assert!(
        scroller_y > 0.0,
        "expected scroll_offset 15 to scroll down, got {scroller_y}"
    );

    // Simulate Tab moving link selection while keeping the same offer and scroll_offset.
    tall_blocks[0].spans[0].flags = 0x10;
    present(
        5,
        4,
        vec![Command::GuiPopoverCard(GuiPopoverCard {
            surface_id: PopoverCardSurface::Hover,
            card_id: 0,
            offer: 40,
            placement: PopoverPlacement::AnchoredBelow,
            size_hint: PopoverSize::Medium,
            extent_kind: PopoverExtentKind::Lines,
            extent_value: 8,
            scroll_offset: 15,
            blocks: tall_blocks.clone(),
            ..GuiPopoverCard::default()
        })],
    );
    paint(&window);
    let after_tab_y = find_widget(&hover_w, &|w| w.is::<gtk::ScrolledWindow>())
        .and_downcast::<gtk::ScrolledWindow>()
        .expect("hover scroller")
        .vadjustment()
        .value();
    assert!(
        after_tab_y > 0.0,
        "expected scroll position to be preserved across Tab rebuild, got {after_tab_y}"
    );

    // Advancing scroll_offset without rebuilding scrolls further down.
    present(
        6,
        5,
        vec![Command::GuiPopoverCard(GuiPopoverCard {
            surface_id: PopoverCardSurface::Hover,
            card_id: 0,
            offer: 40,
            placement: PopoverPlacement::AnchoredBelow,
            size_hint: PopoverSize::Medium,
            extent_kind: PopoverExtentKind::Lines,
            extent_value: 8,
            scroll_offset: 25,
            blocks: tall_blocks,
            ..GuiPopoverCard::default()
        })],
    );
    paint(&window);
    let after_advance_y = find_widget(&hover_w, &|w| w.is::<gtk::ScrolledWindow>())
        .and_downcast::<gtk::ScrolledWindow>()
        .expect("hover scroller")
        .vadjustment()
        .value();
    assert!(
        after_advance_y >= after_tab_y,
        "expected scroll_offset 25 >= scroll_offset 15 ({after_advance_y} vs {after_tab_y})"
    );

    // 3. Bottom-docked panel spans the bottom; right-docked percent panel sizes width (~30% of 900);
    // empty space beside open panels still hits the editor.
    present(
        7,
        6,
        vec![
            Command::GuiPopoverCard(GuiPopoverCard {
                surface_id: PopoverCardSurface::Hover,
                card_id: 0,
                offer: 0,
                ..GuiPopoverCard::default()
            }),
            Command::GuiPopoverCard(GuiPopoverCard {
                surface_id: PopoverCardSurface::ExtensionPanel,
                card_id: 301,
                offer: 301,
                placement: PopoverPlacement::DockBottom,
                title: b"Bottom Panel".to_vec(),
                actions: vec![
                    PopoverAction {
                        action_id: b"refresh".to_vec(),
                        label: b"Refresh build".to_vec(),
                        ..PopoverAction::default()
                    },
                    PopoverAction {
                        label: b"Run tests".to_vec(),
                        ..PopoverAction::default()
                    },
                ],
                blocks: vec![PopoverBlock {
                    kind: PopoverBlockKind::Paragraph,
                    text: b"docked at bottom".to_vec(),
                    ..PopoverBlock::default()
                }],
                ..GuiPopoverCard::default()
            }),
            Command::GuiPopoverCard(GuiPopoverCard {
                surface_id: PopoverCardSurface::ExtensionPanel,
                card_id: 302,
                offer: 302,
                placement: PopoverPlacement::DockRight,
                extent_kind: PopoverExtentKind::Percent,
                extent_value: 30,
                title: b"Right Panel".to_vec(),
                actions: vec![
                    PopoverAction {
                        action_id: b"refresh".to_vec(),
                        label: b"Check release".to_vec(),
                        ..PopoverAction::default()
                    },
                    PopoverAction {
                        label: b"Deploy".to_vec(),
                        ..PopoverAction::default()
                    },
                ],
                blocks: vec![PopoverBlock {
                    kind: PopoverBlockKind::Paragraph,
                    spans: vec![PopoverSpan {
                        tone: PopoverTone::Accent,
                        text: b"accented right".to_vec(),
                        ..PopoverSpan::default()
                    }],
                    ..PopoverBlock::default()
                }],
                ..GuiPopoverCard::default()
            }),
        ],
    );
    paint(&window);
    let bottom_card =
        find_card_with_title(overlay.upcast_ref(), "Bottom Panel").expect("bottom panel card");
    let bottom_bounds = bottom_card
        .compute_bounds(&overlay)
        .expect("bottom panel bounds");
    assert!(
        bottom_bounds.x() < 20.0 && bottom_bounds.width() > 700.0,
        "expected bottom panel to span horizontally across overlay, got {bottom_bounds:?}"
    );
    assert!(
        bottom_bounds.y() + bottom_bounds.height() >= (overlay.height() - 10) as f32,
        "expected bottom panel near bottom edge, got {bottom_bounds:?} in {}px",
        overlay.height()
    );

    let right_card =
        find_card_with_title(overlay.upcast_ref(), "Right Panel").expect("right panel card");
    let right_bounds = right_card
        .compute_bounds(&overlay)
        .expect("right panel bounds");
    assert!(
        right_bounds.width() >= 240.0 && right_bounds.width() <= 320.0,
        "expected 30% right panel width near 270px, got {right_bounds:?}"
    );
    assert!(
        right_bounds.x() + right_bounds.width() >= (overlay.width() - 10) as f32,
        "expected right panel flush right, got {right_bounds:?} in {}px",
        overlay.width()
    );

    assert!(
        right_bounds.y() + right_bounds.height() <= bottom_bounds.y() + 1.0,
        "the right dock must end above the bottom dock: right {right_bounds:?}, bottom {bottom_bounds:?}"
    );
    for (card, label, enabled) in [
        (&bottom_card, "Refresh build", true),
        (&bottom_card, "Run tests", false),
        (&right_card, "Check release", true),
        (&right_card, "Deploy", false),
    ] {
        let button = find_button(card, |b| find_label(b.upcast_ref(), label).is_some())
            .expect("docked footer control");
        assert_eq!(button.is_sensitive(), enabled, "{label}");
        let bounds = button
            .compute_bounds(&overlay)
            .expect("footer control bounds");
        let x = f64::from(bounds.x() + bounds.width() / 2.0);
        let y = f64::from(bounds.y() + bounds.height() / 2.0);
        let hit = overlay
            .pick(x, y, gtk::PickFlags::INSENSITIVE)
            .expect("visible docked control at its centre");
        let button = button.upcast::<gtk::Widget>();
        assert!(
            hit == button || hit.is_ancestor(&button),
            "{label} was covered by {hit:?}"
        );
    }

    let editor_hit = overlay
        .pick(400.0, 300.0, gtk::PickFlags::DEFAULT)
        .expect("hit test at (400, 300)");
    assert_eq!(
        editor_hit,
        editor.clone().upcast::<gtk::Widget>(),
        "expected empty area beside open panels to hit the editor"
    );
    let right_cx = f64::from(right_bounds.x() + right_bounds.width() / 2.0);
    let right_cy = f64::from(right_bounds.y() + right_bounds.height() / 2.0);
    let panel_hit = overlay
        .pick(right_cx, right_cy, gtk::PickFlags::DEFAULT)
        .expect("hit test on right panel");
    assert!(
        panel_hit == right_card || panel_hit.is_ancestor(&right_card),
        "expected hit on right panel to target the panel, got {panel_hit:?}"
    );

    // 4. Multi-span code lines colour each span individually and update when the theme changes.
    let themes = bundled_themes().expect("bundled themes");
    let frappe = &themes
        .iter()
        .find(|t| t.id == "catppuccin_frappe")
        .expect("catppuccin_frappe theme")
        .roles;
    let latte = &themes
        .iter()
        .find(|t| t.id == "catppuccin_latte")
        .expect("catppuccin_latte theme")
        .roles;
    assert_ne!(
        frappe.get(ColorRole::Minga),
        latte.get(ColorRole::Minga),
        "test requires distinct themes"
    );

    present(
        8,
        7,
        vec![
            theme_command_for_roles(frappe),
            Command::GuiPopoverCard(GuiPopoverCard {
                surface_id: PopoverCardSurface::Hover,
                card_id: 0,
                offer: 50,
                placement: PopoverPlacement::AnchoredBelow,
                size_hint: PopoverSize::Medium,
                blocks: vec![PopoverBlock {
                    kind: PopoverBlockKind::Code,
                    spans: vec![
                        PopoverSpan {
                            tone: PopoverTone::SyntaxKeyword,
                            text: b"def ".to_vec(),
                            ..PopoverSpan::default()
                        },
                        PopoverSpan {
                            tone: PopoverTone::SyntaxFunction,
                            text: b"foo".to_vec(),
                            ..PopoverSpan::default()
                        },
                        PopoverSpan {
                            tone: PopoverTone::None,
                            text: b"() -> ".to_vec(),
                            ..PopoverSpan::default()
                        },
                        PopoverSpan {
                            tone: PopoverTone::SyntaxString,
                            text: b"\"ok\"".to_vec(),
                            ..PopoverSpan::default()
                        },
                    ],
                    ..PopoverBlock::default()
                }],
                ..GuiPopoverCard::default()
            }),
        ],
    );
    paint(&window);
    let code_label = find_widget(&hover_w, &|w| {
        w.downcast_ref::<gtk::Label>()
            .is_some_and(|l| l.has_css_class("minga-popover-spans"))
    })
    .and_downcast::<gtk::Label>()
    .expect("code span label");
    let frappe_markup = code_label.label();
    assert!(!code_label.has_css_class("minga-tone-syntax-keyword"));
    assert!(
        frappe_markup.contains(&format!(
            "foreground=\"{}\"",
            frappe.get(ColorRole::Minga).to_hex()
        )),
        "expected keyword foreground in {frappe_markup}"
    );
    assert!(
        frappe_markup.contains(&format!(
            "foreground=\"{}\"",
            frappe.get(ColorRole::Info).to_hex()
        )),
        "expected function foreground in {frappe_markup}"
    );
    assert!(
        frappe_markup.contains("<span font_family=\"monospace\">() -&gt; </span>"),
        "expected neutral span without foreground in {frappe_markup}"
    );
    assert!(
        frappe_markup.contains(&format!(
            "foreground=\"{}\"",
            frappe.get(ColorRole::Done).to_hex()
        )),
        "expected string foreground in {frappe_markup}"
    );
    let right_span_frappe =
        find_label_in_ext(&ext, "accented right").expect("right panel span label");
    assert!(
        right_span_frappe.label().contains(&format!(
            "foreground=\"{}\"",
            frappe.get(ColorRole::Focus).to_hex()
        )),
        "expected frappe Focus foreground on right panel span, got {}",
        right_span_frappe.label()
    );

    // Changing only the theme rebuilds span foreground colours on both hover and extension panels.
    present(9, 8, vec![theme_command_for_roles(latte)]);
    paint(&window);
    let code_label = find_widget(&hover_w, &|w| {
        w.downcast_ref::<gtk::Label>()
            .is_some_and(|l| l.has_css_class("minga-popover-spans"))
    })
    .and_downcast::<gtk::Label>()
    .expect("recoloured code span label");
    let latte_markup = code_label.label();
    assert!(
        latte_markup.contains(&format!(
            "foreground=\"{}\"",
            latte.get(ColorRole::Minga).to_hex()
        )) && !latte_markup.contains(&format!(
            "foreground=\"{}\"",
            frappe.get(ColorRole::Minga).to_hex()
        )),
        "expected latte keyword foreground after theme change, got {latte_markup}"
    );
    assert!(
        latte_markup.contains(&format!(
            "foreground=\"{}\"",
            latte.get(ColorRole::Info).to_hex()
        )),
        "expected latte function foreground after theme change, got {latte_markup}"
    );
    assert!(
        latte_markup.contains(&format!(
            "foreground=\"{}\"",
            latte.get(ColorRole::Done).to_hex()
        )),
        "expected latte string foreground after theme change, got {latte_markup}"
    );
    let right_span_latte =
        find_label_in_ext(&ext, "accented right").expect("recoloured right panel span label");
    assert!(
        right_span_latte.label().contains(&format!(
            "foreground=\"{}\"",
            latte.get(ColorRole::Focus).to_hex()
        )),
        "expected latte Focus foreground on right panel span, got {}",
        right_span_latte.label()
    );

    window.close();
}

fn theme_command_for_roles(roles: &RoleColors) -> Command {
    let mut slots = theme_slots(1);
    for role in ColorRole::ALL {
        let rgb = roles.get(role);
        let slot_id = role.slot();
        if let Some(existing) = slots.iter_mut().find(|s| s.slot_id == slot_id) {
            existing.r = rgb.0;
            existing.g = rgb.1;
            existing.b = rgb.2;
        } else {
            slots.push(ThemeSlot {
                slot_id,
                r: rgb.0,
                g: rgb.1,
                b: rgb.2,
            });
        }
    }
    Command::GuiTheme(GuiTheme { slots })
}

fn verify_extension_panel_payload_actions() {
    let actions = Rc::new(RefCell::new(Vec::new()));
    let focus_and_keys = Rc::new(RefCell::new(Vec::new()));
    let sink = IntentSink::new({
        let actions = Rc::clone(&actions);
        let focus_and_keys = Rc::clone(&focus_and_keys);
        move |message| {
            match message {
                Outbound::GuiAction(GuiAction::SurfaceAction {
                    surface_id: SURFACE_EXTENSION_CARD_FOCUS,
                    ..
                })
                | Outbound::KeyPress(_) => {
                    focus_and_keys.borrow_mut().push(message.clone());
                }
                Outbound::GuiAction(action) => actions.borrow_mut().push(action.clone()),
                _ => {}
            }
            true
        }
    });
    let ext = Rc::new(Panel::new(SurfaceKind::Extension, sink.clone()));
    let focus = Rc::new(RefCell::new(ExtensionFocusStream::default()));
    let observe_focus = {
        let ext = Rc::clone(&ext);
        let focus = Rc::clone(&focus);
        let sink = sink.clone();
        move || {
            focus.borrow_mut().observe(
                ext.extension_card_keyboard_focus()
                    .map(|(offer, root)| LocalExtensionFocus {
                        class: ExtensionFocusClass::Card,
                        offer,
                        root,
                    }),
                &sink,
            )
        }
    };
    let editor = gtk::Box::builder()
        .focusable(true)
        .hexpand(true)
        .vexpand(true)
        .build();
    let overlay = gtk::Overlay::new();
    ext.mount_editor_grid(&overlay, editor.upcast_ref());
    ext.mount_on_overlay(&overlay);
    let scratch_move = gtk::Button::with_label("Move to Project");
    let working_folder = gtk::MenuButton::builder().label("Working folder").build();
    let folder_popover = gtk::Popover::new();
    folder_popover.set_child(Some(&gtk::Label::new(Some("Project folder"))));
    working_folder.set_popover(Some(&folder_popover));
    let chat_controls = gtk::Box::builder()
        .halign(gtk::Align::Start)
        .valign(gtk::Align::Start)
        .build();
    chat_controls.append(&scratch_move);
    chat_controls.append(&working_folder);
    overlay.add_overlay(&chat_controls);
    let window = gtk::Window::builder()
        .title("Popover payload test")
        .default_width(900)
        .default_height(600)
        .child(&overlay)
        .build();
    let route_panel_key = {
        let ext = Rc::clone(&ext);
        let editor = editor.clone();
        let controls = [
            scratch_move.clone().upcast::<gtk::Widget>(),
            working_folder.clone().upcast::<gtk::Widget>(),
        ];
        move |keyval, state| {
            panels::route_panel_key_press_with_extras(
                [None, None, Some(&ext)],
                &controls,
                || {
                    editor.grab_focus();
                },
                keyval,
                state,
                true,
            )
        }
    };
    let keys = gtk::EventControllerKey::new();
    keys.set_propagation_phase(gtk::PropagationPhase::Capture);
    keys.connect_key_pressed({
        let route_panel_key = route_panel_key.clone();
        let observe_focus = observe_focus.clone();
        let focus = Rc::clone(&focus);
        let sink = sink.clone();
        move |_, keyval, _, state| {
            observe_focus();
            let card_focused = focus.borrow().has_local_focus();
            let key = keys::route(keyval, None, state);
            if !(card_focused
                && matches!(
                    key,
                    KeyRoute::Key {
                        codepoint: '\x1b',
                        modifiers: 0
                    }
                ))
                && let Some(propagation) = route_panel_key(keyval, state)
            {
                return propagation;
            }
            if card_focused
                && let KeyRoute::Key {
                    codepoint,
                    modifiers,
                } = key
            {
                focus.borrow_mut().send_key(&sink, codepoint, modifiers);
            }
            glib::Propagation::Stop
        }
    });
    window.add_controller(keys);

    let surface = PopoverCardSurface::ExtensionPanel;
    let unicode = "e\u{301}\0世界".as_bytes();
    let replaced = "別の内容".as_bytes();
    let footer = |action_id: &[u8]| PopoverAction {
        action_id: action_id.to_vec(),
        label: b"Run".to_vec(),
        accessibility_label: b"Run operation".to_vec(),
        ..Default::default()
    };
    let card = |offer, replacement| {
        let (unicode_index, empty_index, plain_index, payload) = if replacement {
            (2, 0, 1, replaced)
        } else {
            (1, 2, 0, unicode)
        };
        let mut controls = vec![footer(b""); 4];
        controls[plain_index] = footer(b"refresh");
        controls[unicode_index] = footer(b"apply");
        controls[empty_index] = footer(b"clear");
        GuiPopoverCard {
            surface_id: surface,
            card_id: 1,
            offer,
            placement: PopoverPlacement::DockBottom,
            title: b"Build panel".to_vec(),
            flags: 0x80,
            actions: controls,
            payload_actions: vec![
                PopoverPayloadAction {
                    action_index: u8::try_from(unicode_index).unwrap(),
                    row_id: 42,
                    aux_id: 7,
                    payload: payload.to_vec(),
                },
                PopoverPayloadAction {
                    action_index: u8::try_from(empty_index).unwrap(),
                    ..Default::default()
                },
            ],
            ..Default::default()
        }
    };
    let other = GuiPopoverCard {
        surface_id: surface,
        card_id: 2,
        offer: 20,
        placement: PopoverPlacement::DockRight,
        title: b"Release panel".to_vec(),
        actions: vec![footer(b"apply")],
        ..Default::default()
    };
    let mut model = Model::default();
    let mut chrome = Chrome::default();
    let mut present = |seq, base, echo, commands| {
        let frame = ReferenceFrame::committed(1, seq, base, commands);
        let minga_reference::FrameEnd::Commit(end) = frame.end() else {
            unreachable!("committed frame")
        };
        let end = minga_wire::hand::commit_frame::CommitFrame {
            input_seq: echo,
            ..end.clone()
        };
        let (status, staged) = model.apply_staged(
            &Frame {
                begin: frame.begin(),
                commands: frame.commands(),
                end: FrameEnd::Commit(&end),
            },
            |next, frame| chrome.stage(next, frame),
        );
        if let Some(staged) = staged {
            chrome = staged.chrome;
            ext.present(Presented {
                committed: model.committed(),
                chrome: &chrome,
            });
            observe_focus();
            let released = focus.borrow_mut().settle_escape(&chrome);
            if released {
                editor.grab_focus();
                observe_focus();
            }
        }
        status.expect("frame status")
    };
    assert!(matches!(
        present(
            1,
            0,
            0,
            vec![
                theme(1),
                Command::GuiPopoverCard(card(10, false)),
                Command::GuiPopoverCard(other.clone())
            ]
        ),
        Status::Applied(_)
    ));
    window.present();
    paint(&window);

    let buttons = panel_footer_buttons(&overlay, "Build panel");
    let [plain, apply, clear, disabled] = buttons.as_slice() else {
        panic!("expected four extension controls");
    };
    assert!(editor.grab_focus());
    assert_eq!(apply.accessible_role(), gtk::AccessibleRole::Button);
    assert!(!disabled.is_sensitive());
    let surface_id = surface.to_wire();
    let simple_action = |offer, action_id: &[u8]| GuiAction::SurfaceAction {
        surface_id,
        offer,
        action_id: action_id.to_vec(),
        row_id: 0,
    };
    let payload_action =
        |offer, action_id: &[u8], row_id, aux_id, payload: &[u8]| GuiAction::SurfaceActionPayload {
            surface_id,
            offer,
            action_id: action_id.to_vec(),
            row_id,
            aux_id,
            payload: payload.to_vec(),
        };

    click_native_button(&window, plain);
    paint(&window);
    assert_eq!(actions.take(), [simple_action(10, b"refresh")]);
    assert!(editor.has_focus());
    click_native_button(&window, disabled);
    paint(&window);
    assert!(actions.borrow().is_empty());

    let native_window = window
        .surface()
        .and_downcast::<gdk_x11::X11Surface>()
        .unwrap();
    xdotool(&["windowfocus", "--sync", &native_window.xid().to_string()]);
    paint(&window);
    assert!(window.is_active(), "X11 must activate the test window");
    assert!(editor.grab_focus());
    assert_eq!(
        GtkWindowExt::focus(&window).as_ref(),
        Some(editor.upcast_ref())
    );
    // Some X11 keymaps make xdotool add Alt to F6. Give the router the exact modifier for this test.
    let cycle = |state| {
        assert_eq!(
            route_panel_key(gdk::Key::F6, state),
            Some(glib::Propagation::Stop)
        );
        observe_focus();
    };
    cycle(gdk::ModifierType::empty());
    assert!(plain.has_focus(), "F6 reaches the enabled extension footer");
    let release = panel_footer_buttons(&overlay, "Release panel");
    cycle(gdk::ModifierType::empty());
    assert!(
        release[0].has_focus(),
        "F6 reaches the second extension card"
    );
    xdotool(&["key", "r"]);
    paint(&window);
    cycle(gdk::ModifierType::empty());
    assert!(scratch_move.has_focus());
    cycle(gdk::ModifierType::empty());
    let focused = GtkWindowExt::focus(&window).expect("focused folder control");
    assert!(focused.is_ancestor(&working_folder));
    cycle(gdk::ModifierType::SHIFT_MASK);
    assert!(scratch_move.has_focus());
    cycle(gdk::ModifierType::SHIFT_MASK);
    assert!(release[0].has_focus());
    cycle(gdk::ModifierType::SHIFT_MASK);
    assert!(plain.has_focus());
    xdotool(&["key", "Tab"]);
    paint(&window);
    assert!(apply.has_focus());
    xdotool(&["key", "space"]);
    paint(&window);
    assert!(
        actions.borrow().is_empty(),
        "the editor receives the leader while the footer holds focus"
    );
    xdotool(&["key", "Return"]);
    wait_for_action(&actions);
    assert_eq!(
        actions.take(),
        [payload_action(10, b"apply", 42, 7, unicode)]
    );
    xdotool(&["key", "Tab"]);
    paint(&window);
    assert!(clear.has_focus());
    xdotool(&["key", "Return"]);
    wait_for_action(&actions);
    assert_eq!(actions.take(), [payload_action(10, b"clear", 0, 0, b"")]);
    xdotool(&["key", "Escape", "Escape"]);
    paint(&window);
    assert!(clear.has_focus(), "Escape waits for a committed result");
    let second_escape = sink.last_key_seq();
    let mut focused = card(10, false);
    focused.focused = 1;
    assert!(matches!(
        present(
            2,
            1,
            second_escape - 1,
            vec![Command::GuiPopoverCard(focused)]
        ),
        Status::Applied(_)
    ));
    assert!(
        clear.has_focus(),
        "the first Escape retains the same native control"
    );
    assert!(matches!(
        present(
            3,
            2,
            second_escape - 1,
            vec![Command::GuiPopoverCard(card(10, false))]
        ),
        Status::Applied(_)
    ));
    assert!(
        clear.has_focus(),
        "an old echo cannot settle the second Escape"
    );
    assert!(matches!(
        present(4, 3, second_escape + 1, vec![]),
        Status::Applied(_)
    ));
    assert!(
        editor.has_focus(),
        "a later echo of the exact unfocused card settles Escape"
    );

    // The native activation signal uses the same captured input as a pointer click or key.
    assert!(apply.activate());
    wait_for_action(&actions);
    assert_eq!(
        actions.take(),
        [payload_action(10, b"apply", 42, 7, unicode)]
    );

    cycle(gdk::ModifierType::empty());
    assert!(plain.has_focus());
    xdotool(&["key", "Escape"]);
    paint(&window);
    let old_escape = sink.last_key_seq();
    assert!(matches!(
        present(
            5,
            4,
            old_escape,
            vec![Command::GuiPopoverCard(card(11, true))]
        ),
        Status::Applied(_)
    ));
    paint(&window);
    let new_buttons = panel_footer_buttons(&overlay, "Build panel");
    assert!(
        new_buttons[0].has_focus(),
        "the replacement preserves the focused footer"
    );
    observe_focus();
    xdotool(&["key", "q"]);
    paint(&window);
    let ordered: Vec<_> = focus_and_keys
        .borrow()
        .iter()
        .map(|message| match message {
            Outbound::GuiAction(GuiAction::SurfaceAction {
                offer,
                action_id,
                row_id: 0,
                ..
            }) => {
                format!("{} {offer}", std::str::from_utf8(action_id).unwrap())
            }
            Outbound::KeyPress(key) => format!("key {}", key.codepoint),
            other => panic!("unexpected keyboard message {other:?}"),
        })
        .collect();
    assert_eq!(
        ordered,
        [
            "enter 10", "enter 20", "key r", "leave 20", "enter 20", "enter 10", "key  ",
            "key \x1b", "key \x1b", "leave 10", "enter 10", "key \x1b", "enter 11", "key q"
        ]
    );
    assert!(apply.root().is_none());
    apply.emit_clicked();
    click_native_button(&window, &new_buttons[2]);
    paint(&window);
    click_native_button(&window, &release[0]);
    paint(&window);
    assert_eq!(
        actions.take(),
        [
            payload_action(10, b"apply", 42, 7, unicode),
            payload_action(11, b"apply", 42, 7, replaced),
            simple_action(20, b"apply"),
        ]
    );

    let alias = GuiPopoverCard {
        card_id: 3,
        title: b"Rejected panel".to_vec(),
        ..other
    };
    assert!(new_buttons[0].grab_focus());
    xdotool(&["key", "Escape"]);
    paint(&window);
    let status = present(
        6,
        5,
        sink.last_key_seq(),
        vec![
            Command::GuiPopoverCard(card(12, false)),
            Command::GuiPopoverCard(alias),
        ],
    );
    assert!(matches!(status, Status::Rejected(ref rejected)
        if rejected.reason == FrameRejectionReason::DecodeFailure.to_wire()
        && rejected.disposition == FrameRejectionDisposition::RetryableRecovery.to_wire()));
    assert!(find_card_with_title(overlay.upcast_ref(), "Rejected panel").is_none());
    assert_eq!(panel_footer_buttons(&overlay, "Build panel"), new_buttons);
    assert!(
        new_buttons[0].has_focus(),
        "a rejected frame cannot settle Escape"
    );
    click_native_button(&window, &new_buttons[2]);
    paint(&window);
    assert_eq!(
        actions.take(),
        [payload_action(11, b"apply", 42, 7, replaced)]
    );
    window.close();
}

fn panel_footer_buttons(overlay: &gtk::Overlay, title: &str) -> Vec<gtk::Button> {
    let card = find_card_with_title(overlay.upcast_ref(), title).expect("mounted extension card");
    let footer =
        find_widget(&card, &|w| w.has_css_class("minga-popover-footer")).expect("extension footer");
    let mut buttons = Vec::new();
    let mut child = footer.first_child();
    while let Some(widget) = child {
        child = widget.next_sibling();
        buttons.push(widget.downcast().expect("footer button"));
    }
    buttons
}

fn click_native_button(window: &gtk::Window, button: &gtk::Button) {
    let surface = window
        .surface()
        .and_downcast::<gdk_x11::X11Surface>()
        .unwrap();
    let bounds = button
        .compute_bounds(window)
        .expect("mounted button bounds");
    let scale = surface.scale_factor() as f32;
    let x = ((bounds.x() + bounds.width() / 2.0) * scale) as i32;
    let y = ((bounds.y() + bounds.height() / 2.0) * scale) as i32;
    xdotool(&[
        "mousemove",
        "--window",
        &surface.xid().to_string(),
        &x.to_string(),
        &y.to_string(),
        "click",
        "1",
    ]);
}

fn xdotool(args: &[&str]) {
    let output = ProcessCommand::new("xdotool")
        .args(args)
        .output()
        .expect("xdotool must be installed for native activation tests");
    assert!(
        output.status.success(),
        "xdotool {args:?}: {}",
        String::from_utf8_lossy(&output.stderr)
    );
}

fn wait_for_action(actions: &RefCell<Vec<GuiAction>>) {
    let timed_out = Rc::new(Cell::new(false));
    let timeout = glib::timeout_add_local_once(Duration::from_secs(3), {
        let timed_out = Rc::clone(&timed_out);
        move || timed_out.set(true)
    });
    let context = glib::MainContext::default();
    while actions.borrow().is_empty() && !timed_out.get() {
        context.iteration(true);
    }
    assert!(!timed_out.get(), "native activation did not send an action");
    timeout.remove();
}

fn ext_has_visible(ext: &Panel) -> bool {
    ext.overlay_widgets().iter().any(|w| w.is_visible())
}

fn find_in_ext(ext: &Panel, matches: &impl Fn(&gtk::Widget) -> bool) -> Option<gtk::Widget> {
    ext.overlay_widgets()
        .into_iter()
        .find_map(|w| find_widget(&w, matches))
}

fn find_label_in_ext(ext: &Panel, text: &str) -> Option<gtk::Label> {
    ext.overlay_widgets()
        .into_iter()
        .find_map(|w| find_label(&w, text))
}

fn find_card_with_title(root: &gtk::Widget, title: &str) -> Option<gtk::Widget> {
    find_widget(root, &|w| {
        w.has_css_class("minga-popover-card") && find_label(w, title).is_some()
    })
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
            .is_some_and(|l| l.text() == text)
    })
    .and_downcast()
}

fn find_button(root: &gtk::Widget, matches: impl Fn(&gtk::Button) -> bool) -> Option<gtk::Button> {
    find_widget(root, &|w| {
        w.downcast_ref::<gtk::Button>().is_some_and(&matches)
    })
    .and_downcast()
}
