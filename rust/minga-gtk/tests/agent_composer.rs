//! Renders and exercises `AgentComposer` and `CompletionPopup` inside a real GTK4 window on a private Xvfb server with Cairo.
//!
//! Covers multi-line composer sizing (growing to 10 lines then clamping), mode badges, placeholders, attachments, model pill + tooltip, thinking/overflow popover actions, send/queue/continue/stop actions, pending model change, question queue note, focused hints, non-shifting completion popup with group headings, fuzzy match highlights, truncation modes, footer notes, `:backdrop`, and all three bundled themes (`astrodark`, `catppuccin_frappe`, `catppuccin_latte`).
//!
//! When `MINGA_CAPTURE_DIR` is set, writes PNG renders so a developer or CI step can visually inspect them.

#[path = "support/xserver.rs"]
mod xserver;

use std::cell::RefCell;
use std::path::{Path, PathBuf};
use std::process::Command as ProcessCommand;
use std::rc::Rc;
use std::time::{Duration, Instant};

use gtk::prelude::*;
use gtk::{gdk, glib, graphene, pango};
use gtk4 as gtk;
use minga_gtk::editor::source::{INLINE_OBJECT_IMAGE, INLINE_OBJECT_PASTE};
use minga_gtk::shell::chrome::Chrome;
use minga_gtk::shell::intents::IntentSink;
use minga_gtk::style::{self, RoleColors, Stylesheet, bundled_themes};
use minga_gtk::surface::agent::AgentSurface;
use minga_gtk::surface::agent_completion::CompletionPopup;
use minga_gtk::surface::agent_composer::{AgentComposer, MAX_VISIBLE_ROWS, PROMPT_WINDOW_ID};
use minga_gtk::surface::editor::{EditorSurface, active_window};
use minga_gtk::surface::{Presented, Surface, SurfaceKind};
use minga_model::design_tokens::ColorRole;
use minga_model::pure::chat::Chat;
use minga_model::{Frame, FrameEnd, Model};
use minga_reference::bugs::text_window;
use minga_reference::build::theme_slots;
use minga_reference::frame::Frame as ReferenceFrame;
use minga_reference::generate::{content_hash, full_window};
use minga_reference::state::{Cursor, InlineObject, StoreMode};
use minga_wire::Command;
use minga_wire::generated::messages::{
    ComposerHint, GuiAgentChatContextUsage, GuiAgentChatContinueTarget,
    GuiAgentChatDraftAttachments, GuiAgentChatHeader, GuiAgentChatModelPill,
    GuiAgentChatPromptPresentation, GuiAgentChatQueueTarget, GuiFocusOwner,
    GuiWindowContentSelection, Span, ThinkingOption,
};
use minga_wire::hand::agent_conversation::{
    MessageBody, Transcript, TranscriptMessage, TranscriptUpdate,
};
use minga_wire::hand::gui_agent_chat::{
    AgentChatSection, ChatPrompt, CompletionCandidate, CompletionList, CompletionTrigger,
    GuiAgentChat, PromptCompletion, QuestionCard, QuestionOption, StopTarget,
};
use minga_wire::hand::gui_text_presentation::GuiTextPresentation;
use minga_wire::hand::gui_theme::GuiTheme;
use minga_wire::outbound::{
    GuiAction, Outbound, PresentationLifetime, QueueKind, SemanticActivation, TextPresentationState,
};

const CHILD: &str = "MINGA_AGENT_COMPOSER_CHILD";
const CAPTURE_ENV: &str = "MINGA_CAPTURE_DIR";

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
    if let Some(dir) = std::env::var_os(CAPTURE_ENV) {
        cmd.env(CAPTURE_ENV, dir);
    }
    let output = cmd.output().expect("the child runs");
    print!("{}", String::from_utf8_lossy(&output.stdout));
    assert!(
        output.status.success(),
        "agent_composer test failed:\n{}",
        String::from_utf8_lossy(&output.stderr)
    );
    println!("test agent_composer ... ok");
}

fn settle(widget: &impl IsA<gtk::Widget>) {
    let context = glib::MainContext::default();
    let deadline = Instant::now() + Duration::from_secs(10);
    while !widget.is_mapped() {
        assert!(Instant::now() < deadline, "timed out waiting for map");
        context.iteration(true);
    }
    let clock = widget.frame_clock().expect("mapped widget has frame clock");
    let paints = Rc::new(std::cell::Cell::new(0u32));
    let counter = Rc::clone(&paints);
    let handler = clock.connect_after_paint(move |_| counter.set(counter.get() + 1));
    clock.request_phase(gdk::FrameClockPhase::PAINT);
    while paints.get() < 2 {
        assert!(Instant::now() < deadline, "timed out waiting for paint");
        context.iteration(true);
        clock.request_phase(gdk::FrameClockPhase::PAINT);
    }
    clock.disconnect(handler);
    while context.iteration(false) {}
}

fn render_png(window: &gtk::Window, content: &gtk::Widget, width: i32, height: i32) -> Vec<u8> {
    let deadline = Instant::now() + Duration::from_secs(10);
    loop {
        settle(window);
        if content.is_mapped() && content.width() > 0 && content.height() > 0 {
            let renderer = window
                .native()
                .and_then(|n| n.renderer())
                .expect("window has renderer");
            let snapshot = gtk::Snapshot::new();
            gtk::WidgetPaintable::new(Some(content)).snapshot(
                &snapshot,
                f64::from(width),
                f64::from(height),
            );
            if let Some(node) = snapshot.to_node() {
                let bounds = graphene::Rect::new(0.0, 0.0, width as f32, height as f32);
                let texture = renderer.render_texture(node, Some(&bounds));
                return texture.save_to_png_bytes().to_vec();
            }
        }
        assert!(
            Instant::now() < deadline,
            "snapshot has node (mapped={}, width={}, height={})",
            content.is_mapped(),
            content.width(),
            content.height()
        );
    }
}

fn maybe_save(capture_dir: Option<&Path>, name: &str, bytes: &[u8]) {
    if let Some(dir) = capture_dir {
        std::fs::create_dir_all(dir).expect("creates capture dir");
        std::fs::write(dir.join(name), bytes).expect("writes capture png");
    }
}

fn find_descendant<T: IsA<gtk::Widget>>(
    root: &gtk::Widget,
    pred: impl Fn(&T) -> bool + Copy,
) -> Option<T> {
    if let Ok(typed) = root.clone().downcast::<T>()
        && pred(&typed)
    {
        return Some(typed);
    }
    let mut child = root.first_child();
    while let Some(c) = child {
        if let Some(found) = find_descendant(&c, pred) {
            return Some(found);
        }
        child = c.next_sibling();
    }
    None
}

fn collect_descendants<T: IsA<gtk::Widget>>(root: &gtk::Widget, out: &mut Vec<T>) {
    if let Ok(typed) = root.clone().downcast::<T>() {
        out.push(typed);
    }
    let mut child = root.first_child();
    while let Some(c) = child {
        collect_descendants(&c, out);
        child = c.next_sibling();
    }
}

fn popup_colors(roles: &RoleColors) -> (style::Rgb, style::Rgb) {
    (roles.get(ColorRole::Focus), roles.get(ColorRole::TextMuted))
}

fn base_chat() -> Chat {
    Chat {
        visible: true,
        status: 0,
        model: b"anthropic/claude-sonnet-4".to_vec(),
        model_pill: "claude-sonnet-4 \u{00b7} medium".as_bytes().to_vec(),
        thinking_level: b"medium".to_vec(),
        thinking_options: vec![
            ThinkingOption {
                level: b"low".to_vec(),
                label: b"Low".to_vec(),
            },
            ThinkingOption {
                level: b"medium".to_vec(),
                label: b"Medium".to_vec(),
            },
            ThinkingOption {
                level: b"high".to_vec(),
                label: b"High".to_vec(),
            },
        ],
        prompt: ChatPrompt {
            prompt: Vec::new(),
            line_count: 1,
            cursor_line: 0,
            cursor_col: 0,
            vim_mode: 1, // INSERT
            visible_rows: 1,
        },
        input_focused: true,
        prompt_presentation: 42,
        context_usage: Some(GuiAgentChatContextUsage {
            label: b"34.2k / 200.0k context".to_vec(),
            detail: b"34.2k / 200.0k tokens reported".to_vec(),
        }),
        composer_hints: vec![
            ComposerHint {
                keys: "\u{21a9}".as_bytes().to_vec(),
                action: b"send".to_vec(),
            },
            ComposerHint {
                keys: b"esc".to_vec(),
                action: b"normal".to_vec(),
            },
            ComposerHint {
                keys: b"/".to_vec(),
                action: b"commands".to_vec(),
            },
            ComposerHint {
                keys: b"@".to_vec(),
                action: b"files".to_vec(),
            },
        ],
        ..Chat::default()
    }
}

fn slash_completion() -> CompletionList {
    CompletionList {
        kind: CompletionTrigger::Slash,
        selected: 0,
        anchor_line: 0,
        anchor_col: 0,
        note: b"+3 more commands".to_vec(),
        candidates: vec![
            CompletionCandidate {
                id: b"compact".to_vec(),
                name: b"compact".to_vec(),
                detail: b"Summarize older conversation turns to free context window budget"
                    .to_vec(),
                tag: b"session".to_vec(),
                group: b"Conversation".to_vec(),
                matches: vec![0, 1, 2],
            },
            CompletionCandidate {
                id: b"commit".to_vec(),
                name: b"commit".to_vec(),
                detail: b"Create a git commit from staged changes".to_vec(),
                tag: Vec::new(),
                group: b"Conversation".to_vec(),
                matches: vec![0, 1, 2],
            },
            CompletionCandidate {
                id: b"commands".to_vec(),
                name: b"commands".to_vec(),
                detail: b"Inspect available slash commands and key bindings".to_vec(),
                tag: b"SPC a m".to_vec(),
                group: b"Settings".to_vec(),
                matches: vec![0, 1, 2],
            },
        ],
    }
}

fn file_completion() -> CompletionList {
    CompletionList {
        kind: CompletionTrigger::Mention,
        selected: 1,
        anchor_line: 0,
        anchor_col: 0,
        note: b"Showing 3 of 18 matching files".to_vec(),
        candidates: vec![
            CompletionCandidate {
                id: b"rust/minga-gtk/src/surface/agent_composer.rs".to_vec(),
                name: b"agent_composer.rs".to_vec(),
                detail: b"rust/minga-gtk/src/surface".to_vec(),
                tag: b"open".to_vec(),
                group: b"Buffers".to_vec(),
                matches: vec![0, 1, 2, 3, 4],
            },
            CompletionCandidate {
                id: b"rust/minga-gtk/src/surface/agent_completion.rs".to_vec(),
                name: b"agent_completion.rs".to_vec(),
                detail: b"rust/minga-gtk/src/surface".to_vec(),
                tag: b"edited".to_vec(),
                group: b"Buffers".to_vec(),
                matches: vec![0, 1, 2, 3, 4],
            },
            CompletionCandidate {
                id: b"rust/minga-gtk/src/surface/agent_approval_card.rs".to_vec(),
                name: b"agent_approval_card.rs".to_vec(),
                detail: b"rust/minga-gtk/src/surface".to_vec(),
                tag: b"M".to_vec(),
                group: b"Project files".to_vec(),
                matches: vec![0, 1, 2, 3, 4],
            },
        ],
    }
}

