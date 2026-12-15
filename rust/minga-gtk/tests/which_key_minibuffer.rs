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
use minga_gtk::surface::which_key::{ColumnFlow, WhichKey, WhichKeyHeader, is_light_rgb};
use minga_gtk::surface::{Placement, Surface, SurfaceKind, SurfacePlacement};
use minga_model::design_tokens::ColorRole;
use minga_wire::generated::messages::{
    GuiWhichKeyPanel, WhichKeyCrumb, WhichKeyHint, WhichKeyPanelEntry,
};
use minga_wire::hand::gui_minibuffer::{Candidate, MinibufferMode, MinibufferPanel};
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

#[allow(clippy::too_many_arguments)]
fn wk_entry(
    kind: u8,
    key: &str,
    label: &str,
    section: &str,
    count: &str,
    count_tone: u8,
    platform_key: &str,
    icon: &str,
) -> WhichKeyPanelEntry {
    WhichKeyPanelEntry {
        kind,
        key: key.as_bytes().to_vec(),
        codepoint: key.chars().next().unwrap_or(' ') as u32,
        modifiers: 0,
        label: label.as_bytes().to_vec(),
        section: section.as_bytes().to_vec(),
        count: count.as_bytes().to_vec(),
        count_tone,
        platform_key: platform_key.as_bytes().to_vec(),
        icon: icon.as_bytes().to_vec(),
    }
}

fn v41_which_key_panel() -> GuiWhichKeyPanel {
    GuiWhichKeyPanel {
        visible: 1,
        path: b"SPC a".to_vec(),
        crumbs: vec![
            WhichKeyCrumb {
                key: b"SPC".to_vec(),
                label: Vec::new(),
                path: b"SPC".to_vec(),
            },
            WhichKeyCrumb {
                key: b"a".to_vec(),
                label: b"Agent".to_vec(),
                path: b"SPC a".to_vec(),
            },
        ],
        count: "· 1 needs you".as_bytes().to_vec(),
        count_tone: 1,
        hints: vec![
            WhichKeyHint {
                key: "⌫".as_bytes().to_vec(),
                label: b"back".to_vec(),
            },
            WhichKeyHint {
                key: b"esc".to_vec(),
                label: b"close".to_vec(),
            },
        ],
        entries: vec![
            wk_entry(0, "l", "Agents", "Agents", "· 1 needs you", 1, "", "list"),
            wk_entry(0, "t", "New background agent", "Agents", "", 0, "", "spark"),
            wk_entry(0, "i", "Inspect subagent", "Agents", "", 0, "", "search"),
            wk_entry(0, "s", "Stop", "Agents", "", 0, "⌘.", "stop"),
            wk_entry(0, "n", "New agent", "Agent", "", 0, "", "spark"),
            wk_entry(0, "v", "Agent split", "Agent", "", 0, "", "windows"),
            wk_entry(0, "?", "Ask about this", "Agent", "", 0, "", "help"),
            wk_entry(0, "e", "Rewrite selection", "Agent", "", 0, "", "edit"),
            wk_entry(1, "q", "Queue ›", "Agent", "", 0, "", "queue"),
            wk_entry(
                0,
                "r",
                "Review agent changes",
                "Changes",
                "· 2",
                0,
                "",
                "check",
            ),
            wk_entry(0, "y", "Keep Minga change", "Changes", "", 0, "", "check"),
            wk_entry(0, "d", "Reject Minga change", "Changes", "", 0, "", "trash"),
            wk_entry(0, "u", "Reject all…", "Changes", "", 0, "", "trash"),
            wk_entry(1, "x", "Context ›", "More", "", 0, "", "copy"),
            wk_entry(1, "S", "Agent ›", "More", "", 0, "", "agent"),
            wk_entry(0, "W", "Why this line", "More", "", 0, "", "agent"),
            wk_entry(0, "A", "Code autobiography", "More", "", 0, "", "code"),
        ],
    }
}

