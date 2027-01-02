//! Renders and exercises `Picker` (popup and bottom Switcher drawer) inside a real GTK4 window on a private Xvfb server with Cairo.
//!
//! Covers all states (items with icons/descriptions/annotations/status chips of every tone, preview pane shown and hidden, no items, no matches, loading, error, very long list, wide items clamped to 600 px, Switcher drawer with hint pills, model pill and attachment menu pickers via `AgentComposer`), BEAM-only selection/filter authority, reconciler typing/completion deferral, click-outside and Escape dismiss, Reduce Motion (`gtk-enable-animations = false`), accessibility (tested WITHOUT `GTK_A11Y=none`), `:backdrop`, and all three bundled themes (`catppuccin_frappe`, `catppuccin_latte`, `astrodark`).

#[path = "support/xserver.rs"]
mod xserver;

use std::cell::RefCell;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::rc::Rc;
use std::time::{Duration, Instant};

use gtk::prelude::*;
use gtk::{gdk, glib, graphene};
use gtk4 as gtk;
use minga_gtk::shell::chrome::PickerChrome;
use minga_gtk::shell::intents::IntentSink;
use minga_gtk::style::{RoleColors, Stylesheet, bundled_themes};
use minga_gtk::surface::agent_composer::AgentComposer;
use minga_gtk::surface::picker::{
    FADE_DURATION_MS, MAX_QUERY_BYTES, POPUP_MAX_WIDTH_PX, Picker, status_tone_glyph,
    status_tone_word,
};
use minga_gtk::surface::{Surface, SurfaceKind};
use minga_model::design_tokens::ColorRole;
use minga_model::pure::chat::Chat;
use minga_wire::generated::enums::{PickerKeyPreview, PickerStatusTone};
use minga_wire::generated::messages::{
    EmptyList, EmptyListAction, GuiAgentChatDraftAttachments, GuiPickerEmpty, GuiPickerHeader,
    GuiPickerLoadStatus, GuiPickerQuery, KeyHint, PickerItem, PickerKey,
};
use minga_wire::hand::gui_picker_preview::{PreviewLine, PreviewSegment};
use minga_wire::outbound::{ActMenuTarget, GuiAction, KeyPress, Outbound, SemanticActivation};

const CHILD: &str = "MINGA_PICKER_CHILD";
const CAPTURE_ENV: &str = "MINGA_CAPTURE_DIR";

