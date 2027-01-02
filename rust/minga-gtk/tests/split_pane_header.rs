//! Integration tests for the shared 32 px split pane Jump Bar (`SplitPaneHeader`) across
//! file panes (`EditorSurface`) and agent conversation panes (`AgentSurface`) inside a real
//! GTK4 window on Xvfb.
//!
//! Verifies file breadcrumbs (wide and narrow compression), Devicon tinting focused vs unfocused,
//! modified dot, review badge, click-to-focus (`GuiAction::FocusWindow`), click-to-switch
//! (`GuiAction::ExecuteCommand` `buffer_list` / `agent_tasks` when focused), `GuiAction::PaneRowFit`
//! emission/deduplication and full-window hiding (`shows_label == false`), agent split Jump Bar
//! (`Session › title`) + `PaneTarget` click-to-focus, `:backdrop` resting state, and all 3
//! bundled themes (`catppuccin_frappe`, `catppuccin_latte`, `astrodark`).

#[path = "support/xserver.rs"]
mod xserver;

use std::cell::RefCell;
use std::process::Command as ProcessCommand;
use std::rc::Rc;
use std::time::{Duration, Instant};

use gtk::prelude::*;
use gtk::{gdk, glib};
use gtk4 as gtk;
use minga_gtk::editor::EditorTheme;
use minga_gtk::shell::chrome::Chrome;
use minga_gtk::shell::intents::IntentSink;
use minga_gtk::style::{Stylesheet, bundled_themes};
use minga_gtk::surface::agent::AgentSurface;
use minga_gtk::surface::editor::EditorSurface;
use minga_gtk::surface::pane_header::{PaneHeaderKind, SplitPaneHeader};
use minga_gtk::surface::{Presented, Surface, SurfaceKind};
use minga_model::{Frame, FrameEnd, Model, Status};
use minga_reference::bugs::text_window;
use minga_reference::build::theme;
use minga_reference::frame::Frame as ReferenceFrame;
use minga_reference::generate::full_window;
use minga_reference::state::StoreMode;
use minga_wire::Command;
use minga_wire::generated::messages::{
    GuiAgentChatConversationTitle, GuiAgentChatHeader, GuiAgentChatPaneLabel,
    GuiAgentChatPaneTarget, GuiFocusOwner, GuiSurfaceLayout, GuiWindowContentAccessibility,
    GuiWindowContentFileIcon, GuiWindowContentFileIdentity, GuiWindowContentReviewSource,
    PaneFileIcon, PaneFileIdentity, PaneReviewSource, Rect, SurfacePlacement,
};
use minga_wire::hand::gui_agent_chat::{AgentChatSection, GuiAgentChat};
use minga_wire::outbound::{GuiAction, Outbound};

const CHILD: &str = "MINGA_SPLIT_PANE_HEADER_CHILD";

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
        "split_pane_header test failed:\n{}",
        String::from_utf8_lossy(&output.stderr)
    );
    println!("test split_pane_header ... ok");
}

fn settle(widget: &impl IsA<gtk::Widget>) {
    let context = glib::MainContext::default();
    let deadline = Instant::now() + Duration::from_secs(10);
    while !widget.is_mapped() {
        assert!(Instant::now() < deadline, "timed out waiting for map");
        context.iteration(true);
    }
    while context.iteration(false) {}
    let clock = widget.frame_clock().expect("mapped widget has frame clock");
    let paints = Rc::new(std::cell::Cell::new(0u32));
    let counter = Rc::clone(&paints);
    let handler = clock.connect_after_paint(move |_| counter.set(counter.get() + 1));
    clock.request_phase(gdk::FrameClockPhase::PAINT);
    let paint_deadline = Instant::now() + Duration::from_secs(5);
    while paints.get() == 0 {
        assert!(
            Instant::now() < paint_deadline,
            "timed out waiting for paint"
        );
        context.iteration(true);
    }
    clock.disconnect(handler);
    while context.iteration(false) {}
}

fn render_png(window: &gtk::Window, widget: &gtk::Widget, width: i32, height: i32) -> Vec<u8> {
    window.set_default_size(width, height);
    window.set_child(Some(widget));
    window.present();
    settle(widget);
    let paintable = gtk::WidgetPaintable::new(Some(widget));
    let snapshot = gtk::Snapshot::new();
    paintable.snapshot(&snapshot, f64::from(width), f64::from(height));
    let Some(node) = snapshot.to_node() else {
        panic!("widget produced no render node");
    };
    let renderer = gtk::gsk::CairoRenderer::new();
    renderer.realize(None::<&gdk::Surface>).expect("realize");
    let texture = renderer.render_texture(&node, None);
    let bytes = texture.save_to_png_bytes();
    renderer.unrealize();
    bytes.to_vec()
}