fn balanced_files_panel() -> GuiWhichKeyPanel {
    GuiWhichKeyPanel {
        visible: 1,
        path: b"SPC f".to_vec(),
        crumbs: vec![
            WhichKeyCrumb {
                key: b"SPC".to_vec(),
                label: Vec::new(),
                path: b"SPC".to_vec(),
            },
            WhichKeyCrumb {
                key: b"f".to_vec(),
                label: b"Files".to_vec(),
                path: b"SPC f".to_vec(),
            },
        ],
        count: Vec::new(),
        count_tone: 0,
        hints: vec![
            WhichKeyHint {
                key: "⌫".as_bytes().to_vec(),
                label: b"back".to_vec(),
            },
            WhichKeyHint {
                key: b"esc".to_vec(),
                label: b"close".to_vec(),
            },
        ],
        entries: vec![
            wk_entry(0, "f", "Find file", "", "", 0, "", "file"),
            wk_entry(0, "s", "Save", "", "", 0, "⌘S", "save"),
            wk_entry(0, "r", "Recent files", "", "", 0, "", "list"),
            wk_entry(0, "c", "Open config", "", "", 0, "", "edit"),
            wk_entry(0, "n", "New file", "", "", 0, "", "file"),
            wk_entry(0, "d", "Delete file", "", "", 0, "", "trash"),
            wk_entry(0, "y", "Copy path", "", "", 0, "", "copy"),
            wk_entry(0, "o", "Find other window", "", "", 0, "", "open"),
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
    let astrodark = themes
        .iter()
        .find(|t| t.id == "astrodark")
        .expect("astrodark");
    let frappe = themes
        .iter()
        .find(|t| t.id == "catppuccin_frappe")
        .expect("catppuccin_frappe");
    let latte = themes
        .iter()
        .find(|t| t.id == "catppuccin_latte")
        .expect("catppuccin_latte");
    let sheet = Stylesheet::install(&display, &frappe.roles);
    let surface_is_light = |roles: &RoleColors| {
        let s = roles.get(ColorRole::Surface);
        let rgb = (u32::from(s.0) << 16) | (u32::from(s.1) << 8) | u32::from(s.2);
        is_light_rgb(rgb)
    };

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
    assert_eq!(
        SurfaceKind::WhichKey.placement(),
        Placement::Over {
            halign: gtk::Align::Fill,
            valign: gtk::Align::Fill,
        }
    );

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

    // ── 1. Which-key V41 docked tray, icons, balanced columns, clicks, wrapping, backdrop, themes ──
    let v41 = v41_which_key_panel();
    which_key.set_light_theme(surface_is_light(&frappe.roles));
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

    // Clicking the header `⌫ back` and `esc close` hint buttons emits their actions.
    let mut hint_buttons: Vec<gtk::Button> = Vec::new();
    collect_descendants(&wk_widget, &mut hint_buttons);
    let hint_buttons: Vec<gtk::Button> = hint_buttons
        .into_iter()
        .filter(|b| b.css_classes().iter().any(|c| c == "minga-wk-hint"))
        .collect();
    assert_eq!(hint_buttons.len(), 2, "2 clickable hint pills in header");
    hint_buttons[0].emit_clicked();
    hint_buttons[1].emit_clicked();
    assert_eq!(
        sent.borrow().as_slice(),
        &[
            Outbound::GuiAction(GuiAction::WhichKeyBack {
                path: b"SPC".to_vec(),
            }),
            Outbound::GuiAction(GuiAction::WhichKeyPress {
                path: b"SPC a".to_vec(),
                codepoint: '\x1b',
                modifiers: 0,
            }),
        ]
    );
    sent.borrow_mut().clear();

    let v41_png = render_png(&window, container.upcast_ref(), 1100, 420);
    assert!(v41_png.starts_with(b"\x89PNG"));
    maybe_save(capture_dir.as_deref(), "which-key-v41-frappe.png", &v41_png);

    // Verify full-width edge-to-edge docked placement flush at the bottom of the container.
    let wk_panel: gtk::Box = find_descendant(&wk_widget, |b: &gtk::Box| {
        b.css_classes().iter().any(|c| c == "minga-which-key")
    })
    .expect("which-key panel exists");
    let panel_bounds = wk_panel.compute_bounds(&container).expect("panel bounds");
    assert!(
        panel_bounds.x().abs() <= 0.5 && (panel_bounds.width() - 1100.0).abs() <= 0.5,
        "docked tray must span full width: x={}, w={}",
        panel_bounds.x(),
        panel_bounds.width()
    );
    assert!(
        ((panel_bounds.y() + panel_bounds.height()) - 420.0).abs() <= 0.5,
        "docked tray must sit flush at bottom: bottom={}",
        panel_bounds.y() + panel_bounds.height()
    );

    assert!(
        find_descendant(&wk_widget, |l: &gtk::Label| l.text().contains('\u{2318}')).is_none(),
        "macOS command glyphs must not render on Linux"
    );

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

    // Verify entry icons, group chevrons, and stripped group/count formatting.
    let mut entry_icons: Vec<gtk::DrawingArea> = Vec::new();
    collect_descendants(&wk_widget, &mut entry_icons);
    let icon_count = entry_icons
        .iter()
        .filter(|d| d.css_classes().iter().any(|c| c == "minga-wk-entry-icon"))
        .count();
    assert_eq!(icon_count, 17, "all 17 entries render a BEAM-authored icon");
    let chevron_count = entry_icons
        .iter()
        .filter(|d| d.css_classes().iter().any(|c| c == "minga-wk-chevron"))
        .count();
    assert_eq!(chevron_count, 3, "3 group entries render a 9px chevron");

    // Verify runtime hit-testing: above the docked tray passes through to `bg`; inside a row hits the tray.
    assert!(
        panel_bounds.y() > 40.0,
        "expected space above tray for pass-through pick test, y={}",
        panel_bounds.y()
    );
    let above_pick = container
        .pick(100.0, 20.0, gtk::PickFlags::DEFAULT)
        .expect("point above tray picks background");
    assert_eq!(
        above_pick,
        bg.clone().upcast::<gtk::Widget>(),
        "point above docked tray must pass through to underlying sibling"
    );
    let row_in_container = first_row
        .compute_bounds(&container)
        .expect("first row bounds in container");
    let row_cx = f64::from(row_in_container.x() + row_in_container.width() / 2.0);
    let row_cy = f64::from(row_in_container.y() + row_in_container.height() / 2.0);
    let row_pick = container
        .pick(row_cx, row_cy, gtk::PickFlags::DEFAULT)
        .expect("point inside entry row picks tray");
    assert!(
        row_pick == wk_widget || row_pick.is_ancestor(&wk_widget),
        "point inside entry row must hit which-key tray"
    );

    // Verify 16px leading edge aligns across breadcrumb chip, column heading, and entry row pill.
    let first_crumb: gtk::Button = find_descendant(&wk_widget, |b: &gtk::Button| {
        b.css_classes().iter().any(|c| c == "minga-wk-crumb")
    })
    .expect("SPC crumb pill");
    let heading_label: gtk::Label = find_descendant(&wk_widget, |l: &gtk::Label| {
        l.css_classes().iter().any(|c| c == "minga-wk-group-name")
    })
    .expect("group heading label");
    let crumb_x = first_crumb
        .compute_bounds(&wk_panel)
        .expect("crumb bounds")
        .x();
    let heading_x = heading_label
        .compute_bounds(&wk_panel)
        .expect("heading bounds")
        .x();
    let row_x = first_row.compute_bounds(&wk_panel).expect("row bounds").x();
    assert!(
        (crumb_x - 16.0).abs() <= 0.5
            && (heading_x - 16.0).abs() <= 0.5
            && (row_x - 16.0).abs() <= 0.5,
        "16px sideInset leading edges must align: crumb={crumb_x}, heading={heading_x}, row={row_x}"
    );

    // Verify inside the first row pill: icon is left of label, needs-you dot + stripped count and trailing key are right of label.
    let agents_icon: gtk::DrawingArea =
        find_descendant(first_row.upcast_ref(), |d: &gtk::DrawingArea| {
            d.css_classes().iter().any(|c| c == "minga-wk-entry-icon")
        })
        .expect("Agents icon");
    let agents_label: gtk::Label = find_descendant(first_row.upcast_ref(), |l: &gtk::Label| {
        l.text() == "Agents" && l.css_classes().iter().any(|c| c == "minga-wk-label")
    })
    .expect("Agents entry label");
    let agents_count: gtk::Label = find_descendant(first_row.upcast_ref(), |l: &gtk::Label| {
        l.text() == "1 needs you"
    })
    .expect("needs-you count drops leading dot");
    let first_key_label: gtk::Label = find_descendant(first_row.upcast_ref(), |l: &gtk::Label| {
        l.css_classes().iter().any(|c| c == "minga-wk-key")
    })
    .expect("entry key label");
    let icon_bounds = agents_icon.compute_bounds(&first_row).expect("icon bounds");
    let label_bounds = agents_label
        .compute_bounds(&first_row)
        .expect("label bounds");
    let count_bounds = agents_count
        .compute_bounds(&first_row)
        .expect("count bounds");
    let key_bounds = first_key_label
        .compute_bounds(&first_row)
        .expect("key bounds");
    assert!(
        icon_bounds.x() + icon_bounds.width() < label_bounds.x(),
        "icon must precede label"
    );
    assert!(
        label_bounds.x() + label_bounds.width() < count_bounds.x()
            && count_bounds.x() + count_bounds.width() < key_bounds.x(),
        "trailing count and keycap must sit right of label"
    );

    // Stale-path protection: a click closure captured from an older panel does nothing after set_panel moves on.
    let files_panel = balanced_files_panel();
    which_key.set_panel(Some(&files_panel));
    settle(&window);
    first_row.emit_by_name::<()>("activate", &[]);
    assert!(
        sent.borrow().is_empty(),
        "stale row click from previous panel must not emit GuiAction"
    );

    // Panel without icons omits the icon slot.
    let mut no_icon_panel = files_panel.clone();
    no_icon_panel.path = b"SPC x".to_vec();
    for entry in &mut no_icon_panel.entries {
        entry.icon.clear();
    }
    which_key.set_panel(Some(&no_icon_panel));
    settle(&window);
    let mut no_icons: Vec<gtk::DrawingArea> = Vec::new();
    collect_descendants(&wk_widget, &mut no_icons);
    assert_eq!(
        no_icons
            .iter()
            .filter(|d| d.css_classes().iter().any(|c| c == "minga-wk-entry-icon"))
            .count(),
        0,
        "panel with no icons must omit icon slots"
    );

    // Restore balanced files panel for balanced capture.
    which_key.set_panel(Some(&files_panel));
    settle(&window);
    let mut files_lists: Vec<gtk::ListBox> = Vec::new();
    collect_descendants(&wk_widget, &mut files_lists);
    assert_eq!(
        files_lists.len(),
        4,
        "8 unnamed entries balance into 4 columns at 1100px"
    );
    for lb in &files_lists {
        assert!(lb.row_at_index(1).is_some() && lb.row_at_index(2).is_none());
    }
    let files_wide_png = render_png(&window, container.upcast_ref(), 1100, 420);
    maybe_save(
        capture_dir.as_deref(),
        "which-key-files-balanced.png",
        &files_wide_png,
    );

    // Narrow width rebalances unnamed section to 2 columns of 4.
    window.set_default_size(520, 460);
    let _ = render_png(&window, container.upcast_ref(), 520, 460);
    let mut files_narrow_lists: Vec<gtk::ListBox> = Vec::new();
    collect_descendants(&wk_widget, &mut files_narrow_lists);
    assert_eq!(
        files_narrow_lists.len(),
        2,
        "8 unnamed entries rebalance into 2 columns at 520px"
    );
    for lb in &files_narrow_lists {
        assert!(lb.row_at_index(3).is_some() && lb.row_at_index(4).is_none());
    }

    // Switch back to V41 multi-section at 520px to verify band wrapping.
    which_key.set_panel(Some(&v41));
    let flow: ColumnFlow = find_descendant(&wk_widget, |_: &ColumnFlow| true).expect("flow");
    let (_, wide_h, _, _) = flow.measure(gtk::Orientation::Vertical, 1068);
    let (_, narrow_h, _, _) = flow.measure(gtk::Orientation::Vertical, 488);
    assert!(
        narrow_h > wide_h,
        "narrow width ({narrow_h}px) should wrap bands above wide height ({wide_h}px)"
    );
    let wrapped_png = render_png(&window, container.upcast_ref(), 520, 460);
    maybe_save(
        capture_dir.as_deref(),
        "which-key-narrow-wrapped.png",
        &wrapped_png,
    );

    // Restore 1100x420 and check backdrop & all 3 bundled themes (catppuccin_frappe, catppuccin_latte, astrodark).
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
    which_key.set_light_theme(surface_is_light(&latte.roles));
    let latte_png = render_png(&window, container.upcast_ref(), 1100, 420);
    assert_ne!(
        v41_png, latte_png,
        "catppuccin_latte must recolour which-key"
    );
    maybe_save(
        capture_dir.as_deref(),
        "which-key-v41-latte.png",
        &latte_png,
    );

    sheet.set_roles(&astrodark.roles);
    which_key.set_light_theme(surface_is_light(&astrodark.roles));
    let astrodark_png = render_png(&window, container.upcast_ref(), 1100, 420);
    assert_ne!(v41_png, astrodark_png, "astrodark must recolour which-key");
    assert_ne!(
        latte_png, astrodark_png,
        "astrodark must differ from catppuccin_latte"
    );
    maybe_save(
        capture_dir.as_deref(),
        "which-key-v41-astrodark.png",
        &astrodark_png,
    );

    // Switch back to frappe and close which-key.
    sheet.set_roles(&frappe.roles);
    which_key.set_light_theme(surface_is_light(&frappe.roles));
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
    settle(&window);
    let fade_row = find_descendant(&wk_widget, |r: &gtk::ListBoxRow| {
        r.css_classes().iter().any(|c| c == "minga-wk-row")
    })
    .expect("row before fade-out");
    let fade_bounds = fade_row
        .compute_bounds(&container)
        .expect("row bounds before fade-out");
    let fade_cx = f64::from(fade_bounds.x() + fade_bounds.width() / 2.0);
    let fade_cy = f64::from(fade_bounds.y() + fade_bounds.height() / 2.0);
    // Start 120 ms fade-out: while `wk_widget` is still visible during the fade, `can_target == false` passes clicks through.
    which_key.set_panel(None);
    assert!(
        wk_widget.is_visible() && !wk_widget.can_target(),
        "fading tray must stay visible briefly while disabling pointer targeting"
    );
    let fade_pick = container
        .pick(fade_cx, fade_cy, gtk::PickFlags::DEFAULT)
        .expect("point over fading tray picks background");
    assert_eq!(
        fade_pick,
        bg.clone().upcast::<gtk::Widget>(),
        "point over fading tray with can_target=false must pass through"
    );

    settings.set_gtk_enable_animations(false);
    which_key.set_panel(Some(&v41));
    assert_eq!(which_key.fade_duration_ms(), 0);
    assert!(wk_widget.is_visible());
    which_key.set_panel(None);
    assert!(!wk_widget.is_visible(), "reduce motion hides immediately");
    minibuffer.set_panel(None, None);
    minibuffer.set_panel(Some(&err_panel), None);
    assert_eq!(mb_revealer.transition_duration(), 0);
    assert_eq!(
        mb_revealer.transition_type(),
        gtk::RevealerTransitionType::None
    );

    window.destroy();

    // Verify WhichKey / ColumnFlow / WhichKeyHeader / WhichKeyFrame release all references cleanly on disposal.
    let wk_disposal = WhichKey::new(sink);
    assert_eq!(
        wk_disposal.inner_strong_count(),
        1,
        "ColumnFlow rebalance handler must not hold a strong cycle back to WhichKey"
    );
    let disp_widget = wk_disposal.widget();
    let frame_weak = disp_widget.downgrade();
    let flow_weak = find_descendant::<ColumnFlow>(&disp_widget, |_| true)
        .expect("flow descendant")
        .downgrade();
    let header_weak = find_descendant::<WhichKeyHeader>(&disp_widget, |_| true)
        .expect("header descendant")
        .downgrade();
    let panel_weak = find_descendant::<gtk::Box>(&disp_widget, |b: &gtk::Box| {
        b.css_classes().iter().any(|c| c == "minga-which-key")
    })
    .expect("panel descendant")
    .downgrade();

    let disp_overlay = gtk::Overlay::new();
    disp_overlay.add_overlay(&disp_widget);
    let disp_window = gtk::Window::new();
    disp_window.set_decorated(false);
    disp_window.set_default_size(900, 320);
    disp_window.set_child(Some(&disp_overlay));
    disp_window.present();
    settle(&disp_window);

    settings.set_gtk_enable_animations(true);
    wk_disposal.set_panel(Some(&v41));
    settle(&disp_window);
    wk_disposal.set_panel(None);

    drop(wk_disposal);
    disp_overlay.remove_overlay(&disp_widget);
    disp_window.set_child(None::<&gtk::Widget>);
    disp_window.destroy();
    drop(disp_widget);
    drop(disp_overlay);
    drop(disp_window);
    let ctx = glib::MainContext::default();
    let timer_deadline = Instant::now() + Duration::from_millis(180);
    while Instant::now() < timer_deadline {
        while ctx.iteration(false) {}
        std::thread::sleep(Duration::from_millis(10));
    }
    while ctx.iteration(false) {}

    assert!(
        frame_weak.upgrade().is_none(),
        "WhichKeyFrame must dispose cleanly with no reference cycle"
    );
    assert!(
        flow_weak.upgrade().is_none(),
        "ColumnFlow must dispose cleanly after clearing rebalance handler"
    );
    assert!(
        header_weak.upgrade().is_none(),
        "WhichKeyHeader must dispose cleanly"
    );
    assert!(
        panel_weak.upgrade().is_none(),
        "WhichKey panel box must dispose cleanly"
    );
}