fn main() {
    if std::env::var_os(CHILD).is_some() {
        child();
        return;
    }
    let server = xserver::XServer::start();
    let mut cmd = Command::new(std::env::current_exe().expect("the test binary"));
    // Leave GTK_A11Y unset/enabled so accessibility checks execute against live GTK accessibility state.
    cmd.env(CHILD, "1")
        .env("DISPLAY", &server.display)
        .env("GDK_BACKEND", "x11")
        .env("GSK_RENDERER", "cairo")
        .env("GDK_DISABLE", "gl,vulkan")
        .env("LIBGL_ALWAYS_SOFTWARE", "1")
        .env("GSETTINGS_BACKEND", "memory")
        .env("GTK_THEME", "Adwaita")
        .env_remove("GTK_A11Y")
        .env_remove("WAYLAND_DISPLAY");
    if let Some(dir) = std::env::var_os(CAPTURE_ENV) {
        cmd.env(CAPTURE_ENV, dir);
    }
    let output = cmd.output().expect("the child runs");
    print!("{}", String::from_utf8_lossy(&output.stdout));
    assert!(
        output.status.success(),
        "picker test failed:\n{}",
        String::from_utf8_lossy(&output.stderr)
    );
    println!("test picker ... ok");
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

fn pump_until(what: &str, pred: impl Fn() -> bool) {
    let context = glib::MainContext::default();
    let deadline = Instant::now() + Duration::from_secs(5);
    while !pred() {
        assert!(Instant::now() < deadline, "timed out waiting for {what}");
        context.iteration(false);
        std::thread::sleep(Duration::from_millis(5));
    }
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

fn theme_triple(
    roles: &RoleColors,
) -> (
    minga_gtk::style::Rgb,
    minga_gtk::style::Rgb,
    minga_gtk::style::Rgb,
) {
    (
        roles.get(ColorRole::Focus),
        roles.get(ColorRole::Text),
        roles.get(ColorRole::TextMuted),
    )
}

fn find_descendant<W: IsA<gtk::Widget>>(
    root: &gtk::Widget,
    pred: impl Fn(&W) -> bool,
) -> Option<W> {
    if let Ok(w) = root.clone().downcast::<W>()
        && pred(&w)
    {
        return Some(w);
    }
    let mut child = root.first_child();
    while let Some(c) = child {
        if let Some(found) = find_descendant_ref(&c, &pred) {
            return Some(found);
        }
        child = c.next_sibling();
    }
    None
}

fn find_descendant_ref<W: IsA<gtk::Widget>>(
    root: &gtk::Widget,
    pred: &impl Fn(&W) -> bool,
) -> Option<W> {
    if let Ok(w) = root.clone().downcast::<W>()
        && pred(&w)
    {
        return Some(w);
    }
    let mut child = root.first_child();
    while let Some(c) = child {
        if let Some(found) = find_descendant_ref(&c, pred) {
            return Some(found);
        }
        child = c.next_sibling();
    }
    None
}

fn collect_descendants<W: IsA<gtk::Widget>>(
    root: &gtk::Widget,
    pred: &impl Fn(&W) -> bool,
    out: &mut Vec<W>,
) {
    if let Ok(w) = root.clone().downcast::<W>()
        && pred(&w)
    {
        out.push(w);
    }
    let mut child = root.first_child();
    while let Some(c) = child {
        collect_descendants(&c, pred, out);
        child = c.next_sibling();
    }
}

#[allow(clippy::too_many_arguments)]
fn make_item(
    id: u32,
    label: &str,
    description: &str,
    annotation: &str,
    flags: u8,
    match_positions: &[u16],
    status: &str,
    status_tone: PickerStatusTone,
) -> PickerItem {
    PickerItem {
        icon_color: 0x8CAAEE,
        flags,
        label: label.as_bytes().to_vec(),
        description: description.as_bytes().to_vec(),
        annotation: annotation.as_bytes().to_vec(),
        match_positions: match_positions.to_vec(),
        activation_id: id,
        status: status.as_bytes().to_vec(),
        status_tone,
        group: Vec::new(),
        subgroup: Vec::new(),
    }
}

fn key_hint(keys: &str, word: &str) -> KeyHint {
    KeyHint {
        keys: keys.as_bytes().to_vec(),
        word: word.as_bytes().to_vec(),
    }
}

fn base_popup_chrome(
    title: &str,
    query: &str,
    items: Vec<PickerItem>,
    selected_index: u16,
    generation: u32,
    has_preview: bool,
) -> PickerChrome {
    let selected_item_id = items
        .get(usize::from(selected_index))
        .map(|i| i.activation_id)
        .unwrap_or(0);
    let count = items.len() as u16;
    PickerChrome {
        header: GuiPickerHeader {
            visible: 1,
            selected_index,
            filtered_count: count,
            total_count: count,
            has_preview: u8::from(has_preview),
            title: title.as_bytes().to_vec(),
            activation_generation: generation,
            list_revision: 1,
            presentation: 0,
        },
        query: GuiPickerQuery {
            text: query.as_bytes().to_vec(),
            generation,
            acknowledged_edit_seq: 0,
        },
        items,
        mode_prefix: Vec::new(),
        load_status: GuiPickerLoadStatus {
            status: 0,
            message: Vec::new(),
        },
        empty: None,
        keys: vec![
            PickerKey {
                codepoint: 27,
                modifiers: 0,
                preview: PickerKeyPreview::None,
            },
            PickerKey {
                codepoint: 13,
                modifiers: 0,
                preview: PickerKeyPreview::None,
            },
            PickerKey {
                codepoint: 9,
                modifiers: 0,
                preview: PickerKeyPreview::Completion,
            },
        ],
        enter_selects: true,
        hints: vec![key_hint("RET", "open"), key_hint("ESC", "close")],
        selected_item_id,
        ..Default::default()
    }
}

fn sample_preview() -> Vec<PreviewLine> {
    vec![
        PreviewLine {
            segments: vec![
                PreviewSegment {
                    fg: 0xCA9EE6,
                    flags: 1,
                    text: b"defmodule ".to_vec(),
                },
                PreviewSegment {
                    fg: 0x8CAAEE,
                    flags: 0,
                    text: b"MingaEditor.PickerUI".to_vec(),
                },
                PreviewSegment {
                    fg: 0xCA9EE6,
                    flags: 1,
                    text: b" do".to_vec(),
                },
            ],
        },
        PreviewLine {
            segments: vec![PreviewSegment {
                fg: 0xA6D189,
                flags: 0,
                text: b"  @moduledoc \"Shared semantic picker presenter\"".to_vec(),
            }],
        },
    ]
}

fn child() {
    gtk::init().expect("GTK initializes on private Xvfb");
    assert_ne!(
        std::env::var("GTK_A11Y").ok().as_deref(),
        Some("none"),
        "picker tests must run with accessibility enabled"
    );

    let themes = bundled_themes().expect("bundled themes");
    let frappe = themes.iter().find(|t| t.id == "catppuccin_frappe").unwrap();
    let display = gdk::Display::default().expect("display");
    let sheet = Stylesheet::install(&display, &frappe.roles);
    let capture_dir = std::env::var_os(CAPTURE_ENV).map(PathBuf::from);

    let sent = Rc::new(RefCell::new(Vec::<Outbound>::new()));
    let log = Rc::clone(&sent);
    let seq = Rc::new(std::cell::Cell::new(0u32));
    let seq_clone = Rc::clone(&seq);
    let sink = IntentSink::new(move |msg| {
        if matches!(
            msg,
            Outbound::GuiAction(GuiAction::PickerQueryChanged { .. }) | Outbound::KeyPress { .. }
        ) {
            seq_clone.set(seq_clone.get() + 1);
        }
        log.borrow_mut().push(msg.clone());
        true
    });

    let picker = Picker::new(sink.clone());
    assert_eq!(picker.kind(), SurfaceKind::Picker);
    assert!(!picker.is_open());

    let overlay = gtk::Overlay::builder()
        .hexpand(true)
        .vexpand(true)
        .css_classes(["minga-surface"])
        .build();
    let bg = gtk::Box::builder()
        .hexpand(true)
        .vexpand(true)
        .css_classes(["minga-surface"])
        .build();
    overlay.set_child(Some(&bg));
    overlay.add_overlay(&picker.widget());

    let window = gtk::Window::builder()
        .default_width(960)
        .default_height(640)
        .decorated(false)
        .child(&overlay)
        .build();
    window.present();

    // 1. Populated popup with icons, match highlighting, active dot, description, annotation, all 5 status tones, and preview pane.
    let items = vec![
        make_item(
            101,
            "\u{E62D} picker_ui.ex",
            "lib/minga_editor/picker_ui.ex",
            "Elixir",
            0x09, // two_line | FLAG_IS_ACTIVE
            &[2, 3, 4],
            "ready",
            PickerStatusTone::Ready,
        ),
        make_item(
            102,
            "\u{E7A8} picker.rs",
            "rust/minga-gtk/src/surface/picker.rs",
            "Rust",
            0x00,
            &[2, 3, 4],
            "needs key",
            PickerStatusTone::Checking,
        ),
        make_item(
            103,
            "model_cache.json",
            "config/model_cache.json",
            "JSON",
            0x00,
            &[],
            "stale index",
            PickerStatusTone::Warn,
        ),
        make_item(
            104,
            "broken_provider.ex",
            "lib/minga/broken_provider.ex",
            "Elixir",
            0x00,
            &[],
            "rate limit 429",
            PickerStatusTone::Error,
        ),
        make_item(
            105,
            "ollama/qwen2.5-coder",
            "Local runtime",
            "14B",
            0x00,
            &[],
            "probing",
            PickerStatusTone::Neutral,
        ),
    ];
    let chrome = base_popup_chrome("Find File", "pic", items.clone(), 0, 11, true);
    let preview = sample_preview();
    picker.present_picker(
        Some(&chrome),
        Some(&preview),
        0,
        theme_triple(&frappe.roles),
    );
    assert!(picker.is_open());
    assert!(!picker.is_switcher());
    assert!(picker.preview_scroll().is_visible());
    settle(&window);

    // Accessibility assertions (with GTK_A11Y enabled):
    assert_eq!(
        picker.query_entry().accessible_role(),
        gtk::AccessibleRole::TextBox
    );
    assert_eq!(
        picker.list_box().accessible_role(),
        gtk::AccessibleRole::List
    );
    let mut rows = Vec::new();
    collect_descendants::<gtk::ListBoxRow>(picker.list_box().upcast_ref(), &|_| true, &mut rows);
    assert_eq!(
        rows.len(),
        5,
        "all 5 BEAM items rendered without local filtering"
    );
    for (idx, row) in rows.iter().enumerate() {
        assert_eq!(row.accessible_role(), gtk::AccessibleRole::ListItem);
        if idx == 0 {
            assert!(row.has_css_class("minga-picker-row-selected"));
        } else {
            assert!(!row.has_css_class("minga-picker-row-selected"));
        }
    }

    // Check PUA icon glyph stripped, match highlight attributes applied, and status tone glyph + verbatim status drawn.
    let mut labels = Vec::new();
    collect_descendants::<gtk::Label>(rows[0].upcast_ref(), &|_| true, &mut labels);
    let first_title = labels
        .iter()
        .find(|l| l.text() == "picker_ui.ex")
        .expect("PUA icon stripped cleanly leaving picker_ui.ex");
    assert!(
        first_title.attributes().is_some(),
        "match highlight Pango AttrList must be present on matched item label"
    );
    assert!(
        labels.iter().any(|l| l.text() == "ready"),
        "status chip text drawn verbatim"
    );
    assert!(
        labels
            .iter()
            .any(|l| l.text() == status_tone_glyph(PickerStatusTone::Ready)),
        "status chip tone glyph drawn alongside color"
    );
    let mut active_dots = Vec::new();
    collect_descendants::<gtk::DrawingArea>(rows[0].upcast_ref(), &|_| true, &mut active_dots);
    assert!(
        active_dots
            .iter()
            .any(|d| d.has_css_class("minga-picker-active-dot") && d.is_visible()),
        "active row renders visible minga-picker-active-dot when FLAG_IS_ACTIVE (0x08) is set"
    );
    for (row_idx, (tone, verbatim)) in [
        (PickerStatusTone::Ready, "ready"),
        (PickerStatusTone::Checking, "needs key"),
        (PickerStatusTone::Warn, "stale index"),
        (PickerStatusTone::Error, "rate limit 429"),
        (PickerStatusTone::Neutral, "probing"),
    ]
    .iter()
    .enumerate()
    {
        let mut rlabels = Vec::new();
        collect_descendants::<gtk::Label>(rows[row_idx].upcast_ref(), &|_| true, &mut rlabels);
        assert!(
            rlabels.iter().any(|l| l.text() == *verbatim),
            "tone {tone:?} renders verbatim status {verbatim}"
        );
        assert!(
            rlabels.iter().any(|l| l.text() == status_tone_glyph(*tone)),
            "tone {tone:?} renders non-color glyph"
        );
        let word = status_tone_word(*tone);
        assert!(!word.is_empty(), "tone {tone:?} has descriptive word");
    }

    // Preview lines rendered with styling and hide when BEAM says has_preview == 0.
    let mut preview_labels = Vec::new();
    collect_descendants::<gtk::Label>(
        picker.preview_box().upcast_ref(),
        &|_| true,
        &mut preview_labels,
    );
    assert_eq!(preview_labels.len(), 2);
    assert!(
        preview_labels[0]
            .text()
            .contains("defmodule MingaEditor.PickerUI do")
    );
    assert!(preview_labels[0].attributes().is_some());

    // BEAM updates selection via GuiPickerSelection: announcement fires and selection moves ONLY per BEAM.
    let mut sel_chrome = chrome.clone();
    sel_chrome.header.selected_index = 1;
    sel_chrome.selected_item_id = 102;
    picker.present_picker(
        Some(&sel_chrome),
        Some(&preview),
        0,
        theme_triple(&frappe.roles),
    );
    settle(&window);
    assert!(!rows[0].has_css_class("minga-picker-row-selected"));
    assert!(rows[1].has_css_class("minga-picker-row-selected"));
    let announced = picker
        .last_announced()
        .expect("selection change records screen-reader announcement");
    assert!(announced.contains("picker.rs"));
    assert!(announced.contains("needs key"));

    // Moving BEAM selection onto active item 101 announces ", current".
    picker.present_picker(
        Some(&chrome),
        Some(&preview),
        0,
        theme_triple(&frappe.roles),
    );
    settle(&window);
    let active_announced = picker
        .last_announced()
        .expect("moving selection to active item records screen-reader announcement");
    assert!(
        active_announced.contains("picker_ui.ex") && active_announced.contains(", current"),
        "expected active item announcement with ', current', got {active_announced:?}"
    );
    picker.present_picker(
        Some(&sel_chrome),
        Some(&preview),
        0,
        theme_triple(&frappe.roles),
    );
    settle(&window);

    // Hide preview when BEAM says has_preview == 0.
    let mut no_prev = sel_chrome.clone();
    no_prev.header.has_preview = 0;
    picker.present_picker(Some(&no_prev), None, 0, theme_triple(&frappe.roles));
    assert!(!picker.preview_scroll().is_visible());

    // Restore preview for themed screenshots & :backdrop checks.
    for theme in &themes {
        sheet.set_roles(&theme.roles);
        picker.present_picker(Some(&chrome), Some(&preview), 0, theme_triple(&theme.roles));
        let active_png = render_png(&window, overlay.upcast_ref(), 960, 640);
        maybe_save(
            capture_dir.as_deref(),
            &format!("picker-popup-{}.png", theme.id),
            &active_png,
        );

        picker
            .widget()
            .set_state_flags(gtk::StateFlags::BACKDROP, false);
        let backdrop_png = render_png(&window, overlay.upcast_ref(), 960, 640);
        assert_ne!(
            active_png, backdrop_png,
            ":backdrop must visibly change picker in {}",
            theme.id
        );
        maybe_save(
            capture_dir.as_deref(),
            &format!("picker-backdrop-{}.png", theme.id),
            &backdrop_png,
        );
        picker.widget().unset_state_flags(gtk::StateFlags::BACKDROP);
    }
    sheet.set_roles(&frappe.roles);

    // 2. Typing, query reconciler, and zero frontend filtering/selection authority.
    sent.borrow_mut().clear();
    picker.present_picker(
        Some(&chrome),
        Some(&preview),
        0,
        theme_triple(&frappe.roles),
    );
    settle(&window);
    picker.query_entry().set_text("picker_ui");
    picker.query_entry().set_position(-1);
    while glib::MainContext::default().iteration(false) {}
    assert!(
        sent.borrow().iter().any(|m| matches!(
            m,
            Outbound::GuiAction(GuiAction::PickerQueryChanged { query, generation: 11, .. })
                if query == b"picker_ui"
        )),
        "typing emits PickerQueryChanged without locally filtering items"
    );
    let mut rows_after_type = Vec::new();
    collect_descendants::<gtk::ListBoxRow>(
        picker.list_box().upcast_ref(),
        &|_| true,
        &mut rows_after_type,
    );
    assert_eq!(
        rows_after_type.len(),
        5,
        "frontend never filters BEAM item list locally"
    );

    // Fast typing stale echo does not clobber local query; Tab completion defers subsequent key until frame ack.
    let mut stale_echo = chrome.clone();
    stale_echo.query.text = b"pic".to_vec();
    stale_echo.query.acknowledged_edit_seq = 0; // stale ack before latest edit
    picker.present_picker(
        Some(&stale_echo),
        Some(&preview),
        0,
        theme_triple(&frappe.roles),
    );
    assert_eq!(
        picker.query_entry().text().as_str(),
        "picker_ui",
        "stale BEAM echo must not overwrite newer typed query"
    );

    // Tab completion defers typed 'z' until BEAM frame acks, then replays it.
    sent.borrow_mut().clear();
    let tab_decision = picker.press_query_key(gdk::Key::Tab, gdk::ModifierType::empty());
    assert_eq!(tab_decision, glib::Propagation::Stop);
    assert!(sent.borrow().iter().any(|m| matches!(
        m,
        Outbound::KeyPress(KeyPress {
            codepoint: '\t',
            modifiers: 0,
            ..
        })
    )));
    let deferred = picker.press_query_key(gdk::Key::z, gdk::ModifierType::empty());
    assert_eq!(
        deferred,
        glib::Propagation::Stop,
        "key while Tab completion is inflight is deferred"
    );
    assert_eq!(picker.query_entry().text().as_str(), "picker_ui");

    let mut completed_chrome = chrome.clone();
    completed_chrome.query.text = b"lib/".to_vec();
    completed_chrome.header.activation_generation = 12;
    completed_chrome.query.generation = 12;
    let ack_seq = seq.get();
    picker.present_picker(
        Some(&completed_chrome),
        Some(&preview),
        ack_seq,
        theme_triple(&frappe.roles),
    );
    assert_eq!(
        picker.query_entry().text().as_str(),
        "lib/z",
        "deferred key replays on top of BEAM completion result"
    );

    // Fcitx5 / Wayland text-input-v3 order: IM commits text while preedit is still non-empty, then clears preedit via preedit-changed("").
    sent.borrow_mut().clear();
    let entry_delegate = picker
        .query_entry()
        .delegate()
        .expect("query_entry exposes internal gtk::Text delegate")
        .downcast::<gtk::Text>()
        .expect("delegate is gtk::Text");
    entry_delegate.emit_by_name::<()>("preedit-changed", &[&"ni"]);
    let mut insert_pos = picker.query_entry().text().chars().count() as i32;
    picker
        .query_entry()
        .insert_text("\u{4F60}", &mut insert_pos);
    entry_delegate.emit_by_name::<()>("preedit-changed", &[&""]);
    assert!(
        sent.borrow().iter().any(|m| matches!(
            m,
            Outbound::GuiAction(GuiAction::PickerQueryChanged { query, .. })
                if query == "lib/z\u{4F60}".as_bytes()
        )),
        "IM commit emitted while preedit is active must still send PickerQueryChanged"
    );

    // 3. Clicking an item sends SemanticItemActivate(PickerActivateItem, big-endian ID) and never moves local selection.
    sent.borrow_mut().clear();
    picker.present_picker(
        Some(&chrome),
        Some(&preview),
        ack_seq,
        theme_triple(&frappe.roles),
    );
    settle(&window);
    let mut click_rows = Vec::new();
    collect_descendants::<gtk::ListBoxRow>(
        picker.list_box().upcast_ref(),
        &|_| true,
        &mut click_rows,
    );
    click_rows[2].emit_by_name::<()>("activate", &[]);
    assert!(
        sent.borrow().iter().any(|m| matches!(
            m,
            Outbound::GuiAction(GuiAction::SemanticItemActivate {
                activation: SemanticActivation::PickerActivateItem,
                generation: 11,
                item_id,
            }) if item_id == &103u32.to_be_bytes()
        )),
        "clicking row emits PickerActivateItem with big-endian activation_id"
    );
    assert!(
        click_rows[0].has_css_class("minga-picker-row-selected"),
        "clicked row does NOT locally steal selection from BEAM"
    );
    assert!(!click_rows[2].has_css_class("minga-picker-row-selected"));

    // 4. Clicking outside and pressing Escape send dismiss and do NOT close the surface locally.
    sent.borrow_mut().clear();
    assert!(picker.press_outside_at(4.0, 620.0));
    assert!(sent.borrow().iter().any(|m| matches!(
        m,
        Outbound::GuiAction(GuiAction::SemanticItemActivate {
            activation: SemanticActivation::PickerDismiss,
            generation: 11,
            item_id,
        }) if item_id.is_empty()
    )));
    assert!(
        picker.is_open(),
        "outside click must not close picker without BEAM frame"
    );

    sent.borrow_mut().clear();
    let esc = picker.press_query_key(gdk::Key::Escape, gdk::ModifierType::empty());
    assert_eq!(esc, glib::Propagation::Stop);
    assert!(sent.borrow().iter().any(|m| matches!(
        m,
        Outbound::KeyPress(KeyPress {
            codepoint: '\x1b',
            modifiers: 0,
            ..
        })
    )));
    assert!(
        picker.is_open(),
        "Escape must not close picker without BEAM frame"
    );

    // 5. All states: no items, no matches, loading, error, long list + scroll PickerFit, wide items <= 600 px.
    let no_items = PickerChrome {
        header: GuiPickerHeader {
            visible: 1,
            title: b"Buffers".to_vec(),
            activation_generation: 20,
            ..Default::default()
        },
        query: GuiPickerQuery {
            generation: 20,
            ..Default::default()
        },
        load_status: GuiPickerLoadStatus {
            status: 0,
            message: Vec::new(),
        },
        empty: Some(GuiPickerEmpty {
            empty: EmptyList {
                glyph: b"".to_vec(),
                title: b"No open buffers".to_vec(),
                why: b"Open a file or start a scratch buffer.".to_vec(),
                selected: 0,
                actions: vec![EmptyListAction {
                    id: b"find_file".to_vec(),
                    key: b"SPC f f".to_vec(),
                    label: b"Find file".to_vec(),
                }],
            },
            list_keys: 1,
            hints: vec![key_hint("ESC", "close")],
        }),
        ..Default::default()
    };
    picker.present_picker(Some(&no_items), None, 0, theme_triple(&frappe.roles));
    settle(&window);
    let mut empty_labels = Vec::new();
    collect_descendants::<gtk::Label>(
        picker.popup_card().upcast_ref(),
        &|_| true,
        &mut empty_labels,
    );
    assert!(empty_labels.iter().any(|l| l.text() == "No open buffers"));
    maybe_save(
        capture_dir.as_deref(),
        "picker-empty-no-items.png",
        &render_png(&window, overlay.upcast_ref(), 960, 640),
    );

    let mut no_matches = no_items.clone();
    no_matches.header.activation_generation = 21;
    no_matches.query = GuiPickerQuery {
        text: b"zzzz_nonexistent".to_vec(),
        generation: 21,
        acknowledged_edit_seq: 0,
    };
    no_matches.empty = Some(GuiPickerEmpty {
        empty: EmptyList {
            glyph: b"".to_vec(),
            title: b"No matching files".to_vec(),
            why: b"No items match \"zzzz_nonexistent\".".to_vec(),
            selected: 0,
            actions: vec![EmptyListAction {
                id: b"clear_query".to_vec(),
                key: b"C-u".to_vec(),
                label: b"Clear query".to_vec(),
            }],
        },
        list_keys: 1,
        hints: vec![],
    });
    picker.present_picker(Some(&no_matches), None, 0, theme_triple(&frappe.roles));
    settle(&window);
    maybe_save(
        capture_dir.as_deref(),
        "picker-empty-no-matches.png",
        &render_png(&window, overlay.upcast_ref(), 960, 640),
    );

    let loading = PickerChrome {
        header: GuiPickerHeader {
            visible: 1,
            title: b"Models".to_vec(),
            activation_generation: 22,
            ..Default::default()
        },
        query: GuiPickerQuery {
            generation: 22,
            ..Default::default()
        },
        load_status: GuiPickerLoadStatus {
            status: 1, // Loading
            message: b"Loading providers and models...".to_vec(),
        },
        ..Default::default()
    };
    picker.present_picker(Some(&loading), None, 0, theme_triple(&frappe.roles));
    settle(&window);
    let mut load_labels = Vec::new();
    collect_descendants::<gtk::Label>(
        picker.popup_card().upcast_ref(),
        &|_| true,
        &mut load_labels,
    );
    assert!(
        load_labels
            .iter()
            .any(|l| l.text() == "Loading providers and models...")
    );
    maybe_save(
        capture_dir.as_deref(),
        "picker-loading.png",
        &render_png(&window, overlay.upcast_ref(), 960, 640),
    );

    let load_error = PickerChrome {
        header: GuiPickerHeader {
            visible: 1,
            title: b"Models".to_vec(),
            activation_generation: 23,
            ..Default::default()
        },
        query: GuiPickerQuery {
            generation: 23,
            ..Default::default()
        },
        load_status: GuiPickerLoadStatus {
            status: 2, // Error
            message: b"Provider index failed: ECONNREFUSED".to_vec(),
        },
        ..Default::default()
    };
    picker.present_picker(Some(&load_error), None, 0, theme_triple(&frappe.roles));
    settle(&window);
    let mut err_labels = Vec::new();
    collect_descendants::<gtk::Label>(picker.popup_card().upcast_ref(), &|_| true, &mut err_labels);
    assert!(
        err_labels
            .iter()
            .any(|l| l.text().contains("Provider index failed: ECONNREFUSED"))
    );
    maybe_save(
        capture_dir.as_deref(),
        "picker-error.png",
        &render_png(&window, overlay.upcast_ref(), 960, 640),
    );

    // Wide items stay clamped <= POPUP_MAX_WIDTH_PX (600 px) and long list reports PickerFit on scroll/resize.
    let long_items: Vec<PickerItem> = (0..120u32)
        .map(|i| {
            make_item(
                1000 + i,
                &format!(
                    "very_long_file_name_{i}_with_extensive_segments_that_must_ellipsize_cleanly_inside_six_hundred_pixels.rs"
                ),
                &format!(
                    "deep/nested/workspace/subdirectory/level_one/level_two/level_three/item_{i}/implementation_module.rs"
                ),
                "Rust",
                0x00,
                &[],
                "",
                PickerStatusTone::Neutral,
            )
        })
        .collect();
    let long_chrome = base_popup_chrome("Find File", "", long_items, 0, 24, false);
    sent.borrow_mut().clear();
    picker.present_picker(Some(&long_chrome), None, 0, theme_triple(&frappe.roles));
    settle(&window);
    assert!(
        picker.popup_card().width() <= POPUP_MAX_WIDTH_PX,
        "popup width {} must not exceed 600 px",
        picker.popup_card().width()
    );
    let vadj = picker.list_scroll().vadjustment();
    vadj.set_value(vadj.value() + 60.0);
    while glib::MainContext::default().iteration(false) {}
    assert!(
        sent.borrow().iter().any(|m| matches!(
            m,
            Outbound::GuiAction(GuiAction::PickerFit { generation: 24, rows }) if *rows > 0
        )),
        "scrolling/resizing long list emits PickerFit"
    );

    // 6. Switcher drawer (presentation == 1) in all 3 themes + clicking hint pill + clicking row.
    let switcher_items = vec![
        make_item(
            501,
            "\u{E62D} agent_loop.ex",
            "lib/minga_agent/agent_loop.ex",
            "2m ago",
            0x02,
            &[],
            "",
            PickerStatusTone::Neutral,
        ),
        make_item(
            502,
            "\u{E7A8} picker.rs",
            "rust/minga-gtk/src/surface/picker.rs",
            "modified",
            0x00,
            &[],
            "",
            PickerStatusTone::Warn,
        ),
    ];
    let mut switcher_chrome = base_popup_chrome("Open", "", switcher_items, 1, 30, false);
    switcher_chrome.header.presentation = 1;
    switcher_chrome.hints = vec![
        key_hint("SPC", "open"),
        key_hint("d", "close"),
        key_hint("ESC", "back"),
    ];
    picker.present_picker(Some(&switcher_chrome), None, 0, theme_triple(&frappe.roles));
    settle(&window);
    assert!(picker.is_switcher());
    assert!(picker.switcher_box().is_visible());
    assert!(!picker.popup_card().is_visible());

    let mut sw_rows = Vec::new();
    collect_descendants::<gtk::ListBoxRow>(picker.list_box().upcast_ref(), &|_| true, &mut sw_rows);
    assert!(sw_rows[1].has_css_class("minga-picker-row-selected"));
    let mut hint_pills = Vec::new();
    collect_descendants::<gtk::Box>(
        picker.switcher_box().upcast_ref(),
        &|b| b.has_css_class("minga-picker-hint-pill"),
        &mut hint_pills,
    );
    assert_eq!(
        hint_pills.len(),
        3,
        "Switcher header renders all hint pills"
    );
    sent.borrow_mut().clear();
    sw_rows[1].emit_by_name::<()>("activate", &[]);
    assert!(
        sent.borrow().iter().any(|m| matches!(
            m,
            Outbound::GuiAction(GuiAction::SemanticItemActivate {
                activation: SemanticActivation::PickerActivateItem,
                generation: 30,
                item_id,
            }) if item_id == &502u32.to_be_bytes()
        )),
        "clicking Switcher row emits PickerActivateItem"
    );

    for theme in &themes {
        sheet.set_roles(&theme.roles);
        picker.present_picker(Some(&switcher_chrome), None, 0, theme_triple(&theme.roles));
        maybe_save(
            capture_dir.as_deref(),
            &format!("picker-switcher-{}.png", theme.id),
            &render_png(&window, overlay.upcast_ref(), 960, 640),
        );
    }
    sheet.set_roles(&frappe.roles);

    // 7. Menu-style pickers triggered from AgentComposer model pill & paperclip button.
    let composer_sent = Rc::new(RefCell::new(Vec::<Outbound>::new()));
    let composer_log = Rc::clone(&composer_sent);
    let composer_sink = IntentSink::new(move |msg| {
        composer_log.borrow_mut().push(msg.clone());
        true
    });
    let composer = AgentComposer::new(composer_sink);
    let composer_box = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .valign(gtk::Align::End)
        .build();
    composer_box.append(&composer.widget());
    overlay.remove_overlay(&picker.widget());
    let composer_overlay = gtk::Overlay::builder().hexpand(true).vexpand(true).build();
    composer_overlay.set_child(Some(&composer_box));
    composer_overlay.add_overlay(&picker.widget());
    window.set_child(Some(&composer_overlay));

    let chat = Chat {
        visible: true,
        input_focused: true,
        model_pill: "claude-sonnet-4 \u{00b7} medium".as_bytes().to_vec(),
        draft_attachments: GuiAgentChatDraftAttachments { count: 2, offer: 1 },
        ..Chat::default()
    };
    composer.present_chat(&chat, None, Some(frappe.roles.clone()), false);
    settle(&window);

    let model_btn =
        find_descendant::<gtk::Button>(composer.widget().upcast_ref(), &|b: &gtk::Button| {
            b.has_css_class("minga-model-pill")
        })
        .expect("AgentComposer has model pill button");
    let attach_btn =
        find_descendant::<gtk::Button>(composer.widget().upcast_ref(), &|b: &gtk::Button| {
            b.has_css_class("minga-composer-attach")
        })
        .expect("AgentComposer has attach button");

    composer_sent.borrow_mut().clear();
    model_btn.emit_clicked();
    assert!(composer_sent.borrow().iter().any(|m| matches!(
        m,
        Outbound::GuiAction(GuiAction::ExecuteCommand { name }) if name == b"agent_pick_model"
    )));

    let model_picker = base_popup_chrome(
        "Model",
        "",
        vec![
            make_item(
                701,
                "claude-sonnet-4",
                "Anthropic · 200k context",
                "selected",
                0x09,
                &[],
                "ready",
                PickerStatusTone::Ready,
            ),
            make_item(
                702,
                "qwen2.5-coder:14b",
                "Ollama · local",
                "",
                0x01,
                &[],
                "key missing",
                PickerStatusTone::Warn,
            ),
        ],
        0,
        40,
        false,
    );
    picker.present_picker(Some(&model_picker), None, 0, theme_triple(&frappe.roles));
    settle(&window);
    maybe_save(
        capture_dir.as_deref(),
        "picker-model-menu.png",
        &render_png(&window, composer_overlay.upcast_ref(), 960, 640),
    );
    let mut model_rows = Vec::new();
    collect_descendants::<gtk::ListBoxRow>(
        picker.list_box().upcast_ref(),
        &|_| true,
        &mut model_rows,
    );
    sent.borrow_mut().clear();
    model_rows[1].emit_by_name::<()>("activate", &[]);
    assert!(sent.borrow().iter().any(|m| matches!(
        m,
        Outbound::GuiAction(GuiAction::SemanticItemActivate {
            activation: SemanticActivation::PickerActivateItem,
            generation: 40,
            item_id,
        }) if item_id == &702u32.to_be_bytes()
    )));

    composer_sent.borrow_mut().clear();
    attach_btn.emit_clicked();
    assert!(composer_sent.borrow().iter().any(|m| matches!(
        m,
        Outbound::GuiAction(GuiAction::ExecuteCommand { name }) if name == b"agent_attach_files"
    )));

    let attach_picker = base_popup_chrome(
        "Draft attachments",
        "",
        vec![
            make_item(
                801,
                "picker_ui.ex",
                "lib/minga_editor/picker_ui.ex",
                "file",
                0x00,
                &[],
                "attached",
                PickerStatusTone::Checking,
            ),
            make_item(
                802,
                "Remove all draft attachments",
                "Clear 2 attached items",
                "",
                0x00,
                &[],
                "",
                PickerStatusTone::Neutral,
            ),
        ],
        0,
        41,
        false,
    );
    picker.present_picker(Some(&attach_picker), None, 0, theme_triple(&frappe.roles));
    settle(&window);
    maybe_save(
        capture_dir.as_deref(),
        "picker-attachments-menu.png",
        &render_png(&window, composer_overlay.upcast_ref(), 960, 640),
    );
    let mut attach_rows = Vec::new();
    collect_descendants::<gtk::ListBoxRow>(
        picker.list_box().upcast_ref(),
        &|_| true,
        &mut attach_rows,
    );
    sent.borrow_mut().clear();
    attach_rows[0].emit_by_name::<()>("activate", &[]);
    assert!(sent.borrow().iter().any(|m| matches!(
        m,
        Outbound::GuiAction(GuiAction::SemanticItemActivate {
            activation: SemanticActivation::PickerActivateItem,
            generation: 41,
            item_id,
        }) if item_id == &801u32.to_be_bytes()
    )));

    // 8. Reduce Motion (`gtk-enable-animations = false`) vs normal 100 ms fade transition.
    assert_eq!(FADE_DURATION_MS, 100);
    assert_eq!(MAX_QUERY_BYTES, u16::MAX as usize);

    let settings = gtk::Settings::default().expect("settings exist");
    settings.set_gtk_enable_animations(true);
    while glib::MainContext::default().iteration(false) {}
    assert!(!picker.widget().has_css_class("minga-picker-instant"));
    assert!(picker.widget().has_css_class("minga-picker-open"));
    picker.present_picker(None, None, 0, theme_triple(&frappe.roles));
    assert!(
        !picker.widget().has_css_class("minga-picker-open")
            && !picker.widget().can_target()
            && picker.widget().is_visible(),
        "closing with animations enabled starts 100 ms fade transition before hiding"
    );
    pump_until("fade out finishes", || !picker.widget().is_visible());

    settings.set_gtk_enable_animations(false);
    while glib::MainContext::default().iteration(false) {}
    assert!(
        picker.widget().has_css_class("minga-picker-instant"),
        "Reduce Motion marks host instant"
    );
    picker.present_picker(Some(&chrome), None, 0, theme_triple(&frappe.roles));
    assert!(picker.widget().is_visible());
    picker.present_picker(None, None, 0, theme_triple(&frappe.roles));
    assert!(
        !picker.widget().is_visible(),
        "Reduce Motion hides picker immediately without fade timer"
    );

    // ── /branch turn picker with History only warning notice ──
    {
        let mut branch_chrome = base_popup_chrome(
            "Branch at turn",
            "",
            vec![
                make_item(
                    1,
                    "Turn 1",
                    "Refactor the retry loop with jittered backoff",
                    "4:12 PM",
                    0x00,
                    &[],
                    "",
                    PickerStatusTone::None,
                ),
                make_item(
                    2,
                    "Turn 2",
                    "Add focused tests for timeout recovery and cancellation",
                    "4:18 PM",
                    0x00,
                    &[],
                    "",
                    PickerStatusTone::None,
                ),
                make_item(
                    3,
                    "Turn 3",
                    "Update AGENTIC-KEYMAP docs for bare /branch",
                    "4:22 PM",
                    0x00,
                    &[],
                    "",
                    PickerStatusTone::None,
                ),
            ],
            0,
            77,
            false,
        );
        for item in &mut branch_chrome.items {
            item.group = b"Turns".to_vec();
        }
        branch_chrome.group_notices = vec![minga_wire::generated::messages::PickerGroupNotice {
            group: b"Turns".to_vec(),
            status: b"History only".to_vec(),
            status_tone: PickerStatusTone::Warn,
            message: b"Rewinds conversation history only; file edits stay on disk. Use Review (SPC a r / SPC a u) to revert edits.".to_vec(),
        }];
        branch_chrome.placeholder = b"Filter turns\xe2\x80\xa6".to_vec();
        branch_chrome.row_layout = minga_wire::generated::enums::GuiPickerRowLayout::Inline;

        if let Some(dir) = capture_dir.as_deref() {
            let astrodark = themes.iter().find(|t| t.id == "astrodark").unwrap();
            let latte = themes.iter().find(|t| t.id == "catppuccin_latte").unwrap();
            for (theme_name, theme) in [
                ("astrodark", astrodark),
                ("catppuccin_frappe", frappe),
                ("catppuccin_latte", latte),
            ] {
                sheet.set_roles(&theme.roles);
                picker.present_picker(Some(&branch_chrome), None, 0, theme_triple(&theme.roles));
                window.set_default_size(960, 640);
                settle(&window);
                maybe_save(
                    Some(dir),
                    &format!("6757-branch-picker-{theme_name}-normal.png"),
                    &render_png(&window, composer_overlay.upcast_ref(), 960, 640),
                );
                window.set_default_size(420, 640);
                settle(&window);
                maybe_save(
                    Some(dir),
                    &format!("6757-branch-picker-{theme_name}-narrow.png"),
                    &render_png(&window, composer_overlay.upcast_ref(), 420, 640),
                );
            }
            window.set_default_size(960, 640);
        } else {
            picker.present_picker(Some(&branch_chrome), None, 0, theme_triple(&frappe.roles));
            settle(&window);
        }
        assert!(
            find_descendant(picker.list_box().upcast_ref(), |l: &gtk::Label| {
                l.text().contains("Rewinds conversation history only")
            })
            .is_some(),
            "branch picker must show history-only notice"
        );
    }

    // Keep ActMenuTarget variant reachable and tested cleanly on Picker::new.
    let _ = ActMenuTarget::Picker {
        generation: 1,
        activation_id: 1,
    };

    window.destroy();
    while glib::MainContext::default().iteration(false) {}
    assert_eq!(
        picker.inner_strong_count(),
        1,
        "no Rc cycles leak PickerInner after window destroy"
    );
}