fn collect_descendants<T: IsA<gtk::Widget>>(root: &impl IsA<gtk::Widget>, out: &mut Vec<T>) {
    let mut stack: Vec<gtk::Widget> = vec![root.as_ref().clone()];
    while let Some(w) = stack.pop() {
        if let Ok(typed) = w.clone().downcast::<T>() {
            out.push(typed);
        }
        let mut child = w.first_child();
        while let Some(c) = child {
            stack.push(c.clone());
            child = c.next_sibling();
        }
    }
}

fn recording_sink() -> (IntentSink, Rc<RefCell<Vec<Outbound>>>) {
    let sent = Rc::new(RefCell::new(Vec::new()));
    let log = Rc::clone(&sent);
    let sink = IntentSink::new(move |msg| {
        log.borrow_mut().push(msg.clone());
        true
    });
    (sink, sent)
}

fn apply_frame(model: &mut Model, chrome: &mut Chrome, frame_seq: u32, mut commands: Vec<Command>) {
    commands.insert(0, theme(1));
    let rf = ReferenceFrame::committed(1, frame_seq, 0, commands);
    let end = match rf.end() {
        minga_reference::FrameEnd::Commit(c) => FrameEnd::Commit(c),
        other => panic!("expected Commit, got {other:?}"),
    };
    let (status, staged) = model.apply_staged(
        &Frame {
            begin: rf.begin(),
            commands: rf.commands(),
            end,
        },
        |next, frame| chrome.stage(next, frame),
    );
    match (status, staged) {
        (Some(Status::Applied(_)), Some(s)) => *chrome = s.chrome,
        other => panic!("frame failed: {other:?}"),
    }
}

fn split_file_window(
    window_id: u16,
    rect: Rect,
    identity: PaneFileIdentity,
    icon: Option<PaneFileIcon>,
    review: Option<PaneReviewSource>,
    generation: u64,
) -> Command {
    let mut content = match full_window(&text_window(
        window_id,
        4,
        StoreMode::Resident,
        &["defmodule Split do", "  def ok, do: :ok", "end"],
    )) {
        Command::GuiWindowContent(c) => c,
        other => panic!("expected GuiWindowContent, got {other:?}"),
    };
    let geom = content
        .sections
        .geometry
        .as_mut()
        .expect("full_window includes geometry");
    geom.total_rect = rect.clone();
    geom.content_rect = Rect {
        row: rect.row,
        col: rect.col,
        width: rect.width.saturating_sub(4),
        height: rect.height,
    };
    content.sections.file_identity = Some(GuiWindowContentFileIdentity { identity });
    content.sections.file_icon = icon.map(|icon| GuiWindowContentFileIcon { icon });
    content.sections.review_source = review.map(|source| GuiWindowContentReviewSource { source });
    content.sections.accessibility = Some(GuiWindowContentAccessibility {
        generation,
        ..GuiWindowContentAccessibility::default()
    });
    Command::GuiWindowContent(content)
}

fn click_widget(widget: &gtk::Widget, x: f64, y: f64) {
    for controller in widget.observe_controllers().into_iter().flatten() {
        if let Ok(gesture) = controller.downcast::<gtk::GestureClick>() {
            gesture.emit_by_name::<()>("released", &[&1i32, &x, &y]);
        }
    }
}

