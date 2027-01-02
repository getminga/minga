//! Renders and exercises `Modeline` (`SurfaceKind::Modeline`) inside a real GTK4 window
//! on a private Xvfb server with Cairo.
//!
//! Covers mode pill colours resolved from `gui_theme` slots + `gui_status_bar` across every
//! bundled theme (`astrodark`, `catppuccin_frappe`, `catppuccin_latte`) and a custom distinct
//! palette in every mode (`normal`, `insert`, `visual`, `command`, `operator_pending`, `search`,
//! `replace`, and unknown), segment foreground colours from the BEAM and `SpineState` roles,
//! `:backdrop` focus-lost dimming, and compact / `More ›` narrow layout.

#[path = "support/xserver.rs"]
mod xserver;

use std::cell::Cell;
use std::process::Command as ProcessCommand;
use std::rc::Rc;
use std::time::{Duration, Instant};

use gtk::prelude::*;
use gtk::{gdk, glib, graphene, pango};
use gtk4 as gtk;
use minga_gtk::editor::theme::rgb24;
use minga_gtk::shell::chrome::Chrome;
use minga_gtk::shell::intents::IntentSink;
use minga_gtk::style::{Rgb, RoleColors, Stylesheet, bundled_themes};
use minga_gtk::surface::modeline::{Modeline, slot};
use minga_gtk::surface::{Presented, Surface};
use minga_model::design_tokens::ColorRole;
use minga_model::{Frame, FrameEnd, Model, Status};
use minga_reference::bugs::text_window;
use minga_reference::build::theme_slots;
use minga_reference::frame::Frame as ReferenceFrame;
use minga_reference::generate::full_window;
use minga_reference::state::StoreMode;
use minga_wire::Command;
use minga_wire::generated::messages::GuiStatusBarIdentity;
use minga_wire::hand::gui_status_bar::{
    GuiStatusBar, MODELINE_FORMAT_4, Modeline as WireModeline, ModelineSegment as WireSegment,
};
use minga_wire::hand::gui_theme::{GuiTheme, ThemeSlot};

const CHILD: &str = "MINGA_MODELINE_CHILD";
const WIDTH: i32 = 900;
const HEIGHT: i32 = 32;

struct ThemeSpec {
    id: &'static str,
    roles: RoleColors,
    bar: (u32, u32),
    info: (u32, u32),
    normal: (u32, u32),
    insert: (u32, u32),
    visual: (u32, u32),
}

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
        "modeline test failed:\n{}",
        String::from_utf8_lossy(&output.stderr)
    );
    println!("test modeline ... ok");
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
    let paints = Rc::new(Cell::new(0u32));
    let counter = Rc::clone(&paints);
    let handler = clock.connect_after_paint(move |_| counter.set(counter.get() + 1));
    clock.request_phase(gdk::FrameClockPhase::PAINT);
    while paints.get() < 3 {
        assert!(Instant::now() < deadline, "timed out waiting for paint");
        context.iteration(true);
        clock.request_phase(gdk::FrameClockPhase::PAINT);
    }
    clock.disconnect(handler);
    while context.iteration(false) {}
}

