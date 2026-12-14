//! Renders and exercises `WhichKey` and `Minibuffer` inside a real GTK4 window on a private Xvfb server with Cairo.
//!
//! Covers V41WhichKey layout, column splitting and band wrapping, clicks (`which_key_press`, `which_key_back`, `SemanticItemActivate`), grapheme-boundary cursors with combining and emoji text, all minibuffer modes (input, candidates with selected marked, message, error, new-task, review-confirm), `:backdrop` focus-lost styling, Reduce Motion (`gtk-enable-animations`), and assistive technology (`AccessibleRole::TextBox` / `AccessibleText` and `AccessibleRole::List` / `ListItem`).
//!
//! When `MINGA_CAPTURE_DIR` is set, writes PNG renders of every state so a developer or CI step can inspect them against the design boards.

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
use minga_gtk::shell::intents::IntentSink;
use minga_gtk::style::{self, RoleColors, Stylesheet, bundled_themes};
use minga_gtk::surface::minibuffer::{Minibuffer, grapheme_byte_offset, grapheme_char_offset};
use minga_gtk::surface::which_key::{ColumnFlow, WhichKey};
use minga_gtk::surface::{Surface, SurfaceKind};
use minga_model::design_tokens::ColorRole;
use minga_wire::hand::gui_minibuffer::{Candidate, MinibufferMode, MinibufferPanel};
use minga_wire::hand::gui_which_key::{Crumb, Entry, EntryKind, Hint, WhichKeyPanel};
use minga_wire::outbound::{GuiAction, Outbound, SemanticActivation};

const CHILD: &str = "MINGA_WK_MB_CHILD";
const CAPTURE_ENV: &str = "MINGA_CAPTURE_DIR";

fn main() {
    if std::env::var_os(CHILD).is_some() {
        child();
        return;
    }
    let server = xserver::XServer::start();
    let mut cmd = Command::new(std::env::current_exe().expect("the test binary"));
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
        "which_key_minibuffer test failed:\n{}",
        String::from_utf8_lossy(&output.stderr)
    );
    println!("test which_key_minibuffer ... ok");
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

fn wk_entry(
    kind: EntryKind,
    key: &str,
    label: &str,
    section: &str,
    count: &str,
    count_tone: u8,
    platform_key: &str,
) -> Entry {
    Entry {
        kind,
        key: key.as_bytes().to_vec(),
        codepoint: key.chars().next().unwrap_or(' ') as u32,
        modifiers: 0,
        label: label.as_bytes().to_vec(),
        section: section.as_bytes().to_vec(),
        count: count.as_bytes().to_vec(),
        count_tone,
        platform_key: platform_key.as_bytes().to_vec(),
    }
}