fn child() {
    gtk::init().expect("gtk init");

    let themes = bundled_themes().expect("bundled themes load");
    let frappe = themes
        .iter()
        .find(|t| t.id == "catppuccin_frappe")
        .expect("frappe");
    let latte = themes
        .iter()
        .find(|t| t.id == "catppuccin_latte")
        .expect("latte");
    let astrodark = themes
        .iter()
        .find(|t| t.id == "astrodark")
        .expect("astrodark");

    let window = gtk::Window::builder().decorated(false).build();
    let display = gdk::Display::default().expect("default display");
    let stylesheet = Stylesheet::install(&display, &frappe.roles);

    // 1. Standalone SplitPaneHeader verification: breadcrumbs (wide/narrow), Devicon tint, dot, review, click-to-focus.
    let (header_sink, header_sent) = recording_sink();
    let header = SplitPaneHeader::new(header_sink);
    let container = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .width_request(900)
        .height_request(80)
        .build();
    container.append(&header.widget());

    let deep_identity = PaneFileIdentity {
        flags: 0x07, // focused + modified + shows_label
        basename: b"pane_header.rs".to_vec(),
        directory: b"rust/minga-gtk/src/surface/shared".to_vec(),
        qualifier: b"[lib]".to_vec(),
    };
    let devicon = PaneFileIcon {
        icon: "\u{e7a8}".as_bytes().to_vec(),
        color: 0xDE935F,
    };
    let review = PaneReviewSource {
        ordinal: 2,
        total: 5,
        path: b"rust/minga-gtk/src/surface/pane_header.rs".to_vec(),
    };

    header.update(&PaneHeaderKind::File {
        window_id: 1,
        generation: 11,
        identity: deep_identity.clone(),
        icon: Some(devicon.clone()),
        review_source: Some(review.clone()),
        available_width_px: 900,
    });
    assert!(header.is_shown());
    assert!(
        header.is_clickable(),
        "focused file header must be clickable to open the file switcher"
    );
    let _ = render_png(&window, container.upcast_ref(), 900, 80);

    let mut labels = Vec::new();
    collect_descendants::<gtk::Label>(&header.widget(), &mut labels);
    let texts: Vec<String> = labels.iter().map(|l| l.text().to_string()).collect();
    assert!(texts.iter().any(|t| t == "pane_header.rs"));
    assert!(texts.iter().any(|t| t == "surface"));
    assert!(texts.iter().any(|t| t == "change 2 of 5"));
    let header_inner = header.widget().first_child().expect("inner header box");
    assert!(header_inner.has_css_class("minga-pane-header-focused"));
    assert!(header_inner.has_css_class("minga-pane-header-file"));

    let glyph_label = labels
        .iter()
        .find(|l| l.has_css_class("minga-pane-header-icon-glyph"))
        .expect("glyph label");
    assert!(
        glyph_label.attributes().is_some(),
        "focused Devicon glyph must set Pango foreground color attribute"
    );

    // Click when focused emits buffer_list (SPC ,).
    header_sent.borrow_mut().clear();
    click_widget(&header.widget(), 24.0, 16.0);
    assert_eq!(
        header_sent.borrow().as_slice(),
        &[Outbound::GuiAction(GuiAction::ExecuteCommand {
            name: b"buffer_list".to_vec(),
        })]
    );

    // Unfocused narrow width compresses breadcrumbs and review badge, drops tint, and emits FocusWindow on click.
    let mut unfocused_identity = deep_identity.clone();
    unfocused_identity.flags = 0x06; // modified + shows_label (unfocused)
    header.update(&PaneHeaderKind::File {
        window_id: 3,
        generation: 77,
        identity: unfocused_identity,
        icon: Some(devicon),
        review_source: Some(review),
        available_width_px: 260,
    });
    assert!(header.is_clickable());
    assert!(header_inner.has_css_class("minga-pane-header-unfocused"));
    assert!(
        glyph_label.attributes().is_none(),
        "unfocused Devicon glyph must fall back to CSS muted color"
    );
    let _ = render_png(&window, container.upcast_ref(), 260, 80);
    labels.clear();
    collect_descendants::<gtk::Label>(&header.widget(), &mut labels);
    let narrow_texts: Vec<String> = labels.iter().map(|l| l.text().to_string()).collect();
    assert!(narrow_texts.iter().any(|t| t == "2/5"));

    header_sent.borrow_mut().clear();
    click_widget(&header.widget(), 24.0, 16.0);
    assert_eq!(
        header_sent.borrow().as_slice(),
        &[Outbound::GuiAction(GuiAction::FocusWindow {
            window_id: 3,
            generation: 77,
        })]
    );

    // 2. EditorSurface placement + PaneRowFit emission, deduplication, and full-window suppression.
    let (ed_sink, ed_sent) = recording_sink();
    let editor = EditorSurface::new(ed_sink);
    let editor_widget = editor.widget();
    let mut model = Model::new();
    let mut chrome = Chrome::default();

    let win1_cmd = split_file_window(
        1,
        Rect {
            row: 1,
            col: 0,
            width: 59,
            height: 28,
        },
        PaneFileIdentity {
            flags: 0x05, // focused + shows_label
            basename: b"extremely_long_module_implementation_file_name_that_exceeds_pane_width.rs"
                .to_vec(),
            directory: b"rust/minga-gtk/src/surface".to_vec(),
            qualifier: Vec::new(),
        },
        None,
        Some(PaneReviewSource {
            ordinal: 12,
            total: 42,
            path: b"rust/minga-gtk/src/surface/long.rs".to_vec(),
        }),
        15,
    );
    let win2_cmd = split_file_window(
        2,
        Rect {
            row: 1,
            col: 60,
            width: 60,
            height: 28,
        },
        PaneFileIdentity {
            flags: 0x06, // unfocused + modified + shows_label
            basename: b"main.rs".to_vec(),
            directory: b"rust/minga-gtk/src".to_vec(),
            qualifier: Vec::new(),
        },
        None,
        None,
        21,
    );
    apply_frame(&mut model, &mut chrome, 1, vec![win1_cmd, win2_cmd]);
    editor.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    let _ = render_png(&window, &editor_widget, 960, 640);

    // Narrow left split with long filename + review badge must never widen past its split column inside gtk::Fixed.
    let mut split_headers = Vec::new();
    collect_descendants::<gtk::Box>(&editor_widget, &mut split_headers);
    let left_header = split_headers
        .into_iter()
        .find(|b| b.has_css_class("minga-pane-header") && b.is_visible())
        .expect("visible split pane header");
    let left_host = left_header.parent().expect("PaneHeaderHost parent");
    assert!(
        left_host.width() <= 540,
        "long filename must ellipsize inside split column instead of overflowing: width={}",
        left_host.width()
    );

    let row_fits: Vec<_> = ed_sent
        .borrow()
        .iter()
        .filter_map(|m| match m {
            Outbound::GuiAction(GuiAction::PaneRowFit {
                window_id,
                generation,
                rows,
            }) => Some((*window_id, *generation, *rows)),
            _ => None,
        })
        .collect();
    assert!(
        row_fits
            .iter()
            .any(|(id, generation, rows)| *id == 1 && *generation == 15 && *rows > 0),
        "expected PaneRowFit for window 1, got {row_fits:?}"
    );
    assert!(
        row_fits
            .iter()
            .any(|(id, generation, rows)| *id == 2 && *generation == 21 && *rows > 0),
        "expected PaneRowFit for window 2, got {row_fits:?}"
    );

    ed_sent.borrow_mut().clear();
    assert!(editor.request_active_focus());
    assert_eq!(
        ed_sent.borrow().as_slice(),
        &[Outbound::GuiAction(GuiAction::FocusWindow {
            window_id: 1,
            generation: 15,
        })]
    );

    // Second identical present deduplicates PaneRowFit.
    ed_sent.borrow_mut().clear();
    editor.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    assert!(
        !ed_sent
            .borrow()
            .iter()
            .any(|m| matches!(m, Outbound::GuiAction(GuiAction::PaneRowFit { .. }))),
        "identical geometry must not re-send PaneRowFit"
    );

    // Verify all 3 themes + backdrop render without panics.
    for theme in [&frappe, &latte, &astrodark] {
        stylesheet.set_roles(&theme.roles);
        editor.set_theme(EditorTheme::from_roles(&theme.roles));
        let png = render_png(&window, &editor_widget, 960, 640);
        assert!(png.len() > 256, "rendered PNG too small for {}", theme.id);
    }

    // Backdrop state renders cleanly.
    stylesheet.set_roles(&frappe.roles);
    editor_widget.set_state_flags(gtk::StateFlags::BACKDROP, false);
    let backdrop_png = render_png(&window, &editor_widget, 960, 640);
    assert!(backdrop_png.len() > 256);
    editor_widget.unset_state_flags(gtk::StateFlags::BACKDROP);

    // Grid anchor offset adds only the active pane's Jump Bar height, never the pane's widget origin.
    assert_eq!(editor.active_header_height(), 32.0);

    // Focus the right split pane: active_header_height stays 32 px while the global editor origin keeps x=0.
    let right_focused_cmd = split_file_window(
        2,
        Rect {
            row: 1,
            col: 60,
            width: 60,
            height: 28,
        },
        PaneFileIdentity {
            flags: 0x05, // focused + shows_label
            basename: b"right.rs".to_vec(),
            directory: b"rust/minga-gtk/src".to_vec(),
            qualifier: Vec::new(),
        },
        None,
        None,
        21,
    );
    let left_unfocused_cmd = split_file_window(
        1,
        Rect {
            row: 1,
            col: 0,
            width: 59,
            height: 28,
        },
        PaneFileIdentity {
            flags: 0x04, // unfocused + shows_label
            basename: b"extremely_long_module_implementation_file_name_that_exceeds_pane_width.rs"
                .to_vec(),
            directory: b"rust/minga-gtk/src/surface".to_vec(),
            qualifier: Vec::new(),
        },
        None,
        None,
        15,
    );
    apply_frame(
        &mut model,
        &mut chrome,
        2,
        vec![
            left_unfocused_cmd,
            right_focused_cmd,
            Command::GuiFocusOwner(GuiFocusOwner {
                surface: 0,
                responder: 0,
                window_id: 2,
                generation: 2,
            }),
        ],
    );
    editor.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    let _ = render_png(&window, &editor_widget, 960, 640);
    assert_eq!(editor.active_header_height(), 32.0);
    let right_view_pt = editor
        .active_view()
        .expect("active right split view")
        .compute_point(&editor_widget, &gtk::graphene::Point::new(0.0, 0.0))
        .expect("right view point");
    assert!(
        f64::from(right_view_pt.x()) > 100.0,
        "right split view should sit past col 60, got x={}",
        right_view_pt.x()
    );
    let host_pt = editor_widget
        .compute_point(&editor_widget, &gtk::graphene::Point::new(0.0, 0.0))
        .expect("editor host origin");
    assert_eq!(f64::from(host_pt.x()), 0.0);
    assert_eq!(f64::from(host_pt.y()) + editor.active_header_height(), 32.0);

    // Full window (shows_label = false) hides pane header.
    let full_cmd = split_file_window(
        1,
        Rect {
            row: 1,
            col: 0,
            width: 120,
            height: 28,
        },
        PaneFileIdentity {
            flags: 0x01, // focused only, shows_label = false
            basename: b"lib.rs".to_vec(),
            directory: Vec::new(),
            qualifier: Vec::new(),
        },
        None,
        None,
        22,
    );
    apply_frame(
        &mut model,
        &mut chrome,
        3,
        vec![
            full_cmd,
            Command::GuiFocusOwner(GuiFocusOwner {
                surface: 0,
                responder: 0,
                window_id: 1,
                generation: 3,
            }),
        ],
    );
    editor.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    let mut headers = Vec::new();
    collect_descendants::<gtk::Box>(&editor_widget, &mut headers);
    let shown_headers = headers
        .iter()
        .filter(|b| b.has_css_class("minga-pane-header") && b.is_visible())
        .count();
    assert_eq!(shown_headers, 0, "full window must hide SplitPaneHeader");
    assert_eq!(editor.active_header_height(), 0.0);

    // 3. Agent split Jump Bar ("Session › title") + click-to-focus via PaneTarget.
    let (ag_sink, ag_sent) = recording_sink();
    let agent_surface = AgentSurface::new(SurfaceKind::AgentChat, ag_sink);
    let agent_widget = agent_surface.widget();
    let ag_container = gtk::Overlay::builder()
        .width_request(960)
        .height_request(640)
        .build();
    let ag_base = gtk::Box::builder().hexpand(true).vexpand(true).build();
    ag_container.set_child(Some(&ag_base));
    ag_container.add_overlay(&agent_widget);
    let mut ag_model = Model::new();
    let mut ag_chrome = Chrome::default();
    let split_layout = GuiSurfaceLayout {
        placements: vec![SurfacePlacement {
            surface_id: minga_gtk::surface::agent::SURFACE_ID_AGENT_CHAT_CONTENT,
            rect: Rect {
                row: 1,
                col: 60,
                width: 60,
                height: 34,
            },
            z: 2,
            hit_kind: 1,
        }]
        .into(),
    };
    apply_frame(
        &mut ag_model,
        &mut ag_chrome,
        1,
        vec![
            Command::GuiSurfaceLayout(split_layout),
            Command::GuiAgentChat(GuiAgentChat {
                sections: vec![
                    AgentChatSection::Header(GuiAgentChatHeader {
                        visible: 1,
                        status: 1, // thinking
                    }),
                    AgentChatSection::ConversationTitle(GuiAgentChatConversationTitle {
                        title: b"Verify split pane Jump Bar".to_vec(),
                    }),
                    AgentChatSection::PaneLabel(GuiAgentChatPaneLabel { focused: 0 }),
                    AgentChatSection::PaneTarget(GuiAgentChatPaneTarget {
                        window_id: 9,
                        generation: 33,
                    }),
                ],
            }),
        ],
    );
    agent_surface.present(Presented {
        committed: ag_model.committed(),
        chrome: &ag_chrome,
    });
    let _ = render_png(&window, ag_container.upcast_ref(), 960, 640);

    let chat = agent_surface.as_chat().expect("chat surface");
    assert!(chat.pane_label().is_shown());
    assert!(chat.pane_label().is_clickable());
    let mut ag_labels = Vec::new();
    collect_descendants::<gtk::Label>(&chat.pane_label().widget(), &mut ag_labels);
    let primary_ag = ag_labels
        .iter()
        .find(|l| l.has_css_class("minga-pane-header-primary"))
        .expect("primary goal label");
    assert_eq!(primary_ag.text().as_str(), "Verify split pane Jump Bar");
    let crumb_ag = ag_labels
        .iter()
        .find(|l| l.has_css_class("minga-pane-header-crumb"))
        .expect("Session breadcrumb prefix");
    assert_eq!(crumb_ag.text().as_str(), "Session");

    let label_bounds = chat
        .pane_label()
        .widget()
        .compute_bounds(&agent_widget)
        .expect("pane label bounds");
    assert_eq!(
        label_bounds.height(),
        32.0,
        "agent Jump Bar height must be 32 px"
    );
    assert!(
        agent_widget.contains(
            f64::from(label_bounds.x() + 12.0),
            f64::from(label_bounds.y() + 12.0),
        ),
        "unfocused agent Jump Bar must accept click events"
    );

    ag_sent.borrow_mut().clear();
    click_widget(&chat.pane_label().widget(), 12.0, 12.0);
    assert_eq!(
        ag_sent.borrow().as_slice(),
        &[Outbound::GuiAction(GuiAction::FocusWindow {
            window_id: 9,
            generation: 33,
        })]
    );

    // When focused, agent Jump Bar still absorbs pointer hits (preventing bleed-through) and emits agent_tasks (SPC a l).
    apply_frame(
        &mut ag_model,
        &mut ag_chrome,
        2,
        vec![
            Command::GuiSurfaceLayout(GuiSurfaceLayout {
                placements: vec![SurfacePlacement {
                    surface_id: minga_gtk::surface::agent::SURFACE_ID_AGENT_CHAT_CONTENT,
                    rect: Rect {
                        row: 1,
                        col: 60,
                        width: 60,
                        height: 34,
                    },
                    z: 2,
                    hit_kind: 1,
                }]
                .into(),
            }),
            Command::GuiAgentChat(GuiAgentChat {
                sections: vec![
                    AgentChatSection::Header(GuiAgentChatHeader {
                        visible: 1,
                        status: 1,
                    }),
                    AgentChatSection::ConversationTitle(GuiAgentChatConversationTitle {
                        title: b"Verify split pane Jump Bar".to_vec(),
                    }),
                    AgentChatSection::PaneLabel(GuiAgentChatPaneLabel { focused: 1 }),
                    AgentChatSection::PaneTarget(GuiAgentChatPaneTarget {
                        window_id: 9,
                        generation: 33,
                    }),
                ],
            }),
        ],
    );
    agent_surface.present(Presented {
        committed: ag_model.committed(),
        chrome: &ag_chrome,
    });
    assert!(chat.pane_label().is_clickable());
    assert!(
        agent_widget.contains(
            f64::from(label_bounds.x() + 12.0),
            f64::from(label_bounds.y() + 12.0),
        ),
        "focused agent Jump Bar must still absorb pointer hits instead of leaking to EditorView"
    );
    ag_sent.borrow_mut().clear();
    click_widget(&chat.pane_label().widget(), 12.0, 12.0);
    assert_eq!(
        ag_sent.borrow().as_slice(),
        &[Outbound::GuiAction(GuiAction::ExecuteCommand {
            name: b"agent_tasks".to_vec(),
        })]
    );

    window.close();
}