fn child() {
    gtk::init().expect("GTK starts");
    let display = gdk::Display::default().expect("default display");
    let settings = gtk::Settings::default().expect("settings");
    settings.set_gtk_enable_animations(false);
    assert!(style::reduce_motion());

    let themes = bundled_themes().expect("bundled themes load");
    let names: Vec<&str> = themes.iter().map(|t| t.id.as_str()).collect();
    assert_eq!(
        names,
        vec!["astrodark", "catppuccin_frappe", "catppuccin_latte"],
        "only the 3 bundled themes may exist"
    );

    let astrodark = &themes[0];
    let frappe = &themes[1];
    let latte = &themes[2];

    let sheet = Stylesheet::install(&display, &frappe.roles);
    let capture_dir = std::env::var_os(CAPTURE_ENV).map(PathBuf::from);

    let sent = Rc::new(RefCell::new(Vec::<Outbound>::new()));
    let log = Rc::clone(&sent);
    let sink = IntentSink::new(move |m| {
        log.borrow_mut().push(m.clone());
        true
    });

    // A preview can outlive its composer. Keep the widget tree alive so a dangling parent cannot mask a missed detach.
    {
        let composer = AgentComposer::new(sink.clone());
        let _root = composer.widget();
        let preview = Rc::clone(composer.preview_popover());
        let model_hover = composer.model_hover_popover().clone();
        assert!(preview.popover().parent().is_some());
        assert!(model_hover.parent().is_some());
        drop(composer);
        assert!(preview.popover().parent().is_none());
        assert!(model_hover.parent().is_none());
    }

    let composer = AgentComposer::new(sink.clone());
    let completion = CompletionPopup::new(sink.clone());

    // Realistic agent sidebar column: transcript spacer inside an Overlay so the completion
    // popup floats directly above the composer without shifting the composer's vertical position.
    let column = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(0)
        .hexpand(true)
        .vexpand(true)
        .css_classes(["minga-surface"])
        .build();

    let transcript_overlay = gtk::Overlay::builder().hexpand(true).vexpand(true).build();
    let transcript_spacer = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .hexpand(true)
        .vexpand(true)
        .build();
    transcript_overlay.set_child(Some(&transcript_spacer));

    let popup_holder = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .valign(gtk::Align::End)
        .halign(gtk::Align::Fill)
        .margin_start(16)
        .margin_end(16)
        .margin_bottom(4)
        .build();
    popup_holder.append(&completion.widget());
    transcript_overlay.add_overlay(&popup_holder);

    let composer_holder = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .build();
    composer_holder.append(&composer.widget());

    column.append(&transcript_overlay);
    column.append(&composer_holder);

    let window = gtk::Window::builder()
        .default_width(420)
        .default_height(460)
        .decorated(false)
        .child(&column)
        .build();
    window.present();

    // 1. Empty focused INSERT composer (regression: prompt_presentation 0 -> 42 -> 43 at unchanged GridSize)
    let mut zero_gen = base_chat();
    zero_gen.prompt_presentation = 0;
    composer.present_chat(&zero_gen, None, Some(frappe.roles.clone()), false);
    completion.present_completion(None, Some(popup_colors(&frappe.roles)));
    settle(&window);
    assert!(
        sent.borrow().is_empty(),
        "prompt_presentation == 0 must not emit AgentPromptFit"
    );

    let empty_chat = base_chat();
    composer.present_chat(&empty_chat, None, Some(frappe.roles.clone()), false);
    settle(&window);

    assert!(composer.widget().is_visible());
    assert!(!completion.is_open());

    // Transition 0 -> 42 at unchanged GridSize reports AgentPromptFit with proportional metrics immediately.
    let (fit_cols_42, fit_metrics_42) = {
        let messages = sent.borrow();
        assert_eq!(messages.len(), 1);
        match &messages[0] {
            Outbound::GuiAction(GuiAction::AgentPromptFit {
                window_id,
                generation,
                columns,
                max_rows,
                proportional: Some(metrics),
            }) => {
                assert_eq!(*window_id, PROMPT_WINDOW_ID);
                assert_eq!(*generation, 42);
                assert!(*columns > 0);
                assert_eq!(*max_rows, u16::from(MAX_VISIBLE_ROWS));
                let expected_width_dpt =
                    ((f64::from(composer.editor_view().width()) - 2.0).max(1.0) * 10.0).floor()
                        as u16;
                assert_eq!(metrics.width_dpt, expected_width_dpt);
                assert!(metrics.fallback_narrow_dpt > 0);
                assert!(metrics.fallback_wide_dpt >= metrics.fallback_narrow_dpt);
                assert!(metrics.ascii_advances.iter().all(|&a| a > 0));
                assert!(
                    metrics.ascii_advances[(b'i' - 0x20) as usize]
                        < metrics.ascii_advances[(b'W' - 0x20) as usize],
                    "composer metrics must be proportional (i < W), got {:?}",
                    (
                        metrics.ascii_advances[(b'i' - 0x20) as usize],
                        metrics.ascii_advances[(b'W' - 0x20) as usize]
                    )
                );
                (*columns, (**metrics).clone())
            }
            other => panic!("expected proportional AgentPromptFit for 0 -> 42, got {other:?}"),
        }
    };
    sent.borrow_mut().clear();

    // Transition 42 -> 43 at unchanged GridSize must also emit AgentPromptFit without waiting for resize.
    let mut gen_43 = empty_chat.clone();
    gen_43.prompt_presentation = 43;
    composer.present_chat(&gen_43, None, Some(frappe.roles.clone()), false);
    {
        let messages = sent.borrow();
        assert_eq!(messages.len(), 1);
        match &messages[0] {
            Outbound::GuiAction(GuiAction::AgentPromptFit {
                window_id,
                generation,
                columns,
                max_rows,
                proportional: Some(metrics),
            }) => {
                assert_eq!(*window_id, PROMPT_WINDOW_ID);
                assert_eq!(*generation, 43);
                assert_eq!(*columns, fit_cols_42);
                assert_eq!(*max_rows, u16::from(MAX_VISIBLE_ROWS));
                assert_eq!(**metrics, fit_metrics_42);
            }
            other => panic!("expected proportional AgentPromptFit for 42 -> 43, got {other:?}"),
        }
    }
    sent.borrow_mut().clear();

    // Restore generation 42 and confirm duplicate frame with same (generation, cols, max_rows, metrics) is suppressed.
    composer.present_chat(&empty_chat, None, Some(frappe.roles.clone()), false);
    assert_eq!(sent.borrow().len(), 1);
    sent.borrow_mut().clear();
    composer.present_chat(&empty_chat, None, Some(frappe.roles.clone()), false);
    assert!(sent.borrow().is_empty());

    // Calling set_font with the editor's monospaced family must keep the composer proportional.
    composer.set_font(minga_gtk::editor::FontSpec {
        family: "monospace".into(),
        size_px: 13.0,
        line_spacing: 1.0,
        registered: Vec::new(),
    });
    assert!(composer.editor_view().is_proportional());
    {
        let ctx = composer.editor_view().pango_context();
        let family = minga_gtk::surface::agent_composer::resolve_interface_font_family(&ctx);
        let spec = minga_gtk::editor::FontSpec {
            family,
            size_px: f64::from(style::metrics::TypeStep::Title.px()),
            ..minga_gtk::editor::FontSpec::default()
        };
        let measured = minga_gtk::surface::agent_composer::measure_proportional_metrics(
            &ctx,
            &spec,
            f64::from(composer.editor_view().width()),
        )
        .expect("measured proportional metrics");
        assert!(
            measured.ascii_advances[(b'i' - 0x20) as usize]
                < measured.ascii_advances[(b'W' - 0x20) as usize]
        );
    }
    sent.borrow_mut().clear();

    // Small width change must re-report AgentPromptFit with updated width_dpt even when columns may match.
    let orig_width = window.width();
    window.set_default_size(orig_width - 6, 460);
    column.set_size_request(orig_width - 6, -1);
    settle(&window);
    {
        let messages = sent.borrow();
        let last_fit = messages.iter().rev().find_map(|m| match m {
            Outbound::GuiAction(GuiAction::AgentPromptFit {
                proportional: Some(metrics),
                ..
            }) => Some(metrics.width_dpt),
            _ => None,
        });
        assert!(
            last_fit.is_some_and(|w| w < fit_metrics_42.width_dpt),
            "shrinking composer width must re-report smaller width_dpt (was {}), got {last_fit:?}",
            fit_metrics_42.width_dpt
        );
    }
    column.set_size_request(-1, -1);
    window.set_default_size(420, 460);
    settle(&window);
    sent.borrow_mut().clear();

    // Changing the desktop interface font (`gtk-font-name`) updates the composer metrics and reports fit again.
    let orig_font_name = settings.gtk_font_name();
    settings.set_gtk_font_name(Some("Serif 12"));
    settle(&window);
    assert!(
        sent.borrow().iter().any(|m| matches!(
            m,
            Outbound::GuiAction(GuiAction::AgentPromptFit {
                proportional: Some(_),
                ..
            })
        )),
        "changing gtk-font-name must re-report AgentPromptFit"
    );
    settings.set_gtk_font_name(orig_font_name.as_deref());
    settle(&window);
    sent.borrow_mut().clear();

    let capsule: gtk::Box = find_descendant(&composer.widget(), |b: &gtk::Box| {
        b.has_css_class("minga-composer-capsule")
    })
    .expect("capsule exists");
    assert!(capsule.has_css_class("minga-composer-insert"));
    assert!(capsule.has_css_class("minga-composer-focused"));

    let placeholder_lbl: gtk::Label = find_descendant(&composer.widget(), |l: &gtk::Label| {
        l.has_css_class("minga-composer-placeholder")
    })
    .expect("placeholder exists");
    assert!(placeholder_lbl.is_visible());
    assert_eq!(placeholder_lbl.text(), "Ask Minga");
    assert!(
        !placeholder_lbl.has_css_class("monospace"),
        "Ask Minga placeholder must use the proportional interface font, not monospace"
    );

    let primary_btn: gtk::Button = find_descendant(&composer.widget(), |b: &gtk::Button| {
        b.has_css_class("minga-composer-primary")
    })
    .expect("primary button exists");
    assert!(!primary_btn.is_sensitive());
    let primary_icon =
        find_descendant::<gtk::DrawingArea>(primary_btn.upcast_ref(), |i| i.is_visible())
            .expect("Send icon must be visible when disabled");
    let expected_frappe_muted = frappe.roles.get(ColorRole::TextMuted);
    let primary_rgba = primary_icon.color();
    assert!(
        (primary_rgba.alpha() - 1.0).abs() < 0.02
            && ((primary_rgba.red() * 255.0).round() as i16 - i16::from(expected_frappe_muted.0))
                .abs()
                <= 2
            && ((primary_rgba.green() * 255.0).round() as i16 - i16::from(expected_frappe_muted.1))
                .abs()
                <= 2
            && ((primary_rgba.blue() * 255.0).round() as i16 - i16::from(expected_frappe_muted.2))
                .abs()
                <= 2,
        "disabled Send icon must use opaque textMuted {expected_frappe_muted:?}, got {primary_rgba:?}"
    );
    primary_icon.set_state_flags(gtk::StateFlags::BACKDROP, false);
    primary_btn.set_state_flags(gtk::StateFlags::BACKDROP, false);
    let primary_backdrop_rgba = primary_icon.color();
    assert!(
        (primary_backdrop_rgba.alpha() - 1.0).abs() < 0.02
            && ((primary_backdrop_rgba.red() * 255.0).round() as i16
                - i16::from(expected_frappe_muted.0))
            .abs()
                <= 2
            && ((primary_backdrop_rgba.green() * 255.0).round() as i16
                - i16::from(expected_frappe_muted.1))
            .abs()
                <= 2
            && ((primary_backdrop_rgba.blue() * 255.0).round() as i16
                - i16::from(expected_frappe_muted.2))
            .abs()
                <= 2,
        "backdrop disabled Send icon must keep opaque textMuted {expected_frappe_muted:?}, got {primary_backdrop_rgba:?}"
    );
    primary_icon.unset_state_flags(gtk::StateFlags::BACKDROP);
    primary_btn.unset_state_flags(gtk::StateFlags::BACKDROP);

    let stop_btn: gtk::Button = find_descendant(&composer.widget(), |b: &gtk::Button| {
        b.has_css_class("minga-composer-stop")
    })
    .expect("stop button exists");
    assert!(!stop_btn.is_visible());

    let hints_box: gtk::Box = find_descendant(&composer.widget(), |b: &gtk::Box| {
        b.has_css_class("minga-composer-hints")
    })
    .expect("hints box exists");
    assert!(hints_box.is_visible());

    // Unfocused hides hints.
    let mut unfocused = empty_chat.clone();
    unfocused.input_focused = false;
    composer.present_chat(&unfocused, None, Some(frappe.roles.clone()), false);
    assert!(!hints_box.is_visible());

    // Focus again for captures.
    composer.present_chat(&empty_chat, None, Some(frappe.roles.clone()), false);
    let empty_frappe_png = render_png(&window, column.upcast_ref(), 420, 460);
    maybe_save(
        capture_dir.as_deref(),
        "composer-empty-insert-catppuccin_frappe.png",
        &empty_frappe_png,
    );

    // Record composer bounds when completion is closed so we verify no layout shift when popup opens.
    let composer_bounds_closed = composer
        .widget()
        .compute_bounds(&column)
        .expect("composer has bounds");

    // 2. Multi-line draft scaling: 1 row < 5 rows < 10 rows, and 15 rows clamps at 10 rows.
    let h1 = composer.editor_view().height_request();
    let mut five_lines = base_chat();
    five_lines.prompt.prompt = b"line 1\nline 2\nline 3\nline 4\nline 5".to_vec();
    five_lines.prompt.line_count = 5;
    five_lines.prompt.visible_rows = 5;
    five_lines.prompt.cursor_line = 2;
    five_lines.prompt.cursor_col = 4;
    composer.present_chat(&five_lines, None, Some(frappe.roles.clone()), false);
    settle(&window);
    let h5 = composer.editor_view().height_request();
    assert!(
        h5 > h1,
        "5-line draft must grow taller than 1-line: {h5} vs {h1}"
    );
    assert!(!placeholder_lbl.is_visible());

    let mut ten_lines = base_chat();
    ten_lines.prompt.prompt = (1..=10)
        .map(|i| format!("line {i}"))
        .collect::<Vec<_>>()
        .join("\n")
        .into_bytes();
    ten_lines.prompt.line_count = MAX_VISIBLE_ROWS;
    ten_lines.prompt.visible_rows = MAX_VISIBLE_ROWS;
    composer.present_chat(&ten_lines, None, Some(frappe.roles.clone()), false);
    let h10 = composer.editor_view().height_request();
    assert!(
        h10 > h5,
        "10-line draft must grow taller than 5-line: {h10} vs {h5}"
    );

    let mut fifteen_lines = base_chat();
    fifteen_lines.prompt.prompt = (1..=15)
        .map(|i| format!("line {i}"))
        .collect::<Vec<_>>()
        .join("\n")
        .into_bytes();
    fifteen_lines.prompt.line_count = 15;
    fifteen_lines.prompt.visible_rows = 15;
    composer.present_chat(&fifteen_lines, None, Some(frappe.roles.clone()), false);
    let h15 = composer.editor_view().height_request();
    assert_eq!(h15, h10, "15-line draft must clamp internally at 10 rows");

    // 3. Multi-line draft with attachments, active turn, stop target, pending model change, question note
    let mut active_chat = base_chat();
    active_chat.status = 1; // Thinking
    active_chat.prompt = ChatPrompt {
        prompt: b"Refactor AgentComposer layout\nand verify Cairo snapshot across\nall three bundled themes.".to_vec(),
        line_count: 3,
        cursor_line: 2,
        cursor_col: 12,
        vim_mode: 0, // NORMAL
        visible_rows: 3,
    };
    active_chat.draft_attachments = GuiAgentChatDraftAttachments { count: 2, offer: 7 };
    active_chat.pending_model_change =
        b"Switching to claude-opus-4 after this turn completes".to_vec();
    active_chat.question = Some(QuestionCard {
        offer: 1,
        focused: false,
        step: 0,
        steps: Vec::new(),
        prompt: b"Confirm migration?".to_vec(),
        multi_select: false,
        options: vec![QuestionOption {
            label: b"Yes".to_vec(),
            description: Vec::new(),
            checked: false,
            recommended: false,
        }],
        highlight: 0,
        typed: Vec::new(),
        editing: false,
        cursor: 0,
        submit_label: b"Submit".to_vec(),
        queue_note: b"Answer the pending prompt above, or queue your follow-up below.".to_vec(),
    });
    active_chat.stop_target = Some(StopTarget {
        session_id: b"sess-1".to_vec(),
        request_id: b"req-9".to_vec(),
    });
    active_chat.queue_target = Some(GuiAgentChatQueueTarget {
        session_id: b"sess-1".to_vec(),
        request_id: b"req-9".to_vec(),
        sequence: 5,
    });
    active_chat.stop_key_hint = "\u{2325}.".as_bytes().to_vec();
    active_chat.composer_hints = vec![
        ComposerHint {
            keys: "\u{2325}.".as_bytes().to_vec(),
            action: b"stop".to_vec(),
        },
        ComposerHint {
            keys: "\u{21a9}".as_bytes().to_vec(),
            action: b"queue".to_vec(),
        },
        ComposerHint {
            keys: "\u{2303}\u{21a9}".as_bytes().to_vec(),
            action: b"send now".to_vec(),
        },
        ComposerHint {
            keys: b"esc".to_vec(),
            action: b"normal".to_vec(),
        },
    ];

    composer.present_chat(&active_chat, None, Some(frappe.roles.clone()), false);
    settle(&window);

    assert!(!capsule.has_css_class("minga-composer-insert"));
    assert!(capsule.has_css_class("minga-composer-focused"));
    assert!(stop_btn.is_visible());
    assert_eq!(stop_btn.tooltip_text().as_deref(), Some("Stop (\u{2325}.)"));
    assert!(primary_btn.is_sensitive());

    let pill_btn: gtk::Button = find_descendant(&composer.widget(), |b: &gtk::Button| {
        b.has_css_class("minga-model-pill")
    })
    .expect("model pill button exists");
    assert!(pill_btn.tooltip_text().is_none());
    let hover_popover = composer.model_hover_popover();
    let hover_child = hover_popover.child().expect("hover card child");
    let mut hover_labels = Vec::<gtk::Label>::new();
    collect_descendants(&hover_child, &mut hover_labels);
    let hover_text: String = hover_labels
        .iter()
        .map(|l| l.text().to_string())
        .collect::<Vec<_>>()
        .join(" ");
    assert!(hover_text.contains("anthropic"));
    assert!(hover_text.contains("claude-sonnet-4"));
    assert!(hover_text.contains("Medium"));
    assert!(hover_text.contains("34.2k / 200.0k"));
    assert!(hover_text.contains("SPC m m"));
    assert!(hover_text.contains("SPC m t"));

    // Click attachments, pill, primary (steering queue because a question is open), and stop
    let attach_btn: gtk::Button = find_descendant(&composer.widget(), |b: &gtk::Button| {
        b.has_css_class("minga-composer-attach")
    })
    .expect("attachments button exists");
    attach_btn.emit_clicked();
    pill_btn.emit_clicked();
    primary_btn.emit_clicked();
    stop_btn.emit_clicked();

    assert_eq!(
        sent.borrow().as_slice(),
        &[
            Outbound::GuiAction(GuiAction::ExecuteCommand {
                name: b"agent_attach_files".to_vec(),
            }),
            Outbound::GuiAction(GuiAction::ExecuteCommand {
                name: b"agent_pick_model".to_vec(),
            }),
            Outbound::GuiAction(GuiAction::AgentComposerQueue {
                prompt_generation: 42,
                attachment_offer: 7,
                kind: QueueKind::Steering,
                session_id: b"sess-1".to_vec(),
                request_id: b"req-9".to_vec(),
                sequence: 5,
            }),
            Outbound::GuiAction(GuiAction::AgentStopTurn {
                session_id: b"sess-1".to_vec(),
                request_id: b"req-9".to_vec(),
            }),
        ]
    );
    sent.borrow_mut().clear();

    // Stopping state disables Stop, shows "Stopping...", and ignores duplicate clicks.
    let mut stopping_chat = active_chat.clone();
    stopping_chat.stopping = true;
    composer.present_chat(&stopping_chat, None, Some(frappe.roles.clone()), false);
    settle(&window);
    assert!(stop_btn.is_visible());
    assert!(!stop_btn.is_sensitive());
    assert!(stop_btn.has_css_class("minga-composer-stopping"));
    assert_eq!(stop_btn.tooltip_text().as_deref(), Some("Stopping..."));
    let stop_label = find_descendant::<gtk::Label>(stop_btn.upcast_ref(), |l| {
        l.is_visible() && l.text() == "Stopping..."
    })
    .expect("Stopping... label must be visible when stopping is true");
    let stop_icon = find_descendant::<gtk::DrawingArea>(stop_btn.upcast_ref(), |i| i.is_visible())
        .expect("Stop icon must be visible when stopping is true");
    let expected_muted = frappe.roles.get(ColorRole::TextMuted);
    for (widget_name, rgba) in [
        ("Stopping... label", stop_label.color()),
        ("Stopping... icon", stop_icon.color()),
    ] {
        assert!(
            (rgba.alpha() - 1.0).abs() < 0.02,
            "{widget_name} must keep opaque muted color without disabled alpha dimming, got alpha={}",
            rgba.alpha()
        );
        assert!(
            ((rgba.red() * 255.0).round() as i16 - i16::from(expected_muted.0)).abs() <= 2
                && ((rgba.green() * 255.0).round() as i16 - i16::from(expected_muted.1)).abs() <= 2
                && ((rgba.blue() * 255.0).round() as i16 - i16::from(expected_muted.2)).abs() <= 2,
            "{widget_name} color {rgba:?} must match textMuted {expected_muted:?}"
        );
    }
    // Inactive-window (:backdrop) styling must keep disabled Stopping... text and icon opaque muted, never red.
    stop_label.set_state_flags(gtk::StateFlags::BACKDROP, false);
    stop_icon.set_state_flags(gtk::StateFlags::BACKDROP, false);
    stop_btn.set_state_flags(gtk::StateFlags::BACKDROP, false);
    for (widget_name, backdrop_rgba) in [
        ("backdrop Stopping... label", stop_label.color()),
        ("backdrop Stopping... icon", stop_icon.color()),
    ] {
        assert!(
            (backdrop_rgba.alpha() - 1.0).abs() < 0.02
                && ((backdrop_rgba.red() * 255.0).round() as i16 - i16::from(expected_muted.0))
                    .abs()
                    <= 2
                && ((backdrop_rgba.green() * 255.0).round() as i16 - i16::from(expected_muted.1))
                    .abs()
                    <= 2
                && ((backdrop_rgba.blue() * 255.0).round() as i16 - i16::from(expected_muted.2))
                    .abs()
                    <= 2,
            "{widget_name} must remain opaque textMuted {expected_muted:?}, got {backdrop_rgba:?}"
        );
    }
    stop_label.unset_state_flags(gtk::StateFlags::BACKDROP);
    stop_icon.unset_state_flags(gtk::StateFlags::BACKDROP);
    stop_btn.unset_state_flags(gtk::StateFlags::BACKDROP);
    stop_btn.emit_clicked();
    assert!(
        sent.borrow().is_empty(),
        "duplicate Stop click while stopping must not emit AgentStopTurn"
    );

    // Captures for visual verification of Stopping... across all 3 bundled themes.
    for (name, theme) in [
        ("frappe", frappe),
        ("latte", latte),
        ("astrodark", astrodark),
    ] {
        sheet.set_roles(&theme.roles);
        composer.present_chat(&stopping_chat, None, Some(theme.roles.clone()), false);
        let stopping_png = render_png(&window, column.upcast_ref(), 520, 260);
        maybe_save(
            capture_dir.as_deref(),
            &format!("composer-stopping-{name}.png"),
            &stopping_png,
        );
    }
    sheet.set_roles(&frappe.roles);
    composer.present_chat(&active_chat, None, Some(frappe.roles.clone()), false);
    assert!(stop_btn.is_sensitive());
    assert!(!stop_btn.has_css_class("minga-composer-stopping"));
    assert!(
        find_descendant::<gtk::Label>(stop_btn.upcast_ref(), |l| l.text() == "Stopping...")
            .is_some_and(|l| !l.is_visible()),
        "Stopping... label must hide when stopping settles"
    );

    // Test follow-up (no open question), idle submit, continue turn, and overflow menu items
    let mut follow_up_chat = active_chat.clone();
    follow_up_chat.question = None;
    composer.present_chat(&follow_up_chat, None, Some(frappe.roles.clone()), false);
    primary_btn.emit_clicked();

    let mut idle_submit = follow_up_chat.clone();
    idle_submit.status = 0;
    idle_submit.stop_target = None;
    idle_submit.queue_target = None;
    composer.present_chat(&idle_submit, None, Some(frappe.roles.clone()), false);
    primary_btn.emit_clicked();

    let mut continue_chat = base_chat();
    continue_chat.status = 7; // stopped -> resumable
    continue_chat.continue_target = Some(GuiAgentChatContinueTarget {
        session_id: b"sess-1".to_vec(),
        request_id: b"req-prev".to_vec(),
    });
    composer.present_chat(&continue_chat, None, Some(frappe.roles.clone()), false);
    assert_eq!(
        placeholder_lbl.text(),
        "Continue, or tell Minga what to do instead"
    );
    assert!(primary_btn.is_sensitive());
    primary_btn.emit_clicked();

    // Trigger overflow menu items
    let popover = composer
        .overflow_menu_button()
        .popover()
        .expect("overflow button has popover");
    let menu_root = popover.child().expect("popover has child");
    let mut menu_buttons = Vec::<gtk::Button>::new();
    collect_descendants(&menu_root, &mut menu_buttons);
    assert_eq!(
        menu_buttons.len(),
        11,
        "3 thinking options + 8 overflow commands = 11 menu buttons"
    );
    // Click "High" thinking option (index 2), "Draft Attachments" (index 3), "Tasks" (index 4), "Session Details" (index 7), and "Move to Project…" (index 8)
    menu_buttons[2].emit_clicked();
    menu_buttons[3].emit_clicked();
    menu_buttons[4].emit_clicked();
    menu_buttons[7].emit_clicked();
    menu_buttons[8].emit_clicked();

    assert_eq!(
        sent.borrow().as_slice(),
        &[
            Outbound::GuiAction(GuiAction::AgentComposerQueue {
                prompt_generation: 42,
                attachment_offer: 7,
                kind: QueueKind::FollowUp,
                session_id: b"sess-1".to_vec(),
                request_id: b"req-9".to_vec(),
                sequence: 5,
            }),
            Outbound::GuiAction(GuiAction::AgentComposerSubmit {
                prompt_generation: 42,
                attachment_offer: 7,
            }),
            Outbound::GuiAction(GuiAction::AgentContinueTurn {
                session_id: b"sess-1".to_vec(),
                request_id: b"req-prev".to_vec(),
            }),
            Outbound::GuiAction(GuiAction::ExecuteCommand {
                name: b"agent_thinking_high".to_vec(),
            }),
            Outbound::GuiAction(GuiAction::ExecuteCommand {
                name: b"agent_draft_attachments".to_vec(),
            }),
            Outbound::GuiAction(GuiAction::ExecuteCommand {
                name: b"agent_checklist".to_vec(),
            }),
            Outbound::GuiAction(GuiAction::ExecuteCommand {
                name: b"agent_session_details".to_vec(),
            }),
            Outbound::GuiAction(GuiAction::ExecuteCommand {
                name: b"agent_move_to_project".to_vec(),
            }),
        ]
    );
    sent.borrow_mut().clear();

    // Test text snapshot chips (section 0x20), Remove button (surface_id = 201), and quiet drop hint across 3 themes and normal/narrow widths
    {
        use minga_wire::generated::enums::DraftAttachmentKind;
        use minga_wire::generated::messages::DraftAttachmentItem;
        use minga_wire::outbound::SURFACE_AGENT_DRAFT_ATTACHMENTS;

        let mut chips_chat = base_chat();
        chips_chat.status = 0;
        chips_chat.stop_target = None;
        chips_chat.queue_target = None;
        chips_chat.draft_attachments.count = 2;
        chips_chat.draft_attachments.offer = 19;
        chips_chat.draft_attachment_items = vec![
            DraftAttachmentItem {
                row_id: 1,
                kind: DraftAttachmentKind::File,
                label: b"notes.txt".to_vec(),
                byte_size: 420,
            },
            DraftAttachmentItem {
                row_id: 2,
                kind: DraftAttachmentKind::Selection,
                label: b"lib/minga_editor/agent/image_attach.ex:197-240".to_vec(),
                byte_size: 1850,
            },
        ];

        // Empty draft rest state with quiet drop hint
        let mut empty_chat = base_chat();
        empty_chat.status = 0;
        empty_chat.stop_target = None;
        empty_chat.queue_target = None;
        empty_chat.prompt.prompt.clear();
        empty_chat.draft_attachment_items.clear();

        for (name, theme) in [
            ("astrodark", astrodark),
            ("catppuccin_frappe", frappe),
            ("catppuccin_latte", latte),
        ] {
            sheet.set_roles(&theme.roles);
            composer.present_chat(&empty_chat, None, Some(theme.roles.clone()), false);
            let empty_png = render_png(&window, column.upcast_ref(), 520, 220);
            maybe_save(
                capture_dir.as_deref(),
                &format!("6700-composer-empty-{name}.png"),
                &empty_png,
            );

            composer.present_chat(&chips_chat, None, Some(theme.roles.clone()), false);
            let pop_png = render_png(&window, column.upcast_ref(), 520, 260);
            maybe_save(
                capture_dir.as_deref(),
                &format!("6700-composer-snapshots-{name}.png"),
                &pop_png,
            );

            let narrow_png = render_png(&window, column.upcast_ref(), 300, 300);
            maybe_save(
                capture_dir.as_deref(),
                &format!("6700-composer-snapshots-narrow-{name}.png"),
                &narrow_png,
            );
        }

        sheet.set_roles(&frappe.roles);
        composer.present_chat(&chips_chat, None, Some(frappe.roles.clone()), false);
        let drop_hint: gtk::Label = find_descendant(&composer.widget(), |l: &gtk::Label| {
            l.has_css_class("minga-composer-drop-hint")
        })
        .expect("drop hint label exists");
        assert!(drop_hint.is_visible());
        assert_eq!(drop_hint.text(), "Drop images or text files");

        let remove_btns: Vec<gtk::Button> = {
            let mut out: Vec<gtk::Button> = Vec::new();
            collect_descendants(&composer.widget(), &mut out);
            out.into_iter()
                .filter(|b| b.has_css_class("minga-draft-snapshot-remove"))
                .collect()
        };
        assert_eq!(remove_btns.len(), 2);
        sent.borrow_mut().clear();
        remove_btns[0].emit_clicked();
        assert_eq!(
            sent.borrow().as_slice(),
            &[Outbound::GuiAction(GuiAction::SurfaceAction {
                surface_id: SURFACE_AGENT_DRAFT_ATTACHMENTS,
                offer: 19,
                action_id: b"remove_snapshot".to_vec(),
                row_id: 1,
            })]
        );
        sent.borrow_mut().clear();
    }

    // Test active turn queued placeholder rule
    let mut queued_hint_chat = base_chat();
    queued_hint_chat.status = 1;
    queued_hint_chat.composer_hints = vec![ComposerHint {
        keys: "\u{21a9}".as_bytes().to_vec(),
        action: b"send queued now".to_vec(),
    }];
    composer.present_chat(&queued_hint_chat, None, Some(frappe.roles.clone()), false);
    assert_eq!(
        placeholder_lbl.text(),
        "Press \u{21a9} again to send the first one now"
    );

    // Restore rich active multi-line composer for multi-theme captures
    composer.present_chat(&active_chat, None, Some(frappe.roles.clone()), false);
    let multi_frappe_png = render_png(&window, column.upcast_ref(), 420, 460);
    maybe_save(
        capture_dir.as_deref(),
        "composer-multiline-active-catppuccin_frappe.png",
        &multi_frappe_png,
    );

    // 4. Slash completion popup above composer (no layout shift, headings, 28px rows, match attrs, accept click)
    let mut slash_chat = base_chat();
    slash_chat.prompt.prompt = b"/com".to_vec();
    slash_chat.prompt.cursor_col = 4;
    slash_chat.composer_hints = vec![
        ComposerHint {
            keys: "\u{2191}\u{2193}".as_bytes().to_vec(),
            action: b"choose".to_vec(),
        },
        ComposerHint {
            keys: "\u{21e5}".as_bytes().to_vec(),
            action: b"select".to_vec(),
        },
        ComposerHint {
            keys: "\u{21a9}".as_bytes().to_vec(),
            action: b"run".to_vec(),
        },
        ComposerHint {
            keys: b"esc".to_vec(),
            action: b"close".to_vec(),
        },
    ];
    composer.present_chat(&slash_chat, None, Some(frappe.roles.clone()), false);
    let slash_list = slash_completion();
    completion.present_completion(Some(&slash_list), Some(popup_colors(&frappe.roles)));
    settle(&window);

    assert!(completion.is_open());

    let composer_bounds_open = composer
        .widget()
        .compute_bounds(&column)
        .expect("composer bounds when popup open");
    assert!(
        (composer_bounds_open.y() - composer_bounds_closed.y()).abs() < 0.5,
        "opening completion popup above composer must not shift composer y: closed={}, open={}",
        composer_bounds_closed.y(),
        composer_bounds_open.y()
    );

    let mut headings = Vec::<gtk::Label>::new();
    let mut all_labels = Vec::<gtk::Label>::new();
    collect_descendants(&completion.widget(), &mut all_labels);
    for l in &all_labels {
        if l.has_css_class("minga-completion-group") {
            assert_eq!(l.accessible_role(), gtk::AccessibleRole::Heading);
            headings.push(l.clone());
        }
    }
    let heading_texts: Vec<String> = headings.iter().map(|h| h.text().to_string()).collect();
    assert_eq!(heading_texts, vec!["Conversation", "Settings"]);

    let mut row_buttons = Vec::<gtk::Button>::new();
    collect_descendants(&completion.widget(), &mut row_buttons);
    assert_eq!(row_buttons.len(), 3);
    for (idx, row) in row_buttons.iter().enumerate() {
        assert_eq!(row.height(), 28, "completion row height must be 28px");
        assert_eq!(row.accessible_role(), gtk::AccessibleRole::Button);
        assert_eq!(row.has_css_class("minga-completion-selected"), idx == 0);
    }

    let first_name: gtk::Label =
        find_descendant(&row_buttons[0].clone().upcast(), |l: &gtk::Label| {
            l.has_css_class("minga-completion-name")
        })
        .expect("name label");
    assert!(first_name.width_request() >= 110);
    assert!(
        first_name.attributes().is_some(),
        "fuzzy match Pango attributes applied"
    );

    let first_detail: gtk::Label =
        find_descendant(&row_buttons[0].clone().upcast(), |l: &gtk::Label| {
            l.has_css_class("minga-completion-detail")
        })
        .expect("detail label");
    assert_eq!(first_detail.ellipsize(), pango::EllipsizeMode::End);

    // Click second row -> SemanticItemActivate { AgentPromptCompletionAccept, 0, "commit" }
    row_buttons[1].emit_clicked();
    assert_eq!(
        sent.borrow().as_slice(),
        &[Outbound::GuiAction(GuiAction::SemanticItemActivate {
            activation: SemanticActivation::AgentPromptCompletionAccept,
            generation: 0,
            item_id: b"commit".to_vec(),
        })]
    );
    sent.borrow_mut().clear();

    let slash_frappe_png = render_png(&window, column.upcast_ref(), 420, 460);
    maybe_save(
        capture_dir.as_deref(),
        "composer-slash-completion-catppuccin_frappe.png",
        &slash_frappe_png,
    );

    // 5. `:backdrop` state changes rendered output on both composer and completion popup
    column.set_state_flags(gtk::StateFlags::BACKDROP, false);
    let backdrop_frappe_png = render_png(&window, column.upcast_ref(), 420, 460);
    assert_ne!(
        slash_frappe_png, backdrop_frappe_png,
        ":backdrop must visibly change composer + completion popup"
    );
    maybe_save(
        capture_dir.as_deref(),
        "composer-backdrop-catppuccin_frappe.png",
        &backdrop_frappe_png,
    );
    column.unset_state_flags(gtk::StateFlags::BACKDROP);

    // 6. `@` file completion popup (middle ellipsized directory detail + right-aligned tags)
    let mut mention_chat = base_chat();
    mention_chat.prompt.prompt = b"@agent".to_vec();
    mention_chat.prompt.cursor_col = 6;
    composer.present_chat(&mention_chat, None, Some(frappe.roles.clone()), false);
    let file_list = file_completion();
    completion.present_completion(Some(&file_list), Some(popup_colors(&frappe.roles)));
    settle(&window);

    let mut file_rows = Vec::<gtk::Button>::new();
    collect_descendants(&completion.widget(), &mut file_rows);
    let file_detail: gtk::Label =
        find_descendant(&file_rows[0].clone().upcast(), |l: &gtk::Label| {
            l.has_css_class("minga-completion-detail")
        })
        .expect("file detail label");
    assert_eq!(file_detail.ellipsize(), pango::EllipsizeMode::Middle);

    let file_frappe_png = render_png(&window, column.upcast_ref(), 420, 460);
    maybe_save(
        capture_dir.as_deref(),
        "composer-file-completion-catppuccin_frappe.png",
        &file_frappe_png,
    );

    // 7. Render across the other two bundled themes (`catppuccin_latte`, `astrodark`)
    for theme in [latte, astrodark] {
        sheet.set_roles(&theme.roles);

        composer.present_chat(&empty_chat, None, Some(theme.roles.clone()), false);
        completion.present_completion(None, Some(popup_colors(&theme.roles)));
        let empty_png = render_png(&window, column.upcast_ref(), 420, 460);
        maybe_save(
            capture_dir.as_deref(),
            &format!("composer-empty-insert-{}.png", theme.id),
            &empty_png,
        );

        composer.present_chat(&active_chat, None, Some(theme.roles.clone()), false);
        let active_png = render_png(&window, column.upcast_ref(), 420, 460);
        maybe_save(
            capture_dir.as_deref(),
            &format!("composer-multiline-active-{}.png", theme.id),
            &active_png,
        );

        composer.present_chat(&slash_chat, None, Some(theme.roles.clone()), false);
        completion.present_completion(Some(&slash_list), Some(popup_colors(&theme.roles)));
        let slash_png = render_png(&window, column.upcast_ref(), 420, 460);
        maybe_save(
            capture_dir.as_deref(),
            &format!("composer-slash-completion-{}.png", theme.id),
            &slash_png,
        );

        column.set_state_flags(gtk::StateFlags::BACKDROP, false);
        let backdrop_png = render_png(&window, column.upcast_ref(), 420, 460);
        assert_ne!(
            slash_png, backdrop_png,
            ":backdrop must visibly change {}",
            theme.id
        );
        maybe_save(
            capture_dir.as_deref(),
            &format!("composer-backdrop-{}.png", theme.id),
            &backdrop_png,
        );
        column.unset_state_flags(gtk::StateFlags::BACKDROP);

        composer.present_chat(&mention_chat, None, Some(theme.roles.clone()), false);
        completion.present_completion(Some(&file_list), Some(popup_colors(&theme.roles)));
        let file_png = render_png(&window, column.upcast_ref(), 420, 460);
        maybe_save(
            capture_dir.as_deref(),
            &format!("composer-file-completion-{}.png", theme.id),
            &file_png,
        );
    }

    // 7b. Proportional shaping round-trip across narrow, wide, SCREAMING_CASE, accented, CJK, emoji, underlines, and capsules.
    {
        use minga_gtk::editor::columns::RowColumns;
        use minga_gtk::editor::source::{
            InlineObject as SourceInlineObject, Row, SpanStyle, attrs,
        };
        use minga_gtk::editor::text::{CellMetrics, FontSpec, shape_row_proportional};
        use minga_gtk::surface::agent_composer::resolve_interface_font_family;

        let ctx = composer.editor_view().pango_context();
        let font = FontSpec {
            family: resolve_interface_font_family(&ctx),
            size_px: f64::from(style::metrics::TypeStep::Title.px()),
            ..FontSpec::default()
        };
        let metrics = CellMetrics::measure(&ctx, &font);

        let shape_plain = |text: &str| {
            let row = Row {
                row_id: 1,
                content_hash: 1,
                row_type: 0,
                text: std::borrow::Cow::Borrowed(text),
                spans: Vec::new(),
                inline_objects: Vec::new(),
            };
            shape_row_proportional(&ctx, &font, &metrics, &row)
        };

        let narrow = shape_plain("iiii");
        let wide = shape_plain("WWWW");
        assert!(
            narrow.width_px < wide.width_px,
            "iiii ({}) must be narrower than WWWW ({})",
            narrow.width_px,
            wide.width_px
        );

        for sample in [
            "iiii",
            "WWWW",
            "SCREAMING_CASE",
            "caf\u{00e9} na\u{00ef}ve e\u{0301}",
            "\u{6f22}\u{5b57}\u{30c6}\u{30b9}\u{30c8}",
            "\u{1f600}\u{1f469}\u{200d}\u{1f4bb}\u{1f44d}",
        ] {
            let cols = RowColumns::new(sample);
            let shaped = shape_plain(sample);
            assert!(
                shaped.is_proportional(),
                "sample {sample:?} must be proportional"
            );
            assert_eq!(shaped.width_cols, cols.width());
            assert!(
                shaped.width_px > 0.0,
                "sample {sample:?} must have positive width"
            );

            // Round-trip every grapheme boundary col -> x -> col.
            for vc in &shaped.visual_clusters {
                let x = shaped.x_at_col(vc.start_col, metrics.cell_w);
                assert_eq!(
                    shaped.col_at_x(x + 0.1, metrics.cell_w),
                    vc.start_col,
                    "col -> x -> col round-trip failed for {sample:?} at col {} (x={x})",
                    vc.start_col
                );
                assert_eq!(
                    shaped.snap_col_at_x(x + 0.01, metrics.cell_w),
                    vc.start_col,
                    "snap_col_at_x failed for {sample:?} at col {} (x={x})",
                    vc.start_col
                );
            }
            // Wide glyphs must never split mid-glyph.
            for cluster in cols.clusters() {
                if cluster.width == 2 {
                    let (x0, w) = shaped.caret_span_at_col(cluster.col, metrics.cell_w);
                    let x1 = x0 + w;
                    assert_eq!(shaped.x_at_col(cluster.col + 1, metrics.cell_w), x0);
                    let left_hit = shaped.snap_col_at_x((x0 + x1) * 0.5 - 0.1, metrics.cell_w);
                    let right_hit = shaped.snap_col_at_x((x0 + x1) * 0.5 + 0.1, metrics.cell_w);
                    assert_eq!(left_hit, cluster.col);
                    assert_eq!(right_hit, cluster.col + 2);
                }
            }
        }

        // Underlines (/slash and @file) align exactly with shaped run bounds.
        let slash_row = Row {
            row_id: 2,
            content_hash: 2,
            row_type: 0,
            text: std::borrow::Cow::Borrowed("iiii /slash and @file end"),
            spans: vec![
                SpanStyle {
                    start_col: 5,
                    end_col: 11,
                    fg: Some(frappe.roles.get(ColorRole::Focus)),
                    bg: None,
                    attrs: attrs::UNDERLINE,
                    font_weight: 0,
                    font_id: 0,
                },
                SpanStyle {
                    start_col: 16,
                    end_col: 21,
                    fg: Some(frappe.roles.get(ColorRole::Focus)),
                    bg: None,
                    attrs: attrs::UNDERLINE,
                    font_weight: 0,
                    font_id: 0,
                },
            ],
            inline_objects: Vec::new(),
        };
        let shaped_slash = shape_row_proportional(&ctx, &font, &metrics, &slash_row);
        assert_eq!(shaped_slash.decorations.len(), 2);
        let d0 = shaped_slash.decorations[0];
        let d1 = shaped_slash.decorations[1];
        assert!(
            (d0.x - shaped_slash.x_at_col(5, metrics.cell_w)).abs() < 0.01
                && ((d0.x + d0.width) - shaped_slash.x_at_col(11, metrics.cell_w)).abs() < 0.01,
            "/slash underline must match shaped column bounds"
        );
        assert!(
            (d1.x - shaped_slash.x_at_col(16, metrics.cell_w)).abs() < 0.01
                && ((d1.x + d1.width) - shaped_slash.x_at_col(21, metrics.cell_w)).abs() < 0.01,
            "@file underline must match shaped column bounds"
        );

        // Proportional capsule sits at exact shaped column bounds and following text begins at its right edge.
        let cap_text = "hi \u{F02E9} [Image 1] ok";
        let cap_row = Row {
            row_id: 3,
            content_hash: 3,
            row_type: 0,
            text: std::borrow::Cow::Borrowed(cap_text),
            spans: Vec::new(),
            inline_objects: vec![SourceInlineObject {
                start_col: 3,
                end_col: 14,
                kind: INLINE_OBJECT_IMAGE,
                object_id: 9,
                label: "\u{F02E9} [Image 1]".to_string(),
                accessibility_label: "Image 1".to_string(),
            }],
        };
        let shaped_cap = shape_row_proportional(&ctx, &font, &metrics, &cap_row);
        assert_eq!(shaped_cap.capsules.len(), 1);
        let cap = &shaped_cap.capsules[0];
        assert!(
            (cap.x - shaped_cap.x_at_col(3, metrics.cell_w)).abs() < 0.01,
            "capsule start x must match col 3"
        );
        assert!(
            ((cap.x + cap.width) - shaped_cap.x_at_col(14, metrics.cell_w)).abs() < 0.01,
            "capsule end x must match col 14"
        );
        assert!(
            shaped_cap.width_px > cap.x + cap.width,
            "trailing text after capsule must advance past capsule right edge"
        );

        // Click hit-testing inside the live proportional EditorView targets the glyph under the pointer (not next char).
        let mut hit_chat = base_chat();
        hit_chat.prompt.prompt = b"iiiiWWWW".to_vec();
        hit_chat.prompt.cursor_line = 0;
        hit_chat.prompt.cursor_col = 4;
        hit_chat.prompt.visible_rows = 1;
        composer.present_chat(&hit_chat, None, Some(frappe.roles.clone()), false);
        settle(&window);
        let hit_shaped = shape_plain("iiiiWWWW");
        let (w_x, w_width) = hit_shaped.caret_span_at_col(4, metrics.cell_w);
        let w_three_quarters = w_x + w_width * 0.75;
        let clicked_w = composer
            .editor_view()
            .cell_at(w_three_quarters, metrics.pitch * 0.5);
        assert_eq!(clicked_w.row, 0);
        assert_eq!(
            clicked_w.col, 4,
            "clicking 3/4 across first 'W' in 'iiiiWWWW' must hit col 4, not col 5"
        );
        // Insertion/drop-caret snapping still uses the nearest boundary.
        let (snapped_w, _) = composer
            .editor_view()
            .snapped_cell_at(w_three_quarters, metrics.pitch * 0.5);
        assert_eq!(
            snapped_w.col, 5,
            "snapped_cell_at 3/4 across first 'W' must snap to insertion boundary col 5"
        );

        // Right-to-left Hebrew draft preserves distinct visual cluster positions for caret and hit-testing.
        let rtl_text = "\u{05e9}\u{05dc}\u{05d5}\u{05dd}"; // שלום
        let mut rtl_chat = base_chat();
        rtl_chat.prompt.prompt = rtl_text.as_bytes().to_vec();
        rtl_chat.prompt.cursor_line = 0;
        rtl_chat.prompt.cursor_col = 0;
        rtl_chat.prompt.visible_rows = 1;
        composer.present_chat(&rtl_chat, None, Some(frappe.roles.clone()), false);
        settle(&window);
        let rtl_shaped = shape_plain(rtl_text);
        let xs: Vec<f64> = (0..4)
            .map(|c| rtl_shaped.x_at_col(c, metrics.cell_w))
            .collect();
        for i in 0..xs.len() {
            for j in (i + 1)..xs.len() {
                assert!(
                    (xs[i] - xs[j]).abs() > 0.5,
                    "RTL logical cols {i} and {j} in {rtl_text:?} collapsed to same x: {xs:?}"
                );
            }
            let (gx, gw) = rtl_shaped.caret_span_at_col(i as u32, metrics.cell_w);
            assert!(gw > 0.5, "RTL glyph {i} must have positive width");
            let hit = composer
                .editor_view()
                .cell_at(gx + gw * 0.5, metrics.pitch * 0.5);
            assert_eq!(
                hit.col,
                i as u32,
                "clicking RTL glyph {i} at x={} must hit logical col {i}, got {}",
                gx + gw * 0.5,
                hit.col
            );
        }
        let rtl_sel = rtl_shaped.x_ranges_for_cols(0, 2, metrics.cell_w);
        assert!(
            !rtl_sel.is_empty() && rtl_sel.iter().all(|&(_, w)| w > 0.5),
            "RTL selection range 0..2 must produce positive-width visual span, got {rtl_sel:?}"
        );
        // Mounted RTL Insert beam at logical end (col 4) sits at the visual left edge (x = 0),
        // and Insert beam at logical start (col 0) sits at the visual right edge (width_px).
        let mut rtl_insert_end = rtl_chat.clone();
        rtl_insert_end.prompt.cursor_col = 4;
        rtl_insert_end.prompt.vim_mode = 1; // INSERT (Beam)
        composer.present_chat(&rtl_insert_end, None, Some(frappe.roles.clone()), false);
        settle(&window);
        let end_beam = composer
            .editor_view()
            .caret_rect()
            .expect("RTL end Insert beam has caret_rect");
        assert_eq!(
            end_beam.x(),
            0,
            "RTL Insert beam at logical end (col 4) must sit at visual left edge x=0, got {}",
            end_beam.x()
        );
        // Dropping at the visual left edge (x=0) snaps to logical end (col 4) at x=0.
        let (drop_end_cell, drop_end_caret) = composer
            .editor_view()
            .snapped_cell_at(0.0, metrics.pitch * 0.5);
        assert_eq!(
            drop_end_cell.col, 4,
            "dropping at visual left edge of RTL draft must snap to col 4 (after final letter)"
        );
        assert!(
            drop_end_caret.is_some_and(|(cx, _, _)| cx.abs() < 0.01),
            "drop caret at logical end of RTL draft must sit at x=0, got {drop_end_caret:?}"
        );
        // Dropping at the visual right edge snaps to logical start (col 0) at width_px.
        let (drop_start_cell, drop_start_caret) = composer
            .editor_view()
            .snapped_cell_at(rtl_shaped.width_px, metrics.pitch * 0.5);
        assert_eq!(
            drop_start_cell.col, 0,
            "dropping at visual right edge of RTL draft must snap to col 0 (before first letter)"
        );
        assert!(
            drop_start_caret.is_some_and(|(cx, _, _)| (cx - rtl_shaped.width_px).abs() < 0.5),
            "drop caret at logical start of RTL draft must sit at width_px ({}), got {drop_start_caret:?}",
            rtl_shaped.width_px
        );
        // Insert beam at logical start (col 0) sits at visual right edge (width_px).
        let mut rtl_insert_start = rtl_chat.clone();
        rtl_insert_start.prompt.cursor_col = 0;
        rtl_insert_start.prompt.vim_mode = 1; // INSERT (Beam)
        composer.present_chat(&rtl_insert_start, None, Some(frappe.roles.clone()), false);
        settle(&window);
        let start_beam = composer
            .editor_view()
            .caret_rect()
            .expect("RTL start Insert beam has caret_rect");
        assert!(
            (f64::from(start_beam.x()) - rtl_shaped.width_px).abs() <= 1.0,
            "RTL Insert beam at logical start (col 0) must sit at visual right edge ({}), got {}",
            rtl_shaped.width_px,
            start_beam.x()
        );

        // Committed capsule after RTL draft (logical col 4) must draw on the visual LEFT (x=0),
        // matching the drop marker at x=0, while a capsule before RTL draft (col 0) draws on the visual RIGHT.
        struct RtlCapsuleSource {
            row: Row<'static>,
        }
        impl minga_gtk::editor::EditorSource for RtlCapsuleSource {
            fn row_count(&self) -> usize {
                1
            }
            fn row(&self, index: usize) -> Option<Row<'_>> {
                (index == 0).then(|| self.row.clone())
            }
            fn row_identity(&self, index: usize) -> Option<(u64, u32)> {
                (index == 0).then_some((self.row.row_id, self.row.content_hash))
            }
            fn top_row(&self) -> usize {
                0
            }
            fn caret(&self) -> Option<minga_gtk::editor::source::Caret> {
                None
            }
            fn content_epoch(&self) -> u32 {
                123
            }
        }
        let rtl_after_text = "\u{05e9}\u{05dc}\u{05d5}\u{05dd}\u{F02E9} [Image 1]";
        let rtl_after_row = Row {
            row_id: 21,
            content_hash: 21,
            row_type: 0,
            text: std::borrow::Cow::Borrowed(rtl_after_text),
            spans: Vec::new(),
            inline_objects: vec![SourceInlineObject {
                start_col: 4,
                end_col: 15,
                kind: INLINE_OBJECT_IMAGE,
                object_id: 21,
                label: "\u{F02E9} [Image 1]".to_string(),
                accessibility_label: "Image 1".to_string(),
            }],
        };
        let shaped_after = shape_row_proportional(&ctx, &font, &metrics, &rtl_after_row);
        composer.editor_view().set_source(Rc::new(RtlCapsuleSource {
            row: rtl_after_row.clone(),
        }));
        settle(&window);
        let after_bounds = composer
            .editor_view()
            .capsule_bounds(21)
            .expect("committed RTL-end capsule has drawn bounds");
        assert_eq!(
            after_bounds.x(),
            0,
            "capsule dropped at logical end (col 4) of RTL draft must draw on visual left (x=0), got {}",
            after_bounds.x()
        );
        assert!(
            shaped_after.x_at_col(0, metrics.cell_w) >= f64::from(after_bounds.width()) - 1.0,
            "RTL text must sit to the right of the visual-left capsule: text_x={}, cap_w={}",
            shaped_after.x_at_col(0, metrics.cell_w),
            after_bounds.width()
        );

        let rtl_before_text = "\u{F02E9} [Image 1]\u{05e9}\u{05dc}\u{05d5}\u{05dd}";
        let rtl_before_row = Row {
            row_id: 22,
            content_hash: 22,
            row_type: 0,
            text: std::borrow::Cow::Borrowed(rtl_before_text),
            spans: Vec::new(),
            inline_objects: vec![SourceInlineObject {
                start_col: 0,
                end_col: 11,
                kind: INLINE_OBJECT_IMAGE,
                object_id: 22,
                label: "\u{F02E9} [Image 1]".to_string(),
                accessibility_label: "Image 1".to_string(),
            }],
        };
        composer.editor_view().set_source(Rc::new(RtlCapsuleSource {
            row: rtl_before_row,
        }));
        settle(&window);
        let before_bounds = composer
            .editor_view()
            .capsule_bounds(22)
            .expect("committed RTL-start capsule has drawn bounds");
        assert!(
            f64::from(before_bounds.x()) >= rtl_shaped.width_px - 1.0,
            "capsule dropped at logical start (col 0) of RTL draft must draw on visual right (>= {}), got {}",
            rtl_shaped.width_px,
            before_bounds.x()
        );

        // Mixed LTR+RTL draft ("abc שלום"): preview marker and committed capsule must agree
        // both at the bidi seam (col 4, left edge of Hebrew word) and at paragraph end (col 8, visual right).
        let mixed_text = "abc \u{05e9}\u{05dc}\u{05d5}\u{05dd}";
        let mixed_row = Row {
            row_id: 23,
            content_hash: 23,
            row_type: 0,
            text: std::borrow::Cow::Borrowed(mixed_text),
            spans: Vec::new(),
            inline_objects: Vec::new(),
        };
        let shaped_mixed = shape_row_proportional(&ctx, &font, &metrics, &mixed_row);
        composer
            .editor_view()
            .set_source(Rc::new(RtlCapsuleSource { row: mixed_row }));
        settle(&window);
        let seam_x = shaped_mixed.insertion_x_at_col(4, metrics.cell_w);
        let (seam_cell, seam_caret) = composer
            .editor_view()
            .snapped_cell_at(seam_x, metrics.pitch * 0.5);
        assert_eq!(seam_cell.col, 4);
        let seam_marker_x = seam_caret.expect("seam drop caret").0;
        assert!((seam_marker_x - seam_x).abs() < 0.5);

        let mixed_seam_text = "abc \u{F02E9} [Image 1]\u{05e9}\u{05dc}\u{05d5}\u{05dd}";
        let mixed_seam_row = Row {
            row_id: 24,
            content_hash: 24,
            row_type: 0,
            text: std::borrow::Cow::Borrowed(mixed_seam_text),
            spans: Vec::new(),
            inline_objects: vec![SourceInlineObject {
                start_col: 4,
                end_col: 15,
                kind: INLINE_OBJECT_IMAGE,
                object_id: 24,
                label: "\u{F02E9} [Image 1]".to_string(),
                accessibility_label: "Image 1".to_string(),
            }],
        };
        composer.editor_view().set_source(Rc::new(RtlCapsuleSource {
            row: mixed_seam_row,
        }));
        settle(&window);
        let mixed_seam_bounds = composer
            .editor_view()
            .capsule_bounds(24)
            .expect("committed mixed-seam capsule has drawn bounds");
        assert!(
            (f64::from(mixed_seam_bounds.x()) - seam_marker_x).abs() <= 1.0,
            "committed capsule at bidi seam (col 4) must match preview marker ({seam_marker_x}), got {}",
            mixed_seam_bounds.x()
        );

        let mixed_end_row = Row {
            row_id: 25,
            content_hash: 25,
            row_type: 0,
            text: std::borrow::Cow::Borrowed(mixed_text),
            spans: Vec::new(),
            inline_objects: Vec::new(),
        };
        composer
            .editor_view()
            .set_source(Rc::new(RtlCapsuleSource { row: mixed_end_row }));
        settle(&window);
        let (end_cell, end_caret) = composer
            .editor_view()
            .snapped_cell_at(shaped_mixed.width_px, metrics.pitch * 0.5);
        assert_eq!(end_cell.col, 8);
        let end_marker_x = end_caret.expect("mixed end drop caret").0;
        assert!((end_marker_x - shaped_mixed.width_px).abs() < 0.5);

        let mixed_end_cap_text = "abc \u{05e9}\u{05dc}\u{05d5}\u{05dd}\u{F02E9} [Image 1]";
        let mixed_end_cap_row = Row {
            row_id: 26,
            content_hash: 26,
            row_type: 0,
            text: std::borrow::Cow::Borrowed(mixed_end_cap_text),
            spans: Vec::new(),
            inline_objects: vec![SourceInlineObject {
                start_col: 8,
                end_col: 19,
                kind: INLINE_OBJECT_IMAGE,
                object_id: 26,
                label: "\u{F02E9} [Image 1]".to_string(),
                accessibility_label: "Image 1".to_string(),
            }],
        };
        composer.editor_view().set_source(Rc::new(RtlCapsuleSource {
            row: mixed_end_cap_row,
        }));
        settle(&window);
        let mixed_end_bounds = composer
            .editor_view()
            .capsule_bounds(26)
            .expect("committed mixed-end capsule has drawn bounds");
        assert!(
            (f64::from(mixed_end_bounds.x()) - end_marker_x).abs() <= 1.0,
            "committed capsule at mixed paragraph end (col 8) must match preview marker ({end_marker_x}), got {}",
            mixed_end_bounds.x()
        );

        // Mixed LTR+RTL+LTR draft ("abc שלום xyz"): both boundaries around the Hebrew run
        // (col 4 on the left, col 8 between Hebrew and " xyz") must be distinct, reachable, and match committed capsules.
        let tri_text = "abc \u{05e9}\u{05dc}\u{05d5}\u{05dd} xyz";
        let tri_row = Row {
            row_id: 27,
            content_hash: 27,
            row_type: 0,
            text: std::borrow::Cow::Borrowed(tri_text),
            spans: Vec::new(),
            inline_objects: Vec::new(),
        };
        let shaped_tri = shape_row_proportional(&ctx, &font, &metrics, &tri_row);
        composer
            .editor_view()
            .set_source(Rc::new(RtlCapsuleSource { row: tri_row }));
        settle(&window);
        let tri_left_seam_x = shaped_tri.insertion_x_at_col(4, metrics.cell_w);
        let tri_right_seam_x = shaped_tri.insertion_x_at_col(8, metrics.cell_w);
        assert!(
            (tri_right_seam_x - tri_left_seam_x) > 10.0,
            "both seams around Hebrew run in {tri_text:?} must be distinct: left={tri_left_seam_x}, right={tri_right_seam_x}"
        );
        let (tri_left_cell, _) = composer
            .editor_view()
            .snapped_cell_at(tri_left_seam_x, metrics.pitch * 0.5);
        assert_eq!(tri_left_cell.col, 4);
        let (tri_right_cell, tri_right_caret) = composer
            .editor_view()
            .snapped_cell_at(tri_right_seam_x, metrics.pitch * 0.5);
        assert_eq!(
            tri_right_cell.col, 8,
            "dropping between Hebrew word and following English phrase must select col 8, got {}",
            tri_right_cell.col
        );
        let tri_right_marker_x = tri_right_caret.expect("tri right seam drop caret").0;
        let tri_cap_text = "abc \u{05e9}\u{05dc}\u{05d5}\u{05dd}\u{F02E9} [Image 1] xyz";
        let tri_cap_row = Row {
            row_id: 28,
            content_hash: 28,
            row_type: 0,
            text: std::borrow::Cow::Borrowed(tri_cap_text),
            spans: Vec::new(),
            inline_objects: vec![SourceInlineObject {
                start_col: 8,
                end_col: 19,
                kind: INLINE_OBJECT_IMAGE,
                object_id: 28,
                label: "\u{F02E9} [Image 1]".to_string(),
                accessibility_label: "Image 1".to_string(),
            }],
        };
        composer
            .editor_view()
            .set_source(Rc::new(RtlCapsuleSource { row: tri_cap_row }));
        settle(&window);
        let tri_cap_bounds = composer
            .editor_view()
            .capsule_bounds(28)
            .expect("committed tri seam capsule has drawn bounds");
        assert!(
            (f64::from(tri_cap_bounds.x()) - tri_right_marker_x).abs() <= 1.0,
            "committed capsule at col 8 in {tri_text:?} must match preview marker ({tri_right_marker_x}), got {}",
            tri_cap_bounds.x()
        );

        // Fixed-grid shape_row must stay non-proportional so code editor line annotations anchor past the text (not at 0 px).
        let mono_font = FontSpec {
            family: "monospace".into(),
            size_px: 13.0,
            ..FontSpec::default()
        };
        let mono_metrics = CellMetrics::measure(&ctx, &mono_font);
        let code_row = Row {
            row_id: 10,
            content_hash: 10,
            row_type: 0,
            text: std::borrow::Cow::Borrowed("let total = 42;"),
            spans: Vec::new(),
            inline_objects: Vec::new(),
        };
        let shaped_code =
            minga_gtk::editor::text::shape_row(&ctx, &mono_font, &mono_metrics, &code_row);
        assert!(
            !shaped_code.is_proportional(),
            "fixed-grid shape_row must keep proportional == false"
        );
        let expected_end = f64::from(shaped_code.width_cols) * mono_metrics.cell_w;
        assert!(
            expected_end > 0.0
                && (shaped_code.end_x(mono_metrics.cell_w) - expected_end).abs() < 0.001,
            "fixed-grid line annotation anchor must be {expected_end} px, got {}",
            shaped_code.end_x(mono_metrics.cell_w)
        );

        // Wrap metrics must never underestimate the drawn width of full-run shaped drafts with the desktop font.
        let wrap_metrics = minga_gtk::surface::agent_composer::measure_proportional_metrics(
            &ctx,
            &font,
            f64::from(composer.editor_view().width().max(425)),
        )
        .expect("desktop wrap metrics");
        for sample in [
            "A".repeat(48),
            "V".repeat(48),
            "W".repeat(48),
            "AVAWATOY".repeat(6),
            "ABCDEFGHIJKLMNOPQRSTUVWXYZABCDEFGHIJKLMNOPQRSTUV".to_string(),
        ] {
            let oracle_px: f64 = sample
                .bytes()
                .map(|b| f64::from(wrap_metrics.ascii_advances[(b - 0x20) as usize]) / 10.0)
                .sum();
            let drawn = shape_plain(&sample);
            assert!(
                oracle_px + 0.001 >= drawn.width_px,
                "wrap estimate ({oracle_px} px) underestimated drawn width ({} px) for {sample:?}",
                drawn.width_px
            );
        }
    }

    // 7c. Render proportional specimen (including real underlined /slash and @file spans, selection, and wide/narrow block cursor) across all three bundled themes for side-by-side visual inspection.
    {
        use minga_gtk::editor::source::{Row, SpanStyle, attrs};
        struct SpecimenSource {
            rows: Vec<(String, Vec<SpanStyle>)>,
            caret: Option<minga_gtk::editor::source::Caret>,
            selection: Option<minga_gtk::editor::source::Selection>,
        }
        impl minga_gtk::editor::EditorSource for SpecimenSource {
            fn row_count(&self) -> usize {
                self.rows.len()
            }
            fn row(&self, index: usize) -> Option<Row<'_>> {
                let (text, spans) = self.rows.get(index)?;
                Some(Row {
                    row_id: (index + 1) as u64,
                    content_hash: (index + 1) as u32,
                    row_type: 0,
                    text: std::borrow::Cow::Borrowed(text),
                    spans: spans.clone(),
                    inline_objects: Vec::new(),
                })
            }
            fn row_identity(&self, index: usize) -> Option<(u64, u32)> {
                (index < self.rows.len()).then_some(((index + 1) as u64, (index + 1) as u32))
            }
            fn top_row(&self) -> usize {
                0
            }
            fn caret(&self) -> Option<minga_gtk::editor::source::Caret> {
                self.caret
            }
            fn selection(&self) -> Option<minga_gtk::editor::source::Selection> {
                self.selection
            }
            fn content_epoch(&self) -> u32 {
                99
            }
        }
        let mut specimen_chat = base_chat();
        specimen_chat.prompt = ChatPrompt {
            prompt: "iiiiWWWW SCREAMING_CASE caf\u{00e9} e\u{0301} \u{6f22}\u{5b57} \u{1f600}\nUse /compact on @agent_composer.rs for prose.\nNormal cursor & selection check line."
                .as_bytes()
                .to_vec(),
            line_count: 3,
            cursor_line: 1,
            cursor_col: 4,
            vim_mode: 0, // NORMAL
            visible_rows: 3,
        };
        completion.present_completion(None, None);
        for theme in [astrodark, frappe, latte] {
            let focus = theme.roles.get(ColorRole::Focus);
            let source =
                Rc::new(SpecimenSource {
                    rows: vec![
                    (
                        "iiiiWWWW SCREAMING_CASE caf\u{00e9} e\u{0301} \u{6f22}\u{5b57} \u{1f600}"
                            .to_string(),
                        Vec::new(),
                    ),
                    (
                        "Use /compact on @agent_composer.rs for prose.".to_string(),
                        vec![
                            SpanStyle {
                                start_col: 4,
                                end_col: 12,
                                fg: Some(focus),
                                bg: None,
                                attrs: attrs::UNDERLINE,
                                font_weight: 0,
                                font_id: 0,
                            },
                            SpanStyle {
                                start_col: 16,
                                end_col: 34,
                                fg: Some(focus),
                                bg: None,
                                attrs: attrs::UNDERLINE,
                                font_weight: 0,
                                font_id: 0,
                            },
                        ],
                    ),
                    ("Normal cursor & selection check line.".to_string(), Vec::new()),
                ],
                    caret: Some(minga_gtk::editor::source::Caret {
                        row: 1,
                        col: 4,
                        shape: minga_wire::hand::set_cursor_shape::CursorShape::Block,
                    }),
                    selection: Some(minga_gtk::editor::source::Selection {
                        kind: minga_gtk::editor::source::SelectionKind::Char,
                        start_row: 2,
                        start_col: 7,
                        end_row: 2,
                        end_col: 25,
                    }),
                });
            sheet.set_roles(&theme.roles);
            composer.present_chat(&specimen_chat, None, Some(theme.roles.clone()), false);
            composer.editor_view().set_source(source);
            let specimen_png = render_png(&window, column.upcast_ref(), 420, 460);
            maybe_save(
                capture_dir.as_deref(),
                &format!("composer-proportional-specimen-{}.png", theme.id),
                &specimen_png,
            );
        }
        sheet.set_roles(&frappe.roles);
    }

    window.destroy();

    // 8. Mounted AgentSurface + EditorSurface integration: single owner for PROMPT_WINDOW_ID (65_534).
    sheet.set_roles(&frappe.roles);
    let integ_sent = Rc::new(RefCell::new(Vec::<Outbound>::new()));
    let integ_log = Rc::clone(&integ_sent);
    let integ_sink = IntentSink::new(move |m| {
        integ_log.borrow_mut().push(m.clone());
        true
    });

    let editor_surface = EditorSurface::new(integ_sink.clone());
    let agent_surface = AgentSurface::new(SurfaceKind::AgentChat, integ_sink);
    agent_surface.set_theme(
        frappe.roles.clone(),
        minga_gtk::editor::EditorTheme::from_roles(&frappe.roles),
    );
    let chat_impl = agent_surface
        .as_chat()
        .expect("AgentChat exposes AgentChatSurface");
    assert!(!chat_impl.composer_slot().is_visible());

    let host_overlay = gtk::Overlay::builder()
        .hexpand(true)
        .vexpand(true)
        .css_classes(["minga-surface"])
        .build();
    host_overlay.set_child(Some(&editor_surface.widget()));
    host_overlay.add_overlay(&agent_surface.widget());

    let integ_win = gtk::Window::builder()
        .default_width(520)
        .default_height(560)
        .decorated(false)
        .child(&host_overlay)
        .build();
    integ_win.present();

    let mut model = Model::new();
    let mut chrome = Chrome::default();
    let frappe_theme_cmd = {
        let mut by_slot: std::collections::HashMap<u8, (u8, u8, u8)> = ColorRole::ALL
            .iter()
            .map(|r| {
                let c = frappe.roles.get(*r);
                (r.slot(), (c.0, c.1, c.2))
            })
            .collect();
        let bg = frappe.roles.get(ColorRole::Surface);
        let fg = frappe.roles.get(ColorRole::Text);
        let muted = frappe.roles.get(ColorRole::TextMuted);
        let sel = minga_gtk::editor::EditorTheme::from_roles(&frappe.roles).selection;
        by_slot.insert(0x01, (bg.0, bg.1, bg.2));
        by_slot.insert(0x02, (fg.0, fg.1, fg.2));
        by_slot.insert(0x50, (muted.0, muted.1, muted.2));
        by_slot.insert(0x5B, (sel.0, sel.1, sel.2));
        let slots = theme_slots(1)
            .into_iter()
            .map(|mut s| {
                if let Some(&(r, g, b)) = by_slot.get(&s.slot_id) {
                    s.r = r;
                    s.g = g;
                    s.b = b;
                }
                s
            })
            .collect();
        Command::GuiTheme(GuiTheme { slots })
    };
    let publish = |model: &mut Model, chrome: &mut Chrome, seq: u32, cmds: Vec<Command>| {
        let mut all = vec![frappe_theme_cmd.clone()];
        all.extend(cmds);
        let rf = ReferenceFrame::committed(1, seq, 0, all);
        let minga_reference::FrameEnd::Commit(commit) = rf.end() else {
            unreachable!()
        };
        let frame = Frame {
            begin: rf.begin(),
            commands: rf.commands(),
            end: FrameEnd::Commit(commit),
        };
        let (status, staged) = model.apply_staged(&frame, |next, f| chrome.stage(next, f));
        assert!(matches!(status, Some(minga_model::Status::Applied(_))));
        *chrome = staged.expect("frame staged").chrome;
    };

    publish(
        &mut model,
        &mut chrome,
        1,
        vec![
            full_window(&text_window(
                1,
                4,
                StoreMode::Resident,
                &["defmodule Demo do", "  def hi, do: :ok", "end"],
            )),
            full_window(&text_window(
                PROMPT_WINDOW_ID,
                2,
                StoreMode::Resident,
                &["/com"],
            )),
            Command::GuiTextPresentation(GuiTextPresentation {
                window_id: 1,
                presentation_id: 101,
            }),
            Command::GuiTextPresentation(GuiTextPresentation {
                window_id: PROMPT_WINDOW_ID,
                presentation_id: 777,
            }),
            Command::GuiFocusOwner(GuiFocusOwner {
                responder: 0,
                surface: 2,
                window_id: u32::from(PROMPT_WINDOW_ID),
                generation: 88,
            }),
            Command::GuiAgentChat(GuiAgentChat {
                sections: vec![
                    AgentChatSection::Header(GuiAgentChatHeader {
                        visible: 1,
                        status: 0,
                    }),
                    AgentChatSection::Model {
                        model: b"anthropic:claude-sonnet-4".to_vec(),
                    },
                    AgentChatSection::ModelPill(GuiAgentChatModelPill {
                        label: "claude-sonnet-4 \u{00b7} medium".as_bytes().to_vec(),
                    }),
                    AgentChatSection::InputFocused(true),
                    AgentChatSection::Prompt(ChatPrompt {
                        prompt: b"/com".to_vec(),
                        line_count: 1,
                        cursor_line: 0,
                        cursor_col: 4,
                        vim_mode: 1,
                        visible_rows: 1,
                    }),
                    AgentChatSection::PromptPresentation(GuiAgentChatPromptPresentation {
                        generation: 88,
                    }),
                    AgentChatSection::Completion(PromptCompletion::Visible(slash_completion())),
                ],
            }),
            Command::GuiAgentTranscript(Transcript {
                epoch: 1,
                truncated: false,
                update: TranscriptUpdate::FullReplace,
                messages: vec![
                    TranscriptMessage {
                        id: 1,
                        body: MessageBody::User {
                            text: b"Explain how window 65534 is owned in GTK.".to_vec(),
                        },
                    },
                    TranscriptMessage {
                        id: 2,
                        body: MessageBody::User {
                            text: b"Check the slash completion popup placement too.".to_vec(),
                        },
                    },
                ],
            }),
        ],
    );

    let presented = Presented {
        committed: model.committed(),
        chrome: &chrome,
    };
    assert_eq!(active_window(presented), Some(1));

    integ_sent.borrow_mut().clear();
    editor_surface.present(presented);
    agent_surface.present(presented);
    settle(&integ_win);

    // Each pane activates its own lease. The editor activates at draw, independently of the composer.
    let mut leases: Vec<(u16, u64, PresentationLifetime)> = integ_sent
        .borrow()
        .iter()
        .filter_map(|m| match m {
            Outbound::TextPresentationState(TextPresentationState {
                window_id,
                presentation_id,
                state,
            }) => Some((*window_id, *presentation_id, *state)),
            _ => None,
        })
        .collect();
    leases.sort_unstable_by_key(|(window_id, _, _)| *window_id);
    assert_eq!(
        leases,
        vec![
            (1, 101, PresentationLifetime::Active),
            (PROMPT_WINDOW_ID, 777, PresentationLifetime::Active),
        ]
    );

    assert!(chat_impl.composer_slot().is_visible());
    assert!(chat_impl.composer().is_open());
    assert!(chat_impl.completion().is_open());
    assert!(
        chat_impl.composer().editor_view().has_focus(),
        "focused composer must hold GTK focus without EditorSurface stealing it"
    );

    let mounted_png = render_png(&integ_win, host_overlay.upcast_ref(), 520, 560);
    maybe_save(
        capture_dir.as_deref(),
        "agent-mounted-chat-composer-catppuccin_frappe.png",
        &mounted_png,
    );

    // 10b. Collapsed paste capsule alongside an image marker in the live GTK composer:
    // verify Insert (rest), Normal (cursor on paste capsule), and Visual (selection over paste capsule) all render distinctly.
    let capsule_window = |cursor_row: u16,
                          cursor_col: u16,
                          cursor_shape: u8,
                          selection: Option<GuiWindowContentSelection>| {
        let mut win = text_window(
            PROMPT_WINDOW_ID,
            3,
            StoreMode::Windowed,
            &[
                "Compare \u{F02E9} [Image 1] with this trace:",
                "\u{F018F} [pasted 12 lines]",
            ],
        );
        let capsule_fg = 0xC6_D0_F5;
        let capsule_bg = 0x4E_53_69;
        win.rows[0].spans.push(Span {
            start_col: 8,
            end_col: 19,
            fg: capsule_fg,
            bg: capsule_bg,
            attrs: 0,
            font_weight: 0,
            font_id: 0,
        });
        win.rows[0].inline_objects.push(InlineObject {
            start_col: 8,
            end_col: 19,
            kind: INLINE_OBJECT_IMAGE,
            object_id: 1,
            label: "\u{F02E9} [Image 1]".as_bytes().to_vec(),
            accessibility_label: b"Image 1, before.png, PNG, 10 kilobytes".to_vec(),
        });
        win.rows[0].content_hash = content_hash(&win.rows[0]);
        win.rows[1].spans.push(Span {
            start_col: 0,
            end_col: 19,
            fg: capsule_fg,
            bg: capsule_bg,
            attrs: 0,
            font_weight: 0,
            font_id: 0,
        });
        win.rows[1].inline_objects.push(InlineObject {
            start_col: 0,
            end_col: 19,
            kind: INLINE_OBJECT_PASTE,
            object_id: 0x10000,
            label: "\u{F018F} [pasted 12 lines]".as_bytes().to_vec(),
            accessibility_label: b"Pasted 12 lines".to_vec(),
        });
        win.rows[1].content_hash = content_hash(&win.rows[1]);
        win.cursor = Cursor {
            visible: true,
            row: cursor_row,
            col: cursor_col,
            shape: cursor_shape,
        };
        win.selection = selection;
        win
    };
    let present_capsules = |model: &mut Model,
                            chrome: &mut Chrome,
                            seq: u32,
                            vim_mode: u8,
                            win: &minga_reference::state::Window| {
        publish(
            model,
            chrome,
            seq,
            vec![
                full_window(&text_window(
                    1,
                    4,
                    StoreMode::Resident,
                    &["defmodule Demo do", "  def hi, do: :ok", "end"],
                )),
                full_window(win),
                Command::GuiTextPresentation(GuiTextPresentation {
                    window_id: 1,
                    presentation_id: 101,
                }),
                Command::GuiTextPresentation(GuiTextPresentation {
                    window_id: PROMPT_WINDOW_ID,
                    presentation_id: 777,
                }),
                Command::GuiFocusOwner(GuiFocusOwner {
                    responder: 0,
                    surface: 2,
                    window_id: u32::from(PROMPT_WINDOW_ID),
                    generation: 88,
                }),
                Command::GuiAgentChat(GuiAgentChat {
                    sections: vec![
                        AgentChatSection::Header(GuiAgentChatHeader {
                            visible: 1,
                            status: 0,
                        }),
                        AgentChatSection::Model {
                            model: b"anthropic:claude-sonnet-4".to_vec(),
                        },
                        AgentChatSection::ModelPill(GuiAgentChatModelPill {
                            label: "claude-sonnet-4 \u{00b7} medium".as_bytes().to_vec(),
                        }),
                        AgentChatSection::InputFocused(true),
                        AgentChatSection::Prompt(ChatPrompt {
                            prompt: b"Compare [Image 1] with this trace:\n\0PASTE:0".to_vec(),
                            line_count: 2,
                            cursor_line: win.cursor.row,
                            cursor_col: win.cursor.col,
                            vim_mode,
                            visible_rows: 2,
                        }),
                        AgentChatSection::PromptPresentation(GuiAgentChatPromptPresentation {
                            generation: 88,
                        }),
                    ],
                }),
            ],
        );
        let p = Presented {
            committed: model.committed(),
            chrome: &*chrome,
        };
        editor_surface.present(p);
        agent_surface.present(p);
        render_png(
            &integ_win,
            chat_impl.composer().widget().upcast_ref(),
            480,
            140,
        )
    };

    let paste_insert_png = present_capsules(
        &mut model,
        &mut chrome,
        2,
        1,
        &capsule_window(1, 19, 1, None),
    );
    maybe_save(
        capture_dir.as_deref(),
        "composer-paste-capsule-insert-catppuccin_frappe.png",
        &paste_insert_png,
    );

    let paste_cursor_png = present_capsules(
        &mut model,
        &mut chrome,
        3,
        0,
        &capsule_window(1, 0, 0, None),
    );
    maybe_save(
        capture_dir.as_deref(),
        "composer-paste-capsule-cursor-catppuccin_frappe.png",
        &paste_cursor_png,
    );

    let paste_visual_png = present_capsules(
        &mut model,
        &mut chrome,
        4,
        2,
        &capsule_window(
            0,
            0,
            0,
            Some(GuiWindowContentSelection {
                type_: 1,
                start_row: 0,
                start_col: 0,
                end_row: 1,
                end_col: 19,
            }),
        ),
    );
    maybe_save(
        capture_dir.as_deref(),
        "composer-paste-capsule-visual-catppuccin_frappe.png",
        &paste_visual_png,
    );
    assert_ne!(
        paste_insert_png, paste_cursor_png,
        "block cursor on paste capsule must change rendered pixels"
    );
    assert_ne!(
        paste_insert_png, paste_visual_png,
        "Visual selection on paste capsule must change rendered pixels"
    );
    assert_ne!(
        paste_cursor_png, paste_visual_png,
        "cursor and Visual selection on paste capsule must render distinctly"
    );

    // Hide chat -> composer slot hides, completion closes, and 65_534 lease is discarded once.
    integ_sent.borrow_mut().clear();
    publish(
        &mut model,
        &mut chrome,
        5,
        vec![
            full_window(&text_window(
                1,
                4,
                StoreMode::Resident,
                &["defmodule Demo do", "  def hi, do: :ok", "end"],
            )),
            Command::GuiTextPresentation(GuiTextPresentation {
                window_id: 1,
                presentation_id: 101,
            }),
            Command::GuiFocusOwner(GuiFocusOwner {
                responder: 0,
                surface: 0,
                window_id: 1,
                generation: 0,
            }),
            Command::GuiAgentChat(GuiAgentChat {
                sections: vec![AgentChatSection::Header(GuiAgentChatHeader {
                    visible: 0,
                    status: 0,
                })],
            }),
        ],
    );
    let hidden_presented = Presented {
        committed: model.committed(),
        chrome: &chrome,
    };
    editor_surface.present(hidden_presented);
    agent_surface.present(hidden_presented);
    settle(&integ_win);

    assert!(!chat_impl.composer_slot().is_visible());
    assert!(!chat_impl.composer().is_open());
    assert!(!chat_impl.completion().is_open());
    let discarded: Vec<(u16, u64, PresentationLifetime)> = integ_sent
        .borrow()
        .iter()
        .filter_map(|m| match m {
            Outbound::TextPresentationState(TextPresentationState {
                window_id,
                presentation_id,
                state,
            }) => Some((*window_id, *presentation_id, *state)),
            _ => None,
        })
        .collect();
    assert_eq!(
        discarded,
        vec![(PROMPT_WINDOW_ID, 777, PresentationLifetime::Discarded)]
    );

    // 10c. Working-folder badge is reachable via F6 -> Return/Space -> popover without a click,
    // and remains visible and reachable in a disconnected remote chat without enabling the prompt.
    let scratch_folder = minga_wire::generated::messages::GuiAgentChatWorkingFolder {
        kind: minga_wire::generated::enums::AgentWorkingFolderKind::Scratch,
        label: b"Scratch".to_vec(),
        path: b"/Users/demo/.local/state/minga/scratch/s1".to_vec(),
        detail: b"File tools use this chat's isolated folder.".to_vec(),
        can_move: 1,
        remote_host: Vec::new(),
        remote_status: minga_wire::generated::enums::AgentRemoteConnectionStatus::Local,
    };
    publish(
        &mut model,
        &mut chrome,
        6,
        vec![
            full_window(&text_window(
                1,
                4,
                StoreMode::Resident,
                &["defmodule Demo do", "  def hi, do: :ok", "end"],
            )),
            Command::GuiTextPresentation(GuiTextPresentation {
                window_id: 1,
                presentation_id: 101,
            }),
            Command::GuiFocusOwner(GuiFocusOwner {
                responder: 0,
                surface: 0,
                window_id: 1,
                generation: 0,
            }),
            Command::GuiAgentChat(GuiAgentChat {
                sections: vec![
                    AgentChatSection::Header(GuiAgentChatHeader {
                        visible: 1,
                        status: 0,
                    }),
                    AgentChatSection::ModelPill(GuiAgentChatModelPill {
                        label: "claude-sonnet-4 \u{00b7} medium".as_bytes().to_vec(),
                    }),
                    AgentChatSection::Prompt(ChatPrompt {
                        prompt: b"".to_vec(),
                        line_count: 1,
                        cursor_line: 0,
                        cursor_col: 0,
                        vim_mode: 1,
                        visible_rows: 1,
                    }),
                    AgentChatSection::WorkingFolder(scratch_folder),
                ],
            }),
        ],
    );
    let wf_presented = Presented {
        committed: model.committed(),
        chrome: &chrome,
    };
    editor_surface.present(wf_presented);
    agent_surface.present(wf_presented);
    settle(&integ_win);

    let badge = chat_impl
        .working_folder_button()
        .expect("live chat with working_folder exposes a visible, sensitive badge");
    let badge_controls = [badge.clone().upcast::<gtk::Widget>()];
    let restored = std::cell::Cell::new(false);
    assert_eq!(
        minga_gtk::surface::panels::route_panel_key_press_with_extras(
            [None, None, None],
            &badge_controls,
            || restored.set(true),
            gdk::Key::F6,
            gdk::ModifierType::empty(),
            true,
        ),
        Some(glib::Propagation::Stop),
        "F6 must cycle focus to the working-folder badge"
    );
    settle(&integ_win);
    let focused =
        GtkWindowExt::focus(&integ_win).expect("window has a focused widget after F6 to the badge");
    assert!(
        focused.is_ancestor(&badge) && focused.is::<gtk::ToggleButton>(),
        "F6 must focus the MenuButton's inner ToggleButton so Return/Space opens the popover"
    );
    assert_eq!(
        minga_gtk::surface::panels::route_panel_key_press_with_extras(
            [None, None, None],
            &badge_controls,
            || restored.set(true),
            gdk::Key::Return,
            gdk::ModifierType::empty(),
            true,
        ),
        Some(glib::Propagation::Proceed),
        "Return must reach the focused working-folder badge instead of the editor"
    );
    assert_eq!(
        minga_gtk::surface::panels::route_panel_key_press_with_extras(
            [None, None, None],
            &badge_controls,
            || restored.set(true),
            gdk::Key::space,
            gdk::ModifierType::empty(),
            true,
        ),
        Some(glib::Propagation::Proceed),
        "Space must reach the focused working-folder badge instead of the editor"
    );
    let inner_btn = focused
        .downcast::<gtk::Button>()
        .expect("inner ToggleButton is a gtk::Button");
    inner_btn.emit_clicked();
    settle(&integ_win);
    let wf_popover = badge
        .popover()
        .expect("working-folder badge owns a popover");
    assert!(
        wf_popover.is_visible(),
        "activating the focused badge opens its working-folder popover"
    );
    wf_popover.popdown();
    settle(&integ_win);
    assert_eq!(
        minga_gtk::surface::panels::route_panel_key_press_with_extras(
            [None, None, None],
            &badge_controls,
            || {
                restored.set(true);
                chat_impl.composer().editor_view().grab_focus();
            },
            gdk::Key::Escape,
            gdk::ModifierType::empty(),
            true,
        ),
        Some(glib::Propagation::Stop),
        "Escape from focused working-folder badge must restore focus"
    );
    settle(&integ_win);
    assert!(restored.get(), "Escape must call restore focus callback");

    let remote_folder = minga_wire::generated::messages::GuiAgentChatWorkingFolder {
        kind: minga_wire::generated::enums::AgentWorkingFolderKind::Project,
        label: b"Project \xc2\xb7 minga".to_vec(),
        path: b"/srv/minga".to_vec(),
        detail: Vec::new(),
        can_move: 0,
        remote_host: b"devbox".to_vec(),
        remote_status: minga_wire::generated::enums::AgentRemoteConnectionStatus::Disconnected,
    };
    publish(
        &mut model,
        &mut chrome,
        7,
        vec![Command::GuiAgentChat(GuiAgentChat {
            sections: vec![
                AgentChatSection::Header(GuiAgentChatHeader {
                    visible: 1,
                    status: 0,
                }),
                AgentChatSection::Lifecycle(minga_wire::hand::gui_agent_chat::ChatLifecycle {
                    kind: minga_wire::hand::gui_agent_chat::LifecycleKind::Disconnected,
                    reason: b"Connection lost.".to_vec(),
                    remedy: minga_wire::hand::gui_agent_chat::LifecycleRemedy::None,
                    action_label: b"Reconnect".to_vec(),
                    key_hint: Vec::new(),
                    headline: b"Disconnected".to_vec(),
                    note: Vec::new(),
                }),
                AgentChatSection::Prompt(ChatPrompt {
                    prompt: Vec::new(),
                    line_count: 0,
                    cursor_line: 0,
                    cursor_col: 0,
                    vim_mode: 0,
                    visible_rows: 0,
                }),
                AgentChatSection::WorkingFolder(remote_folder),
            ],
        })],
    );
    let disc_presented = Presented {
        committed: model.committed(),
        chrome: &chrome,
    };
    editor_surface.present(disc_presented);
    agent_surface.present(disc_presented);
    settle(&integ_win);

    assert!(
        chat_impl.composer_slot().is_visible(),
        "disconnected chat with working_folder must keep the composer slot visible for the badge"
    );
    let disc_badge = chat_impl
        .working_folder_button()
        .expect("disconnected chat with working_folder must keep the badge visible and focusable");
    assert!(disc_badge.is_mapped());
    assert!(
        !chat_impl.composer().editor_view().is_mapped(),
        "disconnected chat must keep the prompt hidden"
    );
    let model_btn = find_descendant::<gtk::Button>(&chat_impl.composer().widget(), |b| {
        b.has_css_class("minga-model-pill")
    })
    .expect("model pill button exists");
    assert!(
        !model_btn.is_mapped(),
        "disconnected chat must keep the model selector hidden"
    );
    let send_btn = find_descendant::<gtk::Button>(&chat_impl.composer().widget(), |b| {
        b.has_css_class("minga-composer-primary")
    })
    .expect("primary send button exists");
    assert!(
        !send_btn.is_mapped(),
        "disconnected chat must keep the send button hidden"
    );

    publish(
        &mut model,
        &mut chrome,
        8,
        vec![Command::GuiAgentChat(GuiAgentChat {
            sections: vec![AgentChatSection::Header(GuiAgentChatHeader {
                visible: 0,
                status: 0,
            })],
        })],
    );
    let hidden_again = Presented {
        committed: model.committed(),
        chrome: &chrome,
    };
    editor_surface.present(hidden_again);
    agent_surface.present(hidden_again);
    settle(&integ_win);
    assert!(!chat_impl.composer_slot().is_visible());
    assert!(chat_impl.working_folder_button().is_none());

    integ_win.destroy();

    test_model_routing_pressure_and_session_details(&themes, &sheet, capture_dir.as_deref());
}