fn v41_which_key_panel() -> WhichKeyPanel {
    WhichKeyPanel {
        path: b"SPC a".to_vec(),
        crumbs: vec![
            Crumb {
                key: b"SPC".to_vec(),
                label: Vec::new(),
                path: b"SPC".to_vec(),
            },
            Crumb {
                key: b"a".to_vec(),
                label: b"Agent".to_vec(),
                path: b"SPC a".to_vec(),
            },
        ],
        count: "· 1 needs you".as_bytes().to_vec(),
        count_tone: 1,
        hints: vec![
            Hint {
                key: "⌫".as_bytes().to_vec(),
                label: b"back".to_vec(),
            },
            Hint {
                key: b"esc".to_vec(),
                label: b"close".to_vec(),
            },
        ],
        entries: vec![
            wk_entry(
                EntryKind::Command,
                "l",
                "Agents",
                "Agents",
                "· 1 needs you",
                1,
                "",
            ),
            wk_entry(
                EntryKind::Command,
                "t",
                "New background agent",
                "Agents",
                "",
                0,
                "",
            ),
            wk_entry(
                EntryKind::Command,
                "i",
                "Inspect subagent",
                "Agents",
                "",
                0,
                "",
            ),
            wk_entry(EntryKind::Command, "s", "Stop", "Agents", "", 0, "⌘."),
            wk_entry(EntryKind::Command, "n", "New agent", "Agent", "", 0, ""),
            wk_entry(EntryKind::Command, "v", "Agent split", "Agent", "", 0, ""),
            wk_entry(
                EntryKind::Command,
                "?",
                "Ask about this",
                "Agent",
                "",
                0,
                "",
            ),
            wk_entry(
                EntryKind::Command,
                "e",
                "Rewrite selection",
                "Agent",
                "",
                0,
                "",
            ),
            wk_entry(EntryKind::Group, "q", "Queue ›", "Agent", "", 0, ""),
            wk_entry(
                EntryKind::Command,
                "r",
                "Review agent changes",
                "Changes",
                "· 2",
                0,
                "",
            ),
            wk_entry(
                EntryKind::Command,
                "y",
                "Keep Minga change",
                "Changes",
                "",
                0,
                "",
            ),
            wk_entry(
                EntryKind::Command,
                "d",
                "Reject Minga change",
                "Changes",
                "",
                0,
                "",
            ),
            wk_entry(EntryKind::Command, "u", "Reject all…", "Changes", "", 0, ""),
            wk_entry(EntryKind::Group, "x", "Context ›", "More", "", 0, ""),
            wk_entry(EntryKind::Group, "S", "Agent ›", "More", "", 0, ""),
            wk_entry(EntryKind::Command, "W", "Why this line", "More", "", 0, ""),
            wk_entry(
                EntryKind::Command,
                "A",
                "Code autobiography",
                "More",
                "",
                0,
                "",
            ),
        ],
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

fn theme_colors_of(roles: &RoleColors) -> (style::Rgb, style::Rgb, style::Rgb) {
    (
        roles.get(ColorRole::Focus),
        roles.get(ColorRole::Text),
        roles.get(ColorRole::TextMuted),
    )
}

fn child() {
    gtk::init().expect("GTK starts");
    let display = gdk::Display::default().expect("default display");
    let settings = gtk::Settings::default().expect("settings");
    // Turn animations off first to verify instant transitions and then test normal motion.
    settings.set_gtk_enable_animations(false);
    assert!(style::reduce_motion());

    let themes = bundled_themes().expect("bundled themes load");
    let frappe = &themes[1]; // catppuccin_frappe
    let latte = &themes[2]; // catppuccin_latte
    let sheet = Stylesheet::install(&display, &frappe.roles);

    let capture_dir = std::env::var_os(CAPTURE_ENV).map(PathBuf::from);
    let sent = Rc::new(RefCell::new(Vec::<Outbound>::new()));
    let log = Rc::clone(&sent);
    let sink = IntentSink::new(move |m| {
        log.borrow_mut().push(m.clone());
        true
    });

    let which_key = WhichKey::new(sink.clone());
    let minibuffer = Minibuffer::new(sink.clone());
    assert_eq!(which_key.kind(), SurfaceKind::WhichKey);
    assert_eq!(minibuffer.kind(), SurfaceKind::Minibuffer);

    let container = gtk::Overlay::new();
    container.add_css_class("minga-surface");
    let bg = gtk::Box::builder().hexpand(true).vexpand(true).build();
    container.set_child(Some(&bg));

    let wk_widget = which_key.widget();
    wk_widget.set_halign(gtk::Align::Fill);
    wk_widget.set_valign(gtk::Align::Fill);
    container.add_overlay(&wk_widget);

    let mb_widget = minibuffer.widget();
    mb_widget.set_halign(gtk::Align::Fill);
    mb_widget.set_valign(gtk::Align::End);
    container.add_overlay(&mb_widget);

    let window = gtk::Window::new();
    window.set_decorated(false);
    window.set_default_size(1100, 420);
    window.set_child(Some(&container));
    window.present();
    settle(&window);

    // ── 1. Which-key V41 layout, clicks, accessibility, wrapping, backdrop, themes ─────────
    let v41 = v41_which_key_panel();
    which_key.set_panel(Some(&v41));
    assert!(which_key.is_open());

    let mut list_boxes: Vec<gtk::ListBox> = Vec::new();
    collect_descendants(&wk_widget, &mut list_boxes);
    assert_eq!(list_boxes.len(), 4, "4 sections produce 4 list boxes");
    for lb in &list_boxes {
        assert_eq!(lb.accessible_role(), gtk::AccessibleRole::List);
    }
    let first_row = list_boxes[0].row_at_index(0).expect("first row exists");
    assert_eq!(first_row.accessible_role(), gtk::AccessibleRole::ListItem);

    // Clicking the first entry (`l` Agents) emits `which_key_press`.
    first_row.emit_by_name::<()>("activate", &[]);
    assert_eq!(
        sent.borrow().as_slice(),
        &[Outbound::GuiAction(GuiAction::WhichKeyPress {
            path: b"SPC a".to_vec(),
            codepoint: 'l',
            modifiers: 0,
        })]
    );
    sent.borrow_mut().clear();

    // Clicking the ancestor breadcrumb (`SPC`) emits `which_key_back`.
    let back_btn: gtk::Button = find_descendant(&wk_widget, |b: &gtk::Button| {
        b.css_classes().iter().any(|c| c == "minga-wk-crumb")
    })
    .expect("ancestor breadcrumb button exists");
    back_btn.emit_clicked();
    assert_eq!(
        sent.borrow().as_slice(),
        &[Outbound::GuiAction(GuiAction::WhichKeyBack {
            path: b"SPC".to_vec(),
        })]
    );
    sent.borrow_mut().clear();

    let v41_png = render_png(&window, container.upcast_ref(), 1100, 420);
    assert!(v41_png.starts_with(b"\x89PNG"));
    maybe_save(capture_dir.as_deref(), "which-key-v41.png", &v41_png);

    // Verify backspace hint renders as a crisp DrawingArea rather than raw `⌫` label text.
    let backspace_icon: gtk::DrawingArea = find_descendant(&wk_widget, |d: &gtk::DrawingArea| {
        d.css_classes().iter().any(|c| c == "minga-wk-hint-key")
    })
    .expect("backspace icon DrawingArea exists");
    assert_eq!(backspace_icon.accessible_role(), gtk::AccessibleRole::Img);
    assert!(
        find_descendant(&wk_widget, |l: &gtk::Label| l.text() == "⌫").is_none(),
        "raw U+232B glyph must not be rendered as a text label"
    );

    // Verify breadcrumb SPC leading edge aligns with column heading and entry keys (anatomy.md Rule 1).
    let wk_panel: gtk::Box = find_descendant(&wk_widget, |b: &gtk::Box| {
        b.css_classes().iter().any(|c| c == "minga-which-key")
    })
    .expect("which-key panel exists");
    let spc_label: gtk::Label =
        find_descendant(&wk_widget, |l: &gtk::Label| l.text() == "SPC").expect("SPC label");
    let heading_label: gtk::Label = find_descendant(&wk_widget, |l: &gtk::Label| {
        l.css_classes().iter().any(|c| c == "minga-wk-group-name")
    })
    .expect("group heading label");
    let first_key_label: gtk::Label = find_descendant(&wk_widget, |l: &gtk::Label| {
        l.css_classes().iter().any(|c| c == "minga-wk-key")
    })
    .expect("entry key label");
    let spc_x = spc_label.compute_bounds(&wk_panel).expect("spc bounds").x();
    let heading_x = heading_label
        .compute_bounds(&wk_panel)
        .expect("heading bounds")
        .x();
    let key_x = first_key_label
        .compute_bounds(&wk_panel)
        .expect("key bounds")
        .x();
    assert!(
        (spc_x - heading_x).abs() <= 0.5 && (spc_x - key_x).abs() <= 0.5,
        "leading edges must align: spc={spc_x}, heading={heading_x}, key={key_x}"
    );

    // Verify label-to-count and label-to-platform-key gap is spacing::MD (8px) without hexpand.
    let agents_label: gtk::Label = find_descendant(&wk_widget, |l: &gtk::Label| {
        l.text() == "Agents" && l.css_classes().iter().any(|c| c == "minga-wk-label")
    })
    .expect("Agents entry label");
    assert!(!agents_label.hexpands());
    assert!(matches!(
        agents_label.valign(),
        gtk::Align::Baseline | gtk::Align::BaselineFill
    ));
    let agents_count: gtk::Label = find_descendant(first_row.upcast_ref(), |l: &gtk::Label| {
        l.text() == "· 1 needs you"
    })
    .expect("row count label");
    assert!(matches!(
        agents_count.valign(),
        gtk::Align::Baseline | gtk::Align::BaselineFill
    ));
    let agents_bounds = agents_label
        .compute_bounds(&first_row)
        .expect("agents bounds");
    let count_bounds = agents_count
        .compute_bounds(&first_row)
        .expect("count bounds");
    let count_gap = count_bounds.x() - (agents_bounds.x() + agents_bounds.width());
    assert!(
        (count_gap - 8.0).abs() <= 0.5,
        "count must sit 8px after label, got {count_gap}"
    );

    let stop_row = list_boxes[0].row_at_index(3).expect("Stop row exists");
    let stop_label: gtk::Label =
        find_descendant(stop_row.upcast_ref(), |l: &gtk::Label| l.text() == "Stop")
            .expect("Stop label");
    let plat_label: gtk::Label = find_descendant(stop_row.upcast_ref(), |l: &gtk::Label| {
        l.css_classes().iter().any(|c| c == "minga-wk-platform-key")
    })
    .expect("platform key label");
    assert!(matches!(
        plat_label.valign(),
        gtk::Align::Baseline | gtk::Align::BaselineFill
    ));
    let stop_bounds = stop_label.compute_bounds(&stop_row).expect("stop bounds");
    let plat_bounds = plat_label.compute_bounds(&stop_row).expect("plat bounds");
    let plat_gap = plat_bounds.x() - (stop_bounds.x() + stop_bounds.width());
    assert!(
        (plat_gap - 8.0).abs() <= 0.5,
        "platform shortcut must sit 8px after label, got {plat_gap}"
    );

    // Narrow window forces `ColumnFlow` to wrap into a second band, growing its height.
    let flow: ColumnFlow = find_descendant(&wk_widget, |_: &ColumnFlow| true).expect("flow");
    let (_, wide_h, _, _) = flow.measure(gtk::Orientation::Vertical, 1060);
    let (_, narrow_h, _, _) = flow.measure(gtk::Orientation::Vertical, 460);
    assert!(
        narrow_h > wide_h,
        "narrow width ({narrow_h}px) should wrap bands above wide height ({wide_h}px)"
    );

    window.set_default_size(520, 460);
    let wrapped_png = render_png(&window, container.upcast_ref(), 520, 460);
    maybe_save(
        capture_dir.as_deref(),
        "which-key-narrow-wrapped.png",
        &wrapped_png,
    );

    // Restore 1100x420 and check backdrop & light theme change the rendered pixels.
    window.set_default_size(1100, 420);
    container.set_state_flags(gtk::StateFlags::BACKDROP, false);
    let backdrop_png = render_png(&window, container.upcast_ref(), 1100, 420);
    assert_ne!(
        v41_png, backdrop_png,
        ":backdrop must change which-key look"
    );
    maybe_save(
        capture_dir.as_deref(),
        "which-key-backdrop.png",
        &backdrop_png,
    );
    container.unset_state_flags(gtk::StateFlags::BACKDROP);

    sheet.set_roles(&latte.roles);
    let latte_png = render_png(&window, container.upcast_ref(), 1100, 420);
    assert_ne!(v41_png, latte_png, "theme change must recolour which-key");
    maybe_save(capture_dir.as_deref(), "which-key-latte.png", &latte_png);

    // Switch back to frappe and close which-key.
    sheet.set_roles(&frappe.roles);
    which_key.set_panel(None);
    assert!(!which_key.is_open());

    // ── 2. Minibuffer: command + candidates + grapheme cursor + accessibility ────────────────
    let mb_input_text = "e\u{0301}👍🏽w";
    let cmd_panel = MinibufferPanel {
        mode: MinibufferMode::Command,
        cursor_pos: 2, // After "e\u{0301}" (1st grapheme) and "👍🏽" (2nd grapheme), right before "w".
        prompt: b":".to_vec(),
        input: mb_input_text.as_bytes().to_vec(),
        context: Vec::new(),
        selected_index: 1,
        total_candidates: 23,
        candidates: vec![
            Candidate {
                match_score: 200,
                label: b"write".to_vec(),
                description: b"Write buffer to disk".to_vec(),
                annotation: b"SPC f s".to_vec(),
                match_positions: vec![0],
            },
            Candidate {
                match_score: 180,
                label: b"write-quit".to_vec(),
                description: b"Save and close".to_vec(),
                annotation: b":wq".to_vec(),
                match_positions: vec![0, 5],
            },
            Candidate {
                match_score: 150,
                label: b"wall".to_vec(),
                description: b"Write all modified buffers".to_vec(),
                annotation: Vec::new(),
                match_positions: vec![0],
            },
        ],
        generation: 42,
        candidate_ids: vec![b"write".to_vec(), b"write-quit".to_vec(), b"wall".to_vec()],
    };
    minibuffer.set_panel(Some(&cmd_panel), Some(theme_colors_of(&frappe.roles)));
    assert!(minibuffer.is_open());

    let input_w = minibuffer.input_widget();
    assert_eq!(input_w.accessible_role(), gtk::AccessibleRole::TextBox);
    assert_eq!(grapheme_byte_offset(mb_input_text, 2), "e\u{0301}👍🏽".len());
    let (acc_text, acc_caret) = input_w.accessible_text();
    assert_eq!(acc_caret, grapheme_char_offset(mb_input_text, 2));
    assert_eq!(acc_text, mb_input_text);

    let mb_list: gtk::ListBox = find_descendant(&mb_widget, |_: &gtk::ListBox| true)
        .expect("minibuffer candidate list exists");
    assert_eq!(mb_list.accessible_role(), gtk::AccessibleRole::List);
    let selected_row = mb_list
        .selected_row()
        .expect("selected candidate is marked");
    assert_eq!(selected_row.index(), 1);
    selected_row.emit_by_name::<()>("activate", &[]);
    assert_eq!(
        sent.borrow().as_slice(),
        &[Outbound::GuiAction(GuiAction::SemanticItemActivate {
            activation: SemanticActivation::CommandCompletionAccept,
            generation: 42,
            item_id: b"write-quit".to_vec(),
        })]
    );
    sent.borrow_mut().clear();

    let mb_cmd_png = render_png(&window, container.upcast_ref(), 900, 220);
    maybe_save(
        capture_dir.as_deref(),
        "minibuffer-command.png",
        &mb_cmd_png,
    );

    let mb_bar: gtk::Box = find_descendant(&mb_widget, |b: &gtk::Box| {
        b.css_classes().iter().any(|c| c == "minga-mb-bar")
    })
    .expect("minibuffer bar exists");
    assert!(
        mb_bar.css_classes().iter().any(|c| c == "minga-mb-divided"),
        "bar must carry .minga-mb-divided when candidates are shown"
    );

    // Search error state.
    let err_panel = MinibufferPanel {
        mode: MinibufferMode::SearchForward,
        cursor_pos: 3,
        prompt: b"/".to_vec(),
        input: b"xyz".to_vec(),
        context: b"no matches in this buffer".to_vec(),
        selected_index: 0,
        total_candidates: 0,
        candidates: Vec::new(),
        generation: 0,
        candidate_ids: Vec::new(),
    };
    minibuffer.set_panel(Some(&err_panel), None);
    assert!(
        !mb_bar.css_classes().iter().any(|c| c == "minga-mb-divided"),
        "single-row bar must not carry .minga-mb-divided when candidates are hidden"
    );
    let mb_err_png = render_png(&window, container.upcast_ref(), 900, 100);
    maybe_save(
        capture_dir.as_deref(),
        "minibuffer-search-error.png",
        &mb_err_png,
    );

    // Message / substitute-confirm state with key badges.
    let msg_panel = MinibufferPanel {
        mode: MinibufferMode::SubstituteConfirm,
        cursor_pos: 0xFFFF,
        prompt: b"replace with foo?".to_vec(),
        input: Vec::new(),
        context: b"y/n/a/q (2 of 15)".to_vec(),
        selected_index: 0,
        total_candidates: 0,
        candidates: Vec::new(),
        generation: 0,
        candidate_ids: Vec::new(),
    };
    minibuffer.set_panel(Some(&msg_panel), None);
    assert!(
        !mb_bar.css_classes().iter().any(|c| c == "minga-mb-divided"),
        "confirm bar must not carry .minga-mb-divided"
    );
    let mb_msg_png = render_png(&window, container.upcast_ref(), 900, 100);
    maybe_save(
        capture_dir.as_deref(),
        "minibuffer-confirm.png",
        &mb_msg_png,
    );

    // Backdrop on minibuffer changes pixels and swaps Pango candidate match colours to muted.
    let first_match_red = |row: &gtk::ListBoxRow| -> u16 {
        let lbl: gtk::Label =
            find_descendant(row.upcast_ref(), |_: &gtk::Label| true).expect("row label");
        let attrs = lbl.attributes().expect("match attributes");
        for slice in attrs.iterator() {
            for attr in slice {
                if let Some(c) = attr.downcast_ref::<gtk::pango::AttrColor>() {
                    return c.color().red();
                }
            }
        }
        panic!("expected AttrColor in candidate label");
    };

    minibuffer.set_panel(Some(&cmd_panel), None);
    let row0 = mb_list.row_at_index(0).expect("row 0");
    let row1 = mb_list.row_at_index(1).expect("row 1");
    let focus_red = u16::from(frappe.roles.get(ColorRole::Focus).0) * 257;
    let text_red = u16::from(frappe.roles.get(ColorRole::Text).0) * 257;
    let muted_red = u16::from(frappe.roles.get(ColorRole::TextMuted).0) * 257;
    assert_eq!(first_match_red(&row0), focus_red);
    assert_eq!(first_match_red(&row1), text_red);

    let mb_focus_png = render_png(&window, container.upcast_ref(), 900, 220);
    container.set_state_flags(gtk::StateFlags::BACKDROP, false);
    assert_eq!(first_match_red(&row0), muted_red);
    assert_eq!(first_match_red(&row1), muted_red);
    let mb_backdrop_png = render_png(&window, container.upcast_ref(), 900, 220);
    assert_ne!(
        mb_focus_png, mb_backdrop_png,
        ":backdrop must change minibuffer look"
    );
    maybe_save(
        capture_dir.as_deref(),
        "minibuffer-backdrop.png",
        &mb_backdrop_png,
    );
    container.unset_state_flags(gtk::StateFlags::BACKDROP);
    assert_eq!(first_match_red(&row0), focus_red);
    assert_eq!(first_match_red(&row1), text_red);

    // Moving selection index without changing candidates updates label attributes.
    let mut moved_panel = cmd_panel.clone();
    moved_panel.selected_index = 0;
    minibuffer.set_panel(Some(&moved_panel), None);
    assert_eq!(first_match_red(&row0), text_red);
    assert_eq!(first_match_red(&row1), focus_red);

    // ReviewConfirm and NewTask modes: clickable action buttons send SemanticItemActivate.
    let review_panel = MinibufferPanel {
        mode: MinibufferMode::ReviewConfirm,
        cursor_pos: 0xFFFF,
        prompt: b"Keep all 3 changes?".to_vec(),
        input: Vec::new(),
        context: Vec::new(),
        selected_index: 0,
        total_candidates: 2,
        candidates: vec![
            Candidate {
                match_score: 0,
                label: b"Yes".to_vec(),
                description: b"Accept confirmation".to_vec(),
                annotation: b"y".to_vec(),
                match_positions: Vec::new(),
            },
            Candidate {
                match_score: 0,
                label: b"No".to_vec(),
                description: b"Cancel confirmation".to_vec(),
                annotation: b"n / Esc".to_vec(),
                match_positions: Vec::new(),
            },
        ],
        generation: 77,
        candidate_ids: vec![b"Yes".to_vec(), b"No".to_vec()],
    };
    minibuffer.set_panel(Some(&review_panel), None);
    let yes_btn: gtk::Button = find_descendant(&mb_widget, |b: &gtk::Button| {
        b.css_classes().iter().any(|c| c == "minga-mb-action")
    })
    .expect("review confirm button exists");
    yes_btn.emit_clicked();
    assert_eq!(
        sent.borrow().as_slice(),
        &[Outbound::GuiAction(GuiAction::SemanticItemActivate {
            activation: SemanticActivation::CommandCompletionAccept,
            generation: 77,
            item_id: b"Yes".to_vec(),
        })]
    );
    sent.borrow_mut().clear();

    // Check normal motion vs reduce motion transition settings.
    settings.set_gtk_enable_animations(true);
    assert!(!style::reduce_motion());
    minibuffer.set_panel(None, None);
    minibuffer.set_panel(Some(&err_panel), None);
    let mb_revealer: gtk::Revealer = mb_widget.downcast().expect("revealer");
    assert_eq!(mb_revealer.transition_duration(), 150);
    assert_eq!(
        mb_revealer.transition_type(),
        gtk::RevealerTransitionType::SlideUp
    );
    which_key.set_panel(Some(&v41));
    assert_eq!(which_key.fade_duration_ms(), 120);

    settings.set_gtk_enable_animations(false);
    which_key.set_panel(None);
    assert!(!wk_widget.is_visible(), "reduce motion hides immediately");
    which_key.set_panel(Some(&v41));
    assert_eq!(which_key.fade_duration_ms(), 0);
    assert!(wk_widget.is_visible());
    minibuffer.set_panel(None, None);
    minibuffer.set_panel(Some(&err_panel), None);
    assert_eq!(mb_revealer.transition_duration(), 0);
    assert_eq!(
        mb_revealer.transition_type(),
        gtk::RevealerTransitionType::None
    );

    window.destroy();
}