fn render_texture(
    window: &gtk::Window,
    content: &gtk::Widget,
    width: i32,
    height: i32,
) -> gdk::Texture {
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
                return renderer.render_texture(node, Some(&bounds));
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

fn download_pixels(texture: &gdk::Texture) -> (Vec<u8>, usize) {
    let stride = texture.width() as usize * 4;
    let mut data = vec![0u8; stride * texture.height() as usize];
    texture.download(&mut data, stride);
    (data, stride)
}

fn pixel_at(data: &[u8], stride: usize, x: i32, y: i32) -> (Rgb, u8) {
    let at = y as usize * stride + x as usize * 4;
    // GdkTexture downloads as premultiplied BGRA on little-endian.
    (Rgb(data[at + 2], data[at + 1], data[at]), data[at + 3])
}

fn rect_contains_rgb(
    data: &[u8],
    stride: usize,
    x0: i32,
    y0: i32,
    w: i32,
    h: i32,
    target: Rgb,
) -> bool {
    for y in y0..(y0 + h) {
        for x in x0..(x0 + w) {
            let (rgb, a) = pixel_at(data, stride, x, y);
            if a == 255 && rgb == target {
                return true;
            }
        }
    }
    false
}

fn find_widget(root: &gtk::Widget, pred: &dyn Fn(&gtk::Widget) -> bool) -> Option<gtk::Widget> {
    if pred(root) {
        return Some(root.clone());
    }
    let mut child = root.first_child();
    while let Some(c) = child {
        if let Some(found) = find_widget(&c, pred) {
            return Some(found);
        }
        child = c.next_sibling();
    }
    None
}

fn collect_widgets(
    root: &gtk::Widget,
    pred: &dyn Fn(&gtk::Widget) -> bool,
    out: &mut Vec<gtk::Widget>,
) {
    if pred(root) {
        out.push(root.clone());
    }
    let mut child = root.first_child();
    while let Some(c) = child {
        collect_widgets(&c, pred, out);
        child = c.next_sibling();
    }
}

fn label_fg_color(label: &gtk::Label) -> Option<Rgb> {
    let attrs = label.attributes()?;
    for slice in attrs.iterator() {
        for attr in slice {
            if let Some(color) = attr.downcast_ref::<pango::AttrColor>()
                && attr.type_() == pango::AttrType::Foreground
            {
                let c = color.color();
                return Some(Rgb(
                    (c.red() / 257) as u8,
                    (c.green() / 257) as u8,
                    (c.blue() / 257) as u8,
                ));
            }
        }
    }
    None
}

fn build_gui_theme(spec: &ThemeSpec) -> GuiTheme {
    let mut slots = theme_slots(1);
    let mut set_slot = |slot_id: u8, rgb: Rgb| {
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
    };

    for role in ColorRole::ALL {
        set_slot(role.slot(), spec.roles.get(role));
    }
    set_slot(slot::MODELINE_BAR_BG, rgb24(spec.bar.0));
    set_slot(slot::MODELINE_BAR_FG, rgb24(spec.bar.1));
    set_slot(slot::MODELINE_INFO_BG, rgb24(spec.info.0));
    set_slot(slot::MODELINE_INFO_FG, rgb24(spec.info.1));
    set_slot(slot::MODE_NORMAL_BG, rgb24(spec.normal.0));
    set_slot(slot::MODE_NORMAL_FG, rgb24(spec.normal.1));
    set_slot(slot::MODE_INSERT_BG, rgb24(spec.insert.0));
    set_slot(slot::MODE_INSERT_FG, rgb24(spec.insert.1));
    set_slot(slot::MODE_VISUAL_BG, rgb24(spec.visual.0));
    set_slot(slot::MODE_VISUAL_FG, rgb24(spec.visual.1));

    GuiTheme { slots }
}

fn present_frame(
    model: &mut Model,
    chrome: &mut Chrome,
    frame_seq: u32,
    theme: GuiTheme,
    bar: GuiStatusBar,
    surface: &Modeline,
) {
    let frame = ReferenceFrame::committed(
        1,
        frame_seq,
        0,
        vec![
            Command::GuiTheme(theme),
            full_window(&text_window(1, 1, StoreMode::Resident, &["hello"])),
            Command::GuiStatusBar(bar),
        ],
    );
    let minga_reference::FrameEnd::Commit(commit) = frame.end() else {
        panic!("expected committed frame");
    };
    let (status, staged) = model.apply_staged(
        &Frame {
            begin: frame.begin(),
            commands: frame.commands(),
            end: FrameEnd::Commit(commit),
        },
        |next, f| chrome.stage(next, f),
    );
    assert!(matches!(status, Some(Status::Applied(_))), "{status:?}");
    *chrome = staged.expect("staged chrome").chrome;
    surface.present(Presented {
        committed: model.committed(),
        chrome,
    });
}

fn bundled_theme_specs() -> Vec<ThemeSpec> {
    let themes = bundled_themes().expect("bundled themes load");
    let find_roles = |id: &str| {
        themes
            .iter()
            .find(|t| t.id == id)
            .unwrap_or_else(|| panic!("missing bundled theme {id}"))
            .roles
            .clone()
    };

    let custom_roles = RoleColors::from_fn(|role| match role {
        ColorRole::Surface => Rgb(0x18, 0x1A, 0x20),
        ColorRole::SurfaceBar => Rgb(0x10, 0x11, 0x12),
        ColorRole::Text => Rgb(0xE0, 0xE1, 0xE2),
        ColorRole::TextMuted => Rgb(0x70, 0x72, 0x78),
        ColorRole::Minga => Rgb(0xCA, 0x9E, 0xE6),
        ColorRole::Failure => Rgb(0xF8, 0x74, 0x7E),
        ColorRole::Warning => Rgb(0xE5, 0xC8, 0x90),
        _ => Rgb(0x88, 0x99, 0xAA),
    });

    vec![
        ThemeSpec {
            id: "astrodark",
            roles: find_roles("astrodark"),
            bar: (0x11_13_17, 0xAD_B0_BB),
            info: (0x3A_3E_47, 0xAD_B0_BB),
            normal: (0x50_A4_E9, 0x1A_1D_23),
            insert: (0x75_AD_47, 0x1A_1D_23),
            visual: (0x5E_B7_FF, 0x1A_1D_23),
        },
        ThemeSpec {
            id: "catppuccin_frappe",
            roles: find_roles("catppuccin_frappe"),
            bar: (0x29_2C_3C, 0xC6_D0_F5),
            info: (0x83_8B_A7, 0xC6_D0_F5),
            normal: (0x8C_AA_EE, 0x30_34_46),
            insert: (0xA6_D1_89, 0x30_34_46),
            visual: (0x8C_AA_EE, 0x30_34_46),
        },
        ThemeSpec {
            id: "catppuccin_latte",
            roles: find_roles("catppuccin_latte"),
            bar: (0xE6_E9_EF, 0x4C_4F_69),
            info: (0x8C_8F_A1, 0x4C_4F_69),
            normal: (0x16_50_C0, 0xEF_F1_F5),
            insert: (0x40_A0_2B, 0xEF_F1_F5),
            visual: (0x1E_66_F5, 0xEF_F1_F5),
        },
        ThemeSpec {
            id: "custom_distinct",
            roles: custom_roles,
            bar: (0x10_11_12, 0xE0_E1_E2),
            info: (0x22_33_44, 0xD1_E2_F3),
            normal: (0x33_66_99, 0xFA_FB_FC),
            insert: (0x22_88_55, 0xF1_F2_F3),
            visual: (0x99_44_AA, 0xE8_E9_EA),
        },
    ]
}

fn expected_mode_pair(spec: &ThemeSpec, mode: u8) -> (Rgb, Rgb) {
    match mode {
        0 => (rgb24(spec.normal.0), rgb24(spec.normal.1)),
        1 => (rgb24(spec.insert.0), rgb24(spec.insert.1)),
        2 => (rgb24(spec.visual.0), rgb24(spec.visual.1)),
        _ => (rgb24(spec.info.0), rgb24(spec.info.1)),
    }
}

fn child() {
    gtk::init().expect("GTK initializes on Xvfb");
    if let Some(settings) = gtk::Settings::default() {
        settings.set_gtk_enable_animations(false);
    }
    let display = gdk::Display::default().expect("default display");
    let specs = bundled_theme_specs();
    let sheet = Stylesheet::install(&display, &specs[0].roles);

    let sink = IntentSink::new(|_| true);
    let modeline = Modeline::new(sink);

    let container = gtk::Box::new(gtk::Orientation::Vertical, 0);
    container.add_css_class("minga-content");
    container.append(&modeline.widget());

    let window = gtk::Window::new();
    window.set_decorated(false);
    window.set_default_size(WIDTH, HEIGHT);
    container.set_size_request(WIDTH, HEIGHT);
    window.set_child(Some(&container));
    window.present();
    settle(&window);

    let mut model = Model::new();
    let mut chrome = Chrome::default();
    let mut seq = 1u32;

    let modes: [(u8, &str); 8] = [
        (0, "NORMAL"),
        (1, "INSERT"),
        (2, "VISUAL"),
        (3, "COMMAND"),
        (4, "O-PENDING"),
        (5, "SEARCH"),
        (6, "REPLACE"),
        (99, "CUSTOM"),
    ];

    for spec in &specs {
        sheet.set_roles(&spec.roles);
        let gui_theme = build_gui_theme(spec);

        for (mode_byte, mode_text) in modes {
            // Deliberately pass bogus segment fg/bg on the mode segment to prove
            // mode pill colours come from gui_theme + identity.mode, matching macOS.
            let bar = GuiStatusBar {
                identity: Some(GuiStatusBarIdentity {
                    content_kind: 0,
                    mode: mode_byte,
                    flags: 0,
                }),
                modeline: Some(WireModeline {
                    format: MODELINE_FORMAT_4,
                    left_segments: vec![
                        WireSegment {
                            name: b"mode".to_vec(),
                            fg: 0x01_02_03,
                            bg: 0xFE_FD_FC,
                            attrs: 0x01,
                            text: mode_text.as_bytes().to_vec(),
                            target: b"which_key_open".to_vec(),
                            ..WireSegment::default()
                        },
                        WireSegment {
                            name: b"filename".to_vec(),
                            fg: spec.bar.1,
                            bg: spec.bar.0,
                            text: b"editor.ex".to_vec(),
                            icon: b"file".to_vec(),
                            detail: b"lib/minga_editor".to_vec(),
                            ..WireSegment::default()
                        },
                    ],
                    right_segments: vec![WireSegment {
                        name: b"position".to_vec(),
                        fg: spec.bar.1,
                        bg: spec.bar.0,
                        text: b"Ln 1, Col 1".to_vec(),
                        ..WireSegment::default()
                    }],
                }),
                ..GuiStatusBar::default()
            };

            present_frame(
                &mut model,
                &mut chrome,
                seq,
                gui_theme.clone(),
                bar,
                &modeline,
            );
            seq += 1;

            let texture = render_texture(&window, container.upcast_ref(), WIDTH, HEIGHT);
            let (pixels, stride) = download_pixels(&texture);

            let pill_widget =
                find_widget(&modeline.widget(), &|w| w.has_css_class("minga-mode-pill"))
                    .expect("mode pill widget present");
            let pill_bounds = pill_widget
                .compute_bounds(&container)
                .expect("mode pill bounds");
            let px = pill_bounds.x().round() as i32;
            let py = pill_bounds.y().round() as i32;
            let pw = pill_bounds.width().round() as i32;
            let ph = pill_bounds.height().round() as i32;
            assert!(
                (12..120).contains(&pw) && ph > 8 && ph <= HEIGHT,
                "mode pill must hug its label without expanding: {pw}x{ph}"
            );

            let (expected_bg, expected_fg) = expected_mode_pair(spec, mode_byte);
            // Sample inside the 6 px horizontal padding strip, clear of the 4 px corner radius.
            let (seen_left_bg, alpha_l) = pixel_at(&pixels, stride, px + 3, py + ph / 2);
            let (seen_right_bg, alpha_r) = pixel_at(&pixels, stride, px + pw - 4, py + ph / 2);
            assert_eq!(alpha_l, 255, "{} mode {mode_byte} left alpha", spec.id);
            assert_eq!(alpha_r, 255, "{} mode {mode_byte} right alpha", spec.id);
            assert_eq!(
                seen_left_bg, expected_bg,
                "{} mode {mode_byte} ({mode_text}) bg mismatch on left padding",
                spec.id
            );
            assert_eq!(
                seen_right_bg, expected_bg,
                "{} mode {mode_byte} ({mode_text}) bg mismatch on right padding",
                spec.id
            );

            let pill_label =
                find_widget(&pill_widget, &|w| w.downcast_ref::<gtk::Label>().is_some())
                    .and_then(|w| w.downcast::<gtk::Label>().ok())
                    .expect("mode pill label present");
            assert_eq!(
                label_fg_color(&pill_label),
                Some(expected_fg),
                "{} mode {mode_byte} ({mode_text}) label fg attribute mismatch",
                spec.id
            );
        }

        // Solid-block mode pill check: verify Cairo also paints the exact fg RGB pixels inside the pill.
        for (mode_byte, _) in [
            (0u8, "NORMAL"),
            (1, "INSERT"),
            (2, "VISUAL"),
            (6, "REPLACE"),
        ] {
            let bar = GuiStatusBar {
                identity: Some(GuiStatusBarIdentity {
                    content_kind: 0,
                    mode: mode_byte,
                    flags: 0,
                }),
                modeline: Some(WireModeline {
                    format: MODELINE_FORMAT_4,
                    left_segments: vec![WireSegment {
                        name: b"mode".to_vec(),
                        text: "\u{2588}\u{2588}\u{2588}\u{2588}".as_bytes().to_vec(),
                        ..WireSegment::default()
                    }],
                    right_segments: Vec::new(),
                }),
                ..GuiStatusBar::default()
            };
            present_frame(
                &mut model,
                &mut chrome,
                seq,
                gui_theme.clone(),
                bar,
                &modeline,
            );
            seq += 1;

            let texture = render_texture(&window, container.upcast_ref(), WIDTH, HEIGHT);
            let (pixels, stride) = download_pixels(&texture);
            let pill_widget =
                find_widget(&modeline.widget(), &|w| w.has_css_class("minga-mode-pill"))
                    .expect("mode pill widget present");
            let bounds = pill_widget.compute_bounds(&container).expect("bounds");
            let (_, expected_fg) = expected_mode_pair(spec, mode_byte);
            assert!(
                rect_contains_rgb(
                    &pixels,
                    stride,
                    bounds.x().round() as i32,
                    bounds.y().round() as i32,
                    bounds.width().round() as i32,
                    bounds.height().round() as i32,
                    expected_fg,
                ),
                "{} mode {mode_byte} pill did not render expected fg pixel {expected_fg:?}",
                spec.id
            );
        }
    }

    // Custom segment fg test + InheritSegment icon fg + SpineState role fg.
    let frappe = &specs[1];
    sheet.set_roles(&frappe.roles);
    let gui_theme = build_gui_theme(frappe);
    let custom_fg = 0x12_AB_CD;
    let edit_fg = 0xDE_42_99;
    let bar = GuiStatusBar {
        identity: Some(GuiStatusBarIdentity {
            content_kind: 0,
            mode: 0,
            flags: 0,
        }),
        modeline: Some(WireModeline {
            format: MODELINE_FORMAT_4,
            left_segments: vec![
                WireSegment {
                    name: b"mode".to_vec(),
                    text: b"NORMAL".to_vec(),
                    ..WireSegment::default()
                },
                WireSegment {
                    name: b"custom_badge".to_vec(),
                    fg: custom_fg,
                    text: "\u{2588}\u{2588}\u{2588}\u{2588}".as_bytes().to_vec(),
                    ..WireSegment::default()
                },
                WireSegment {
                    name: b"change".to_vec(),
                    fg: edit_fg,
                    text: b"edit".to_vec(),
                    icon: b"minga_edit".to_vec(),
                    ..WireSegment::default()
                },
                WireSegment {
                    name: b"minga".to_vec(),
                    fg: 0x01_02_03,
                    state: 1, // SpineState::Working -> ColorRole::Minga
                    text: b"Minga working".to_vec(),
                    compact: b"2/3".to_vec(),
                    flags: 0x01,
                    drop: 5,
                    ..WireSegment::default()
                },
            ],
            right_segments: Vec::new(),
        }),
        ..GuiStatusBar::default()
    };
    present_frame(
        &mut model,
        &mut chrome,
        seq,
        gui_theme.clone(),
        bar,
        &modeline,
    );
    seq += 1;

    let focused_tex = render_texture(&window, container.upcast_ref(), WIDTH, HEIGHT);
    let (focused_pixels, focused_stride) = download_pixels(&focused_tex);

    let mut labels = Vec::new();
    collect_widgets(
        &modeline.widget(),
        &|w| w.downcast_ref::<gtk::Label>().is_some(),
        &mut labels,
    );
    let custom_label = labels
        .iter()
        .filter_map(|w| w.downcast_ref::<gtk::Label>())
        .find(|l| l.text() == "\u{2588}\u{2588}\u{2588}\u{2588}")
        .expect("custom badge label");
    assert_eq!(label_fg_color(custom_label), Some(rgb24(custom_fg)));
    let custom_bounds = custom_label.compute_bounds(&container).expect("bounds");
    assert!(
        rect_contains_rgb(
            &focused_pixels,
            focused_stride,
            custom_bounds.x().round() as i32,
            custom_bounds.y().round() as i32,
            custom_bounds.width().round() as i32,
            custom_bounds.height().round() as i32,
            rgb24(custom_fg),
        ),
        "custom segment rendered pixels must match BEAM fg"
    );

    // Built-in icon segment ("change") keeps its label neutral while the icon carries BEAM fg.
    let edit_label = labels
        .iter()
        .filter_map(|w| w.downcast_ref::<gtk::Label>())
        .find(|l| l.text() == "edit")
        .expect("edit label");
    assert!(edit_label.has_css_class("minga-modeline-fg"));
    assert_eq!(label_fg_color(edit_label), None);
    let edit_icon = edit_label.prev_sibling().expect("edit icon");
    let edit_icon_bounds = edit_icon
        .compute_bounds(&container)
        .expect("edit icon bounds");
    let (ex0, ey0) = (
        edit_icon_bounds.x().round() as i32,
        edit_icon_bounds.y().round() as i32,
    );
    let (ew, eh) = (
        edit_icon_bounds.width().round() as i32,
        edit_icon_bounds.height().round() as i32,
    );
    let edit_rgb = rgb24(edit_fg);
    let bar_rgb = rgb24(frappe.bar.0);
    let icon_tinted = (ey0..(ey0 + eh)).any(|y| {
        (ex0..(ex0 + ew)).any(|x| {
            let (px, a) = pixel_at(&focused_pixels, focused_stride, x, y);
            let dist_sq = |c: Rgb| {
                let dr = i32::from(px.0) - i32::from(c.0);
                let dg = i32::from(px.1) - i32::from(c.1);
                let db = i32::from(px.2) - i32::from(c.2);
                dr * dr + dg * dg + db * db
            };
            a == 255 && px != bar_rgb && dist_sq(edit_rgb) < dist_sq(bar_rgb)
        })
    });
    assert!(
        icon_tinted,
        "edit icon rendered pixels must carry BEAM fg while label stays neutral"
    );

    // State segment ("Minga working") keeps its label neutral while its state mark carries the role class.
    let minga_label = labels
        .iter()
        .filter_map(|w| w.downcast_ref::<gtk::Label>())
        .find(|l| l.text() == "Minga working")
        .expect("minga state label");
    assert!(minga_label.has_css_class("minga-modeline-fg"));
    assert_eq!(label_fg_color(minga_label), None);
    let minga_mark = minga_label.prev_sibling().expect("minga state mark");
    assert!(minga_mark.has_css_class("minga-role-minga"));

    // Focus-lost (:backdrop) preserves dimming on the mode pill and segments.
    container.set_state_flags(gtk::StateFlags::BACKDROP, false);
    let backdrop_tex = render_texture(&window, container.upcast_ref(), WIDTH, HEIGHT);
    assert_ne!(
        focused_tex.save_to_png_bytes().as_ref(),
        backdrop_tex.save_to_png_bytes().as_ref(),
        "backdrop focus-lost must dim the modeline"
    );
    let (backdrop_pixels, backdrop_stride) = download_pixels(&backdrop_tex);
    let pill_widget = find_widget(&modeline.widget(), &|w| w.has_css_class("minga-mode-pill"))
        .expect("mode pill widget present");
    let pill_bounds = pill_widget.compute_bounds(&container).expect("bounds");
    let (backdrop_pill_bg, _) = pixel_at(
        &backdrop_pixels,
        backdrop_stride,
        pill_bounds.x().round() as i32 + 3,
        pill_bounds.y().round() as i32 + pill_bounds.height().round() as i32 / 2,
    );
    assert_ne!(
        backdrop_pill_bg,
        rgb24(frappe.normal.0),
        "mode pill background must dim under :backdrop"
    );
    container.unset_state_flags(gtk::StateFlags::BACKDROP);

    // Compact form & narrow overflow (`More ›`) preserve design behaviour.
    let narrow_w = 240;
    window.set_default_size(narrow_w, HEIGHT);
    container.set_size_request(narrow_w, HEIGHT);
    let compact_bar = GuiStatusBar {
        identity: Some(GuiStatusBarIdentity {
            content_kind: 0,
            mode: 0,
            flags: 0,
        }),
        modeline: Some(WireModeline {
            format: MODELINE_FORMAT_4,
            left_segments: vec![
                WireSegment {
                    name: b"mode".to_vec(),
                    text: b"NORMAL".to_vec(),
                    ..WireSegment::default()
                },
                WireSegment {
                    name: b"filename".to_vec(),
                    fg: frappe.bar.1,
                    text: b"very_long_filename_in_narrow_window.ex".to_vec(),
                    compact: b"file.ex".to_vec(),
                    flags: 0x01,
                    drop: 0,
                    ..WireSegment::default()
                },
            ],
            right_segments: vec![WireSegment {
                name: b"position".to_vec(),
                fg: frappe.bar.1,
                text: b"Ln 1, Col 1".to_vec(),
                drop: 3,
                ..WireSegment::default()
            }],
        }),
        ..GuiStatusBar::default()
    };
    present_frame(
        &mut model,
        &mut chrome,
        seq,
        gui_theme.clone(),
        compact_bar.clone(),
        &modeline,
    );
    seq += 1;
    let _ = render_texture(&window, container.upcast_ref(), narrow_w, HEIGHT);

    let mut narrow_labels = Vec::new();
    collect_widgets(
        &modeline.widget(),
        &|w| w.downcast_ref::<gtk::Label>().is_some(),
        &mut narrow_labels,
    );
    let label_texts: Vec<String> = narrow_labels
        .iter()
        .filter_map(|w| w.downcast_ref::<gtk::Label>())
        .map(|l| l.text().to_string())
        .collect();
    assert!(
        label_texts.iter().any(|t| t == "file.ex"),
        "expected compact filename at {narrow_w}px, got {label_texts:?}"
    );

    let overflow_w = 130;
    window.set_default_size(overflow_w, HEIGHT);
    container.set_size_request(overflow_w, HEIGHT);
    present_frame(
        &mut model,
        &mut chrome,
        seq,
        gui_theme,
        compact_bar,
        &modeline,
    );
    let _ = render_texture(&window, container.upcast_ref(), overflow_w, HEIGHT);

    let mut overflow_labels = Vec::new();
    collect_widgets(
        &modeline.widget(),
        &|w| w.downcast_ref::<gtk::Label>().is_some(),
        &mut overflow_labels,
    );
    let overflow_texts: Vec<String> = overflow_labels
        .iter()
        .filter_map(|w| w.downcast_ref::<gtk::Label>())
        .map(|l| l.text().to_string())
        .collect();
    assert!(
        overflow_texts.iter().any(|t| t == "More \u{203a}"),
        "expected More control at {overflow_w}px overflow width, got {overflow_texts:?}"
    );

    window.close();
}