fn test_model_routing_pressure_and_session_details(
    themes: &[style::BundledTheme],
    sheet: &Stylesheet,
    capture_dir: Option<&Path>,
) {
    use minga_gtk::surface::popover_card::PopoverCardSurfaceView;
    use minga_wire::generated::enums::{
        PopoverBlockKind, PopoverCardSurface, PopoverExtentKind, PopoverPlacement, PopoverSize,
        PopoverTone,
    };
    use minga_wire::generated::messages::{
        GuiAgentChatModelRouting, GuiPopoverCard, PopoverAction, PopoverBlock, PopoverSpan,
    };

    let sent = Rc::new(RefCell::new(Vec::<Outbound>::new()));
    let log = Rc::clone(&sent);
    let sink = IntentSink::new(move |m| {
        log.borrow_mut().push(m.clone());
        true
    });

    let composer = AgentComposer::new(sink.clone());
    let float_popup = PopoverCardSurfaceView::new(SurfaceKind::FloatPopup, sink.clone());

    let overlay = gtk::Overlay::builder()
        .hexpand(true)
        .vexpand(true)
        .css_classes(["minga-surface"])
        .build();
    let column = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(0)
        .hexpand(true)
        .vexpand(true)
        .css_classes(["minga-surface"])
        .build();
    let spacer = gtk::Box::builder().hexpand(true).vexpand(true).build();
    column.append(&spacer);
    column.append(&composer.widget());
    overlay.set_child(Some(&column));
    overlay.add_overlay(&float_popup.widget());

    let window = gtk::Window::builder()
        .default_width(560)
        .default_height(260)
        .decorated(false)
        .child(&overlay)
        .build();
    window.present();

    let frappe = &themes[1];
    sheet.set_roles(&frappe.roles);

    // 1. Quiet state at 74% (below high-water mark): no pressure cue, routing present in hover card.
    let mut quiet = base_chat();
    quiet.model_pill = "Sonnet 4 \u{00b7} Med".as_bytes().to_vec();
    quiet.model_routing = Some(GuiAgentChatModelRouting {
        route_label: b"Anthropic Direct (Messages API)".to_vec(),
        credential_profile: b"API key".to_vec(),
        capabilities_label: b"Tools, vision".to_vec(),
        context_pressure_percent: 74,
        context_pressure_high: 0,
        session_details_hint: b"SPC m u".to_vec(),
    });
    composer.present_chat(&quiet, None, Some(frappe.roles.clone()), false);
    settle(&window);

    let pressure_btn = composer.context_pressure_button();
    assert!(
        !pressure_btn.is_visible(),
        "74% (high=0) must keep resting chrome quiet"
    );
    assert!(
        composer.model_pill_button().can_focus(),
        "model pill must be keyboard focusable"
    );

    let hover_popover = composer.model_hover_popover();
    let hover_child = hover_popover.child().expect("hover card child");
    let mut hover_labels = Vec::<gtk::Label>::new();
    collect_descendants(&hover_child, &mut hover_labels);
    let hover_text: String = hover_labels
        .iter()
        .map(|l| l.text().to_string())
        .collect::<Vec<_>>()
        .join(" ");
    for expected in [
        "Route",
        "Anthropic Direct (Messages API)",
        "Credential",
        "API key",
        "Capabilities",
        "Tools, vision",
        "SPC m u",
        "usage",
    ] {
        assert!(
            hover_text.contains(expected),
            "inspection card missing {expected:?}; got {hover_text:?}"
        );
    }

    // Footer usage button emits agent_session_details.
    let usage_btn = find_descendant::<gtk::Button>(&hover_child, |b| {
        b.has_css_class("minga-model-hover-action")
    })
    .expect("usage action button exists in inspection card");
    usage_btn.emit_clicked();
    assert!(sent.borrow().iter().any(|m| matches!(
        m,
        Outbound::GuiAction(GuiAction::ExecuteCommand { name })
            if name == b"agent_session_details"
    )));
    sent.borrow_mut().clear();

    // 2. High-water-mark state (82%, high=1): pressure cue appears and emits agent_session_details.
    let mut high = quiet.clone();
    high.model_routing = Some(GuiAgentChatModelRouting {
        route_label: b"Anthropic Direct (Messages API)".to_vec(),
        credential_profile: b"API key".to_vec(),
        capabilities_label: b"Tools, vision".to_vec(),
        context_pressure_percent: 82,
        context_pressure_high: 1,
        session_details_hint: b"SPC m u".to_vec(),
    });
    composer.present_chat(&high, None, Some(frappe.roles.clone()), false);
    settle(&window);
    assert!(pressure_btn.is_visible());
    let pressure_lbl = find_descendant::<gtk::Label>(pressure_btn.upcast_ref(), |_| true)
        .expect("pressure cue label");
    assert_eq!(pressure_lbl.text(), "82%");
    pressure_btn.emit_clicked();
    assert!(sent.borrow().iter().any(|m| matches!(
        m,
        Outbound::GuiAction(GuiAction::ExecuteCommand { name })
            if name == b"agent_session_details"
    )));
    sent.borrow_mut().clear();

    // Overflow menu includes Session Details and emits agent_session_details.
    let overflow_pop = composer
        .overflow_menu_button()
        .popover()
        .expect("overflow popover");
    let overflow_child = overflow_pop.child().expect("overflow popover child");
    let details_item = find_descendant::<gtk::Button>(&overflow_child, |b| {
        find_descendant::<gtk::Label>(b.upcast_ref(), |l| l.text() == "Session Details").is_some()
    })
    .expect("Session Details menu item exists");
    details_item.emit_clicked();
    assert!(sent.borrow().iter().any(|m| matches!(
        m,
        Outbound::GuiAction(GuiAction::ExecuteCommand { name })
            if name == b"agent_session_details"
    )));
    sent.borrow_mut().clear();

    // 3. Unknown window (255, high=1) hides pressure cue.
    let mut unknown = high.clone();
    unknown.model_routing = Some(GuiAgentChatModelRouting {
        context_pressure_percent: 255,
        context_pressure_high: 1,
        ..high.model_routing.clone().expect("routing present")
    });
    composer.present_chat(&unknown, None, Some(frappe.roles.clone()), false);
    assert!(!pressure_btn.is_visible());

    // Restore high-water mark for keyboard/capture regression checks and visual captures across all 3 bundled themes.
    composer.present_chat(&high, None, Some(frappe.roles.clone()), false);
    settle(&window);

    // Blocker 1 regression: F6 panel cycling reaches both model_pill_focus_button and context_pressure_focus_button.
    let pill_target = composer
        .model_pill_focus_button()
        .expect("visible model pill must be exposed for F6 panel cycling");
    let pressure_target = composer
        .context_pressure_focus_button()
        .expect("visible high-pressure cue must be exposed for F6 panel cycling");
    let extras: Vec<gtk::Widget> = vec![
        pill_target.clone().upcast(),
        pressure_target.clone().upcast(),
    ];
    let primary_restored = Rc::new(std::cell::Cell::new(false));
    let restored_flag = Rc::clone(&primary_restored);
    let restore = || restored_flag.set(true);

    // Starting outside extra controls, F6 enters model_pill_btn.
    let f6_enter = minga_gtk::surface::panels::route_panel_key_press_with_extras(
        [None, None, None],
        &extras,
        restore,
        gdk::Key::F6,
        gdk::ModifierType::empty(),
        true,
    );
    assert_eq!(f6_enter, Some(glib::Propagation::Stop));
    settle(&window);
    assert!(
        pill_target.has_focus() || pill_target.is_focus(),
        "first F6 must focus the model pill button"
    );

    // While model_pill_btn is focused, Ctrl+F10, Alt+k, and Ctrl+i must not toggle the inspection popover.
    for (key, mods) in [
        (gdk::Key::F10, gdk::ModifierType::CONTROL_MASK),
        (gdk::Key::k, gdk::ModifierType::ALT_MASK),
        (gdk::Key::i, gdk::ModifierType::CONTROL_MASK),
    ] {
        assert_eq!(
            composer.handle_model_pill_key(key, mods),
            None,
            "chord {key:?}+{mods:?} must pass through"
        );
        assert!(!hover_popover.is_visible());
    }

    // Plain F10, k, i, and Menu toggle the popover open and closed via capture routing.
    for key in [gdk::Key::k, gdk::Key::i, gdk::Key::Menu, gdk::Key::F10] {
        assert_eq!(
            composer.handle_model_pill_key(key, gdk::ModifierType::empty()),
            Some(glib::Propagation::Stop),
            "plain {key:?} must open model inspection popover"
        );
        settle(&window);
        assert!(hover_popover.is_visible());
        assert!(hover_popover.is_autohide());

        // Blocker 2a: chorded Escape / q must pass through while keyboard-opened.
        for (dismiss_key, mods) in [
            (gdk::Key::q, gdk::ModifierType::CONTROL_MASK),
            (gdk::Key::q, gdk::ModifierType::ALT_MASK),
            (gdk::Key::q, gdk::ModifierType::SUPER_MASK),
            (gdk::Key::Escape, gdk::ModifierType::CONTROL_MASK),
        ] {
            assert_eq!(
                composer.handle_model_popover_key(dismiss_key, mods),
                None,
                "chord {dismiss_key:?}+{mods:?} must never be swallowed"
            );
            assert!(hover_popover.is_visible());
        }

        // Blocker 2b: plain Escape / q dismisses and keeps focus on model_pill_btn (never restores primary focus).
        let dismiss_key = if key == gdk::Key::k || key == gdk::Key::Menu {
            gdk::Key::Escape
        } else {
            gdk::Key::q
        };
        primary_restored.set(false);
        assert_eq!(
            composer.handle_model_popover_key(dismiss_key, gdk::ModifierType::empty()),
            Some(glib::Propagation::Stop)
        );
        settle(&window);
        assert!(!hover_popover.is_visible());
        assert!(
            pill_target.has_focus() || pill_target.is_focus(),
            "dismissing with {dismiss_key:?} must leave focus on model_pill_btn"
        );
        assert!(
            !primary_restored.get(),
            "dismissing keyboard popover must not trigger restore_primary_focus"
        );
    }

    // F6 from model_pill_btn advances to context_pressure_btn.
    let f6_next = minga_gtk::surface::panels::route_panel_key_press_with_extras(
        [None, None, None],
        &extras,
        restore,
        gdk::Key::F6,
        gdk::ModifierType::empty(),
        true,
    );
    assert_eq!(f6_next, Some(glib::Propagation::Stop));
    settle(&window);
    assert!(
        pressure_target.has_focus() || pressure_target.is_focus(),
        "second F6 must advance focus to the high-pressure cue button"
    );

    // Blocker 2c: mouse-hover popover (kb_open == false) must NOT swallow Escape or move focus.
    composer.editor_view().grab_focus();
    settle(&window);
    hover_popover.set_autohide(false);
    hover_popover.popup();
    settle(&window);
    assert!(hover_popover.is_visible());
    assert_eq!(
        composer.handle_model_popover_key(gdk::Key::Escape, gdk::ModifierType::empty()),
        None,
        "Escape during mouse-hover must not be swallowed"
    );
    assert!(
        hover_popover.is_visible(),
        "mouse-hover Escape must leave dismissal/Insert exit to normal BEAM routing"
    );
    assert!(
        !pill_target.has_focus() && !pill_target.is_focus(),
        "mouse-hover Escape must not steal focus to model_pill_btn"
    );
    hover_popover.popdown();
    settle(&window);

    // Below high-water mark, context_pressure_focus_button returns None so F6 skips it.
    composer.present_chat(&quiet, None, Some(frappe.roles.clone()), false);
    assert!(composer.context_pressure_focus_button().is_none());
    composer.present_chat(&high, None, Some(frappe.roles.clone()), false);

    for theme in themes {
        sheet.set_roles(&theme.roles);
        composer.present_chat(&high, None, Some(theme.roles.clone()), false);

        window.set_default_size(560, 180);
        overlay.set_size_request(560, 180);
        let normal_png = render_png(&window, overlay.upcast_ref(), 560, 180);
        maybe_save(
            capture_dir,
            &format!("routing-pressure-normal-{}.png", theme.id),
            &normal_png,
        );

        window.set_default_size(320, 180);
        overlay.set_size_request(320, 180);
        let narrow_png = render_png(&window, overlay.upcast_ref(), 320, 180);
        maybe_save(
            capture_dir,
            &format!("routing-pressure-narrow-{}.png", theme.id),
            &narrow_png,
        );
    }

    // Build a Session Details PopoverCard matching PopoverCardBuilder.session_details_card/1.
    let kv = |label: &str, value: &str| PopoverBlock {
        kind: PopoverBlockKind::KeyValue,
        label: label.as_bytes().to_vec(),
        spans: vec![PopoverSpan {
            tone: PopoverTone::None,
            flags: 0,
            text: value.as_bytes().to_vec(),
            link_id: 0,
        }],
        ..PopoverBlock::default()
    };
    let heading = |text: &str| PopoverBlock {
        kind: PopoverBlockKind::Heading,
        level: 3,
        spans: vec![PopoverSpan {
            tone: PopoverTone::None,
            flags: 1,
            text: text.as_bytes().to_vec(),
            link_id: 0,
        }],
        ..PopoverBlock::default()
    };
    let session_details_card = |tokens_text: &str, cost_text: &str| GuiPopoverCard {
        surface_id: PopoverCardSurface::FloatPopup,
        card_id: 0,
        offer: 99,
        focused: 1,
        placement: PopoverPlacement::Floating,
        size_hint: PopoverSize::Large,
        extent_kind: PopoverExtentKind::Lines,
        extent_value: 28,
        flags: 0x01 | 0x04 | 0x08,
        title: b"Session Details".to_vec(),
        subtitle: b"Inspect routing & budget".to_vec(),
        actions: vec![PopoverAction {
            action_id: b"close".to_vec(),
            label: b"Close".to_vec(),
            key: b"esc / q".to_vec(),
            accessibility_label: b"Close session details. Shortcut: Escape or q".to_vec(),
            tone: PopoverTone::Accent,
        }],
        blocks: vec![
            heading("Model & Routing"),
            kv("Route", "Anthropic Direct (Messages API)"),
            kv("Credential", "API key"),
            kv("Capabilities", "Tools, vision"),
            PopoverBlock {
                kind: PopoverBlockKind::Rule,
                ..PopoverBlock::default()
            },
            heading("Usage & Cost"),
            kv("Tokens", tokens_text),
            kv("Cost", cost_text),
            PopoverBlock {
                kind: PopoverBlockKind::Rule,
                ..PopoverBlock::default()
            },
            heading("Context Budget (Pre-Send)"),
            PopoverBlock {
                kind: PopoverBlockKind::Progress,
                label: b"Context window".to_vec(),
                value: 8200,
                text: b"164,000 / 200,000 (82%)".to_vec(),
                ..PopoverBlock::default()
            },
            kv("Remaining headroom", "36,000 tokens"),
        ],
        ..GuiPopoverCard::default()
    };

    let unknown_tokens_card =
        session_details_card("Unknown (no usage reported)", "Unknown (no usage reported)");
    let zero_tokens_card = session_details_card(
        "in 0 \u{00b7} out 0 \u{00b7} cache r unavailable / w unavailable",
        "$0.00",
    );

    let publish = |model: &mut Model, chrome: &mut Chrome, seq: u32, cmds: Vec<Command>| {
        let rf = ReferenceFrame::committed(1, seq, 0, cmds);
        let minga_reference::FrameEnd::Commit(commit) = rf.end() else {
            unreachable!()
        };
        let frame = Frame {
            begin: rf.begin(),
            commands: rf.commands(),
            end: FrameEnd::Commit(commit),
        };
        let (status, staged) = model.apply_staged(&frame, |next, f| chrome.stage(next, f));
        assert!(
            matches!(status, Some(minga_model::Status::Applied(_))),
            "frame {seq} was not applied: {status:?}"
        );
        *chrome = staged.expect("frame staged").chrome;
    };

    let roles_theme_cmd = |roles: &RoleColors| {
        let mut by_slot: std::collections::HashMap<u8, (u8, u8, u8)> = ColorRole::ALL
            .iter()
            .map(|r| {
                let c = roles.get(*r);
                (r.slot(), (c.0, c.1, c.2))
            })
            .collect();
        let bg = roles.get(ColorRole::Surface);
        let fg = roles.get(ColorRole::Text);
        let muted = roles.get(ColorRole::TextMuted);
        let sel = minga_gtk::editor::EditorTheme::from_roles(roles).selection;
        by_slot.insert(0x01, (bg.0, bg.1, bg.2));
        by_slot.insert(0x02, (fg.0, fg.1, fg.2));
        by_slot.insert(0x50, (muted.0, muted.1, muted.2));
        by_slot.insert(0x5B, (sel.0, sel.1, sel.2));
        let slots = theme_slots(1)
            .into_iter()
            .map(|mut s| {
                if let Some(&(r, g, b)) = by_slot.get(&s.slot_id) {
                    s.r = r;
                    s.g = g;
                    s.b = b;
                }
                s
            })
            .collect();
        Command::GuiTheme(GuiTheme { slots })
    };

    let mut model = Model::default();
    let mut chrome = Chrome::default();
    let mut frame_seq = 1u32;
    let present_card = |model: &mut Model,
                        chrome: &mut Chrome,
                        card: Option<GuiPopoverCard>,
                        roles: &RoleColors,
                        seq: &mut u32| {
        let mut cmds = vec![roles_theme_cmd(roles)];
        if let Some(c) = card {
            cmds.push(Command::GuiPopoverCard(c));
        } else {
            cmds.push(Command::GuiPopoverCard(GuiPopoverCard {
                surface_id: PopoverCardSurface::FloatPopup,
                card_id: 0,
                offer: 0,
                ..GuiPopoverCard::default()
            }));
        }
        publish(model, chrome, *seq, cmds);
        *seq += 1;
        float_popup.present(Presented {
            committed: model.committed(),
            chrome,
        });
    };

    // Unknown provenance renders "Unknown (no usage reported)", distinct from reported zero.
    present_card(
        &mut model,
        &mut chrome,
        Some(unknown_tokens_card.clone()),
        &frappe.roles,
        &mut frame_seq,
    );
    settle(&window);

    // Regression: when Session Details is open and GTK focus remains on the invoking pressure cue,
    // plain Escape and q must take priority over panel shortcuts so the first press closes the card
    // and leaves focus on the invoking control.
    {
        let pill_target = composer
            .model_pill_focus_button()
            .expect("model pill reachable while Session Details is open");
        let pressure_target = composer
            .context_pressure_focus_button()
            .expect("pressure cue reachable while Session Details is open");
        let extras: Vec<gtk::Widget> = vec![
            pill_target.clone().upcast(),
            pressure_target.clone().upcast(),
        ];
        pressure_target.grab_focus();
        settle(&window);
        assert!(pressure_target.has_focus() || pressure_target.is_focus());

        let restored = Rc::new(std::cell::Cell::new(false));
        let sent_keys = Rc::new(RefCell::new(Vec::<char>::new()));
        let route_key = |chrome: &Chrome, keyval: gdk::Key, state: gdk::ModifierType| {
            let restored = Rc::clone(&restored);
            if let Some(ch) = minga_gtk::surface::popover_card::float_popup_dismiss_key(
                chrome.popover_card(PopoverCardSurface::FloatPopup, 0),
                keyval,
                state,
            ) {
                sent_keys.borrow_mut().push(ch);
                return Some(glib::Propagation::Stop);
            }
            minga_gtk::surface::panels::route_panel_key_press_with_extras(
                [None, None, None],
                &extras,
                || restored.set(true),
                keyval,
                state,
                true,
            )
        };

        assert_eq!(
            route_key(&chrome, gdk::Key::Escape, gdk::ModifierType::empty()),
            Some(glib::Propagation::Stop)
        );
        assert_eq!(sent_keys.borrow().as_slice(), &['\x1b']);
        assert!(
            !restored.get(),
            "first Escape must not leave the pressure cue"
        );
        assert!(pressure_target.has_focus() || pressure_target.is_focus());

        assert_eq!(
            route_key(&chrome, gdk::Key::q, gdk::ModifierType::empty()),
            Some(glib::Propagation::Stop)
        );
        assert_eq!(sent_keys.borrow().as_slice(), &['\x1b', 'q']);
        assert!(
            !restored.get(),
            "first q must not be swallowed by panel routing"
        );
        assert!(pressure_target.has_focus() || pressure_target.is_focus());

        for (key, mods) in [
            (gdk::Key::q, gdk::ModifierType::CONTROL_MASK),
            (gdk::Key::q, gdk::ModifierType::ALT_MASK),
            (gdk::Key::q, gdk::ModifierType::SUPER_MASK),
            (gdk::Key::q, gdk::ModifierType::SHIFT_MASK),
            (gdk::Key::Q, gdk::ModifierType::SHIFT_MASK),
            (gdk::Key::Escape, gdk::ModifierType::CONTROL_MASK),
            (gdk::Key::Escape, gdk::ModifierType::SHIFT_MASK),
        ] {
            assert_eq!(
                minga_gtk::surface::popover_card::float_popup_dismiss_key(
                    chrome.popover_card(PopoverCardSurface::FloatPopup, 0),
                    key,
                    mods,
                ),
                None,
                "chord {key:?}+{mods:?} must not trigger Session Details dismissal"
            );
        }

        // Same behavior when invoked from model_pill_btn.
        pill_target.grab_focus();
        settle(&window);
        sent_keys.borrow_mut().clear();
        assert_eq!(
            route_key(&chrome, gdk::Key::q, gdk::ModifierType::empty()),
            Some(glib::Propagation::Stop)
        );
        assert_eq!(
            route_key(&chrome, gdk::Key::Escape, gdk::ModifierType::empty()),
            Some(glib::Propagation::Stop)
        );
        assert_eq!(sent_keys.borrow().as_slice(), &['q', '\x1b']);
        assert!(!restored.get());
        assert!(pill_target.has_focus() || pill_target.is_focus());

        // Once Session Details closes, Escape falls back to normal panel exit.
        present_card(&mut model, &mut chrome, None, &frappe.roles, &mut frame_seq);
        sent_keys.borrow_mut().clear();
        assert_eq!(
            route_key(&chrome, gdk::Key::Escape, gdk::ModifierType::empty()),
            Some(glib::Propagation::Stop)
        );
        assert!(sent_keys.borrow().is_empty());
        assert!(
            restored.get(),
            "Escape after close must restore focus from the panel"
        );

        // Re-present Session Details for the picker-precedence and provenance checks below.
        present_card(
            &mut model,
            &mut chrome,
            Some(unknown_tokens_card.clone()),
            &frappe.roles,
            &mut frame_seq,
        );
        settle(&window);

        // Regression: with Session Details open behind the native model picker, overlay capture
        // runs ahead of float_popup_dismiss_key so plain q proceeds to the native query field
        // instead of taking the raw BEAM key path.
        let notice = minga_gtk::overlay::Notice::new();
        let resync = minga_gtk::overlay::ResyncOverlay::new(|| {});
        sent_keys.borrow_mut().clear();
        let picker_route = |picker_owns: bool, keyval: gdk::Key, state: gdk::ModifierType| {
            if let Some(prop) = minga_gtk::overlay::route_overlay_key_press(
                false,
                picker_owns,
                &notice,
                &resync,
                || restored.set(true),
                keyval,
                state,
            ) {
                return Some(prop);
            }
            if let Some(ch) = minga_gtk::surface::popover_card::float_popup_dismiss_key(
                chrome.popover_card(PopoverCardSurface::FloatPopup, 0),
                keyval,
                state,
            ) {
                sent_keys.borrow_mut().push(ch);
                return Some(glib::Propagation::Stop);
            }
            None
        };
        assert_eq!(
            picker_route(true, gdk::Key::q, gdk::ModifierType::empty()),
            Some(glib::Propagation::Proceed),
            "native picker query field must receive plain q even while Session Details is visible"
        );
        assert!(
            sent_keys.borrow().is_empty(),
            "picker-owned q must not be sent as a raw Session Details dismissal key"
        );
        assert_eq!(
            picker_route(false, gdk::Key::q, gdk::ModifierType::empty()),
            Some(glib::Propagation::Stop),
            "without native picker ownership, plain q still dismisses Session Details"
        );
        assert_eq!(sent_keys.borrow().as_slice(), &['q']);
    }
    let mut card_labels = Vec::<gtk::Label>::new();
    collect_descendants(&float_popup.widget(), &mut card_labels);
    let unknown_text: String = card_labels
        .iter()
        .map(|l| l.text().to_string())
        .collect::<Vec<_>>()
        .join(" ");
    assert!(unknown_text.contains("Unknown (no usage reported)"));
    assert!(!unknown_text.contains("in 0"));

    // Reported zero renders explicit zeros without "Unknown".
    present_card(
        &mut model,
        &mut chrome,
        Some(zero_tokens_card),
        &frappe.roles,
        &mut frame_seq,
    );
    settle(&window);
    card_labels.clear();
    collect_descendants(&float_popup.widget(), &mut card_labels);
    let zero_text: String = card_labels
        .iter()
        .map(|l| l.text().to_string())
        .collect::<Vec<_>>()
        .join(" ");
    assert!(zero_text.contains("in 0"));
    assert!(zero_text.contains("$0.00"));

    // Clicking Close emits SurfaceAction close on FloatPopup (130).
    let close_btn = find_descendant::<gtk::Button>(&float_popup.widget(), |b| {
        find_descendant::<gtk::Label>(b.upcast_ref(), |l| l.text() == "Close").is_some()
    })
    .expect("Session Details Close button exists");
    close_btn.emit_clicked();
    assert!(sent.borrow().iter().any(|m| matches!(
        m,
        Outbound::GuiAction(GuiAction::SurfaceAction {
            surface_id: 130,
            offer: 99,
            action_id,
            row_id: 0,
        }) if action_id == b"close"
    )));

    // Render Session Details and model inspection card across all 3 themes at normal & narrow widths.
    let mut theme_model = Model::default();
    let mut theme_chrome = Chrome::default();
    for (theme_seq, theme) in (1u32..).zip(themes.iter()) {
        sheet.set_roles(&theme.roles);
        composer.present_chat(&high, None, Some(theme.roles.clone()), false);
        publish(
            &mut theme_model,
            &mut theme_chrome,
            theme_seq,
            vec![
                roles_theme_cmd(&theme.roles),
                Command::GuiPopoverCard(unknown_tokens_card.clone()),
            ],
        );
        float_popup.set_available_height(520);
        float_popup.present(Presented {
            committed: theme_model.committed(),
            chrome: &theme_chrome,
        });

        window.set_default_size(640, 520);
        overlay.set_size_request(640, 520);
        let sd_normal = render_png(&window, overlay.upcast_ref(), 640, 520);
        maybe_save(
            capture_dir,
            &format!("session-details-normal-{}.png", theme.id),
            &sd_normal,
        );

        window.set_default_size(340, 520);
        overlay.set_size_request(340, 520);
        let sd_narrow = render_png(&window, overlay.upcast_ref(), 340, 520);
        maybe_save(
            capture_dir,
            &format!("session-details-narrow-{}.png", theme.id),
            &sd_narrow,
        );
    }

    // Dismissing hides float_popup cleanly.
    present_card(&mut model, &mut chrome, None, &frappe.roles, &mut frame_seq);
    assert!(!float_popup.widget().is_visible());

    window.destroy();
}
