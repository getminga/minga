//! Renders and exercises GTK4 image attachments end-to-end inside a real GTK4 window on a private Xvfb server (#5300).
//!
//! Covers:
//! - Conversation file drops (`drop_files` on composer with live caret and on transcript with static caret), mixed drops, refused drops (releasing does nothing), and raw image data drops (`drop_image_data`, capped at 25 MB).
//! - Editor pane file drops outside the conversation (`drop_files` target `0`, AC 5) without outlining editor panes during conversation drags.
//! - `Effect::DropResult` refusal flash (both animated and steady under `gtk-enable-animations = false`) + accessibility announcement.
//! - Multi-chunk `asset_put` reassembly, off-main-thread decode (PNG, downscale cap `<= 320x240`, never upscaled, EXIF orientation 6 rotation, animated GIF frame 0, decode fallback to `image-x-generic-symbolic` without blocking sending), and `asset_release`.
//! - Composer image capsules: thumbnails in the 2-cell slot, hover lightening + `×` with zero width shift, `:paste` capsule preservation, mouse Open / Remove / Menu / Move intents, 160 ms fade-in (instant under Reduce Motion).
//! - Preview popover (`GtkPopover` + `GtkPicture`), `K` keyboard focus (`Return` opens, `x` removes, `Escape` dismisses), anchor clear of cursor line, dismissal on key / scroll / marker removal.
//! - Sent transcript and queued `MessageImages` inline capsules (`surface_action_payload` `surface_id = 195`) + `"(no longer available)"` fallback.
//! - Orca accessibility descriptions including decoded pixel dimensions.
//! - Visual PNG captures across AstroDark, Catppuccin Frappé, and Catppuccin Latte when `MINGA_CAPTURE_DIR` is set.

#[path = "support/xserver.rs"]
mod xserver;

use std::cell::{Cell, RefCell};
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::process::Command as ProcessCommand;
use std::rc::Rc;
use std::time::{Duration, Instant};

use gtk::prelude::*;
use gtk::{gdk, gdk_pixbuf, glib, graphene};
use gtk4 as gtk;
use minga_gtk::assets::{
    AssetCache, MAX_PREVIEW_HEIGHT, MAX_PREVIEW_WIDTH, MessageImageSurface, THUMBNAIL_PIXELS,
};
use minga_gtk::editor::source::{INLINE_OBJECT_IMAGE, INLINE_OBJECT_PASTE};
use minga_gtk::editor::text::CapsuleKind;
use minga_gtk::editor::{EditorTheme, HoveredCapsule, InlineObjectEvent, PointerArea, PointerCell};
use minga_gtk::shell::chrome::Chrome;
use minga_gtk::shell::intents::IntentSink;
use minga_gtk::style::{RoleColors, Stylesheet, bundled_themes};
use minga_gtk::surface::agent::drop::DropVerdict;
use minga_gtk::surface::agent::image_preview::preview_anchor;
use minga_gtk::surface::agent::{AgentSurface, SURFACE_ID_AGENT_CHAT_CONTENT};
use minga_gtk::surface::agent_composer::PROMPT_WINDOW_ID;
use minga_gtk::surface::editor::EditorSurface;
use minga_gtk::surface::{Presented, Surface, SurfaceKind};
use minga_model::design_tokens::ColorRole;
use minga_model::{Frame, FrameEnd, Model};
use minga_reference::bugs::text_window;
use minga_reference::build::theme_slots;
use minga_reference::frame::Frame as ReferenceFrame;
use minga_reference::generate::{content_hash, full_window};
use minga_reference::state::{Cursor, InlineObject, StoreMode};
use minga_wire::Command;
use minga_wire::generated::messages::{
    AgentQueueRow, AssetPut, AssetRelease, EmptyList, GuiAgentChatHeader, GuiAgentChatModelPill,
    GuiAgentChatPromptPresentation, GuiAgentQueue, GuiFocusOwner, GuiInlineObjectAssets,
    GuiInlineObjectPreview, GuiMessageImages, GuiSurfaceLayout, GuiWindowContentAccessibility,
    GuiWindowContentGeometry, InlineObjectAsset, MessageImage, MessageImageEntry, Rect,
    SurfacePlacement,
};
use minga_wire::hand::agent_conversation::{
    MessageBody, Transcript, TranscriptMessage, TranscriptUpdate,
};
use minga_wire::hand::gui_agent_chat::{AgentChatSection, ChatPrompt, GuiAgentChat};
use minga_wire::hand::gui_drop_result::{DropOutcome, GuiDropResult};
use minga_wire::hand::gui_text_presentation::GuiTextPresentation;
use minga_wire::hand::gui_theme::GuiTheme;
use minga_wire::outbound::{
    DropTarget, GuiAction, InlineObjectOperation, MAX_DROP_IMAGE_BYTES, Outbound, SINGLETON_OFFER,
    SURFACE_MESSAGE_IMAGES,
};

const CHILD: &str = "MINGA_AGENT_IMAGE_ATTACHMENTS_CHILD";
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
        "agent_image_attachments test failed:\n{}",
        String::from_utf8_lossy(&output.stderr)
    );
    println!("test agent_image_attachments ... ok");
}

fn settle(widget: &impl IsA<gtk::Widget>) {
    let context = glib::MainContext::default();
    let deadline = Instant::now() + Duration::from_secs(10);
    while !widget.is_mapped() {
        assert!(Instant::now() < deadline, "timed out waiting for map");
        context.iteration(true);
    }
    let clock = widget.frame_clock().expect("mapped widget has frame clock");
    let paints = Rc::new(Cell::new(0u32));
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

fn wait_until(desc: &str, mut cond: impl FnMut() -> bool) {
    let context = glib::MainContext::default();
    let deadline = Instant::now() + Duration::from_secs(8);
    let wake = glib::timeout_add_local(Duration::from_millis(20), || glib::ControlFlow::Continue);
    while !cond() {
        if Instant::now() >= deadline {
            wake.remove();
            panic!("timed out waiting for {desc}");
        }
        context.iteration(true);
    }
    wake.remove();
    while context.iteration(false) {}
}

fn render_png(
    window: &gtk::Window,
    content: &gtk::Widget,
    popover_overlay: Option<(&gtk::Popover, f32, f32)>,
    width: i32,
    height: i32,
) -> Vec<u8> {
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
            if let Some((pop, px, py)) = popover_overlay
                && pop.is_visible()
                && pop.width() > 0
                && pop.height() > 0
            {
                snapshot.save();
                snapshot.translate(&graphene::Point::new(px, py));
                gtk::WidgetPaintable::new(Some(pop)).snapshot(
                    &snapshot,
                    f64::from(pop.width()),
                    f64::from(pop.height()),
                );
                snapshot.restore();
            }
            if let Some(node) = snapshot.to_node() {
                let bounds = graphene::Rect::new(0.0, 0.0, width as f32, height as f32);
                let texture = renderer.render_texture(node, Some(&bounds));
                return texture.save_to_png_bytes().to_vec();
            }
        }
        assert!(Instant::now() < deadline, "timed out rendering PNG");
    }
}

fn maybe_save(capture_dir: Option<&Path>, name: &str, bytes: &[u8]) {
    if let Some(dir) = capture_dir {
        std::fs::create_dir_all(dir).expect("creates capture dir");
        std::fs::write(dir.join(name), bytes).expect("writes capture png");
    }
}

fn make_gradient_png(
    width: i32,
    height: i32,
    top_rgb: (u8, u8, u8),
    bot_rgb: (u8, u8, u8),
) -> Vec<u8> {
    let pixbuf = gdk_pixbuf::Pixbuf::new(gdk_pixbuf::Colorspace::Rgb, false, 8, width, height)
        .expect("alloc pixbuf");
    for y in 0..height {
        let t = y as f64 / (height.max(1) - 1).max(1) as f64;
        let r = ((1.0 - t) * f64::from(top_rgb.0) + t * f64::from(bot_rgb.0)) as u8;
        let g = ((1.0 - t) * f64::from(top_rgb.1) + t * f64::from(bot_rgb.1)) as u8;
        let b = ((1.0 - t) * f64::from(top_rgb.2) + t * f64::from(bot_rgb.2)) as u8;
        for x in 0..width {
            let accent = if (x > width / 8 && x < width * 7 / 8)
                && (y > height / 4 && y < height / 4 + height / 10)
            {
                (235, 240, 255)
            } else {
                (r, g, b)
            };
            pixbuf.put_pixel(x as u32, y as u32, accent.0, accent.1, accent.2, 255);
        }
    }
    pixbuf.save_to_bufferv("png", &[]).expect("encode test PNG")
}

/// Generates a minimal valid JPEG with EXIF Orientation=6 (rotate 90 CW) on a `64x32` bitmap.
/// When decoded with `apply_embedded_orientation()`, its dimensions become `32x64`.
fn make_exif_oriented_jpeg(width: i32, height: i32) -> Vec<u8> {
    let pixbuf = gdk_pixbuf::Pixbuf::new(gdk_pixbuf::Colorspace::Rgb, false, 8, width, height)
        .expect("alloc jpeg pixbuf");
    pixbuf.fill(0x8caa_eeff);
    let raw_jpeg = pixbuf
        .save_to_bufferv("jpeg", &[("quality", "85")])
        .expect("encode test JPEG");
    assert!(raw_jpeg.starts_with(&[0xFF, 0xD8]), "valid JPEG SOI");

    // Minimal EXIF APP1 segment (big-endian TIFF header, 1 IFD0 entry: tag 0x0112 Orientation = 6).
    let exif_payload: [u8; 32] = [
        b'E', b'x', b'i', b'f', 0x00, 0x00, // Exif\0\0
        b'M', b'M', 0x00, 0x2A, // Big-endian TIFF magic
        0x00, 0x00, 0x00, 0x08, // IFD0 offset = 8
        0x00, 0x01, // 1 IFD entry
        0x01, 0x12, // Tag 0x0112 (Orientation)
        0x00, 0x03, // Type SHORT (3)
        0x00, 0x00, 0x00, 0x01, // Count = 1
        0x00, 0x06, 0x00, 0x00, // Value = 6 (90 deg CW)
        0x00, 0x00, 0x00, 0x00, // Next IFD = 0
    ];
    let seg_len = (exif_payload.len() + 2) as u16;
    let mut out = Vec::with_capacity(raw_jpeg.len() + exif_payload.len() + 4);
    out.extend_from_slice(&raw_jpeg[..2]); // SOI
    out.push(0xFF);
    out.push(0xE1); // APP1
    out.extend_from_slice(&seg_len.to_be_bytes());
    out.extend_from_slice(&exif_payload);
    out.extend_from_slice(&raw_jpeg[2..]);
    out
}

/// Minimal valid 2-frame animated GIF89a (`4x4`): frame 0 red, frame 1 green.
fn make_animated_gif_4x4() -> Vec<u8> {
    vec![
        // Header
        b'G', b'I', b'F', b'8', b'9', b'a',
        // Logical screen descriptor (4x4, GCT 2 colors)
        0x04, 0x00, 0x04, 0x00, 0x80, 0x00, 0x00,
        // Global color table: [0]=red, [1]=green
        0xFF, 0x00, 0x00, 0x00, 0xFF, 0x00,
        // Frame 0: GCE + image descriptor (4x4) + LZW (min code size 2)
        0x21, 0xF9, 0x04, 0x00, 0x0A, 0x00, 0x00, 0x00, 0x2C, 0x00, 0x00, 0x00, 0x00, 0x04, 0x00,
        0x04, 0x00, 0x00, 0x02, 0x05, 0x84, 0x1D, 0x81, 0x7A, 0x50, 0x00,
        // Frame 1: GCE + image descriptor (4x4) + LZW
        0x21, 0xF9, 0x04, 0x00, 0x0A, 0x00, 0x00, 0x00, 0x2C, 0x00, 0x00, 0x00, 0x00, 0x04, 0x00,
        0x04, 0x00, 0x00, 0x02, 0x05, 0x84, 0x1D, 0x81, 0x7A, 0x50, 0x00, // Trailer
        0x3B,
    ]
}

fn find_buttons(root: &gtk::Widget, out: &mut Vec<gtk::Button>) {
    if let Ok(btn) = root.clone().downcast::<gtk::Button>() {
        out.push(btn);
    }
    let mut child = root.first_child();
    while let Some(c) = child {
        find_buttons(&c, out);
        child = c.next_sibling();
    }
}

fn find_label_text(root: &gtk::Widget) -> String {
    let mut parts = Vec::new();
    collect_label_text(root, &mut parts);
    parts.join(" ")
}

fn collect_label_text(root: &gtk::Widget, out: &mut Vec<String>) {
    if let Ok(lbl) = root.clone().downcast::<gtk::Label>() {
        let t = lbl.text().to_string();
        if !t.is_empty() {
            out.push(t);
        }
    }
    let mut child = root.first_child();
    while let Some(c) = child {
        collect_label_text(&c, out);
        child = c.next_sibling();
    }
}

fn gui_theme_from_roles(roles: &RoleColors) -> GuiTheme {
    let mut by_slot: HashMap<u8, (u8, u8, u8)> = ColorRole::ALL
        .iter()
        .map(|r| {
            let c = roles.get(*r);
            (r.slot(), (c.0, c.1, c.2))
        })
        .collect();
    let bg = roles.get(ColorRole::Surface);
    let fg = roles.get(ColorRole::Text);
    let muted = roles.get(ColorRole::TextMuted);
    let sel = EditorTheme::from_roles(roles).selection;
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
    GuiTheme { slots }
}

fn build_prompt_window(
    text: &str,
    inline_objects: Vec<InlineObject>,
    cursor_col: u16,
    vim_mode: u8,
) -> minga_reference::state::Window {
    let mut win = text_window(PROMPT_WINDOW_ID, 1, StoreMode::Windowed, &[text]);
    win.rows[0].inline_objects = inline_objects;
    win.rows[0].content_hash = content_hash(&win.rows[0]);
    win.cursor = Cursor {
        row: 0,
        col: cursor_col,
        shape: if vim_mode == 1 { 1 } else { 0 },
        visible: true,
    };
    win
}

fn prompt_window_command(
    win: &minga_reference::state::Window,
    presentation_id: u64,
    accessibility_cursor: Option<(u16, u32)>,
) -> Command {
    let Command::GuiWindowContent(mut content) = full_window(win) else {
        unreachable!("full_window produces GuiWindowContent");
    };
    let (cursor_row, cursor_utf16) = accessibility_cursor.unwrap_or((u16::MAX, u32::MAX));
    content.sections.accessibility = Some(GuiWindowContentAccessibility {
        generation: presentation_id,
        cursor_row,
        cursor_utf16,
        selection_ranges: Vec::new(),
        label: b"Agent prompt".to_vec(),
    });
    Command::GuiWindowContent(content)
}

fn decode_hex_command(hex: &str) -> Command {
    let bytes: Vec<u8> = (0..hex.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(&hex[i..i + 2], 16).expect("valid hex byte"))
        .collect();
    let (cmd, consumed) = minga_wire::decode_command(&bytes, 0).expect("valid wire command");
    assert_eq!(consumed, bytes.len());
    cmd
}

#[allow(clippy::too_many_arguments)]
fn stage_split_frame(
    model: &mut Model,
    chrome: &mut Chrome,
    seq: u32,
    roles: &RoleColors,
    prompt_text: &str,
    prompt_objects: Vec<InlineObject>,
    cursor_col: u16,
    vim_mode: u8,
    transcript_messages: Vec<TranscriptMessage>,
    queue: Option<GuiAgentQueue>,
) {
    stage_split_frame_with_epoch(
        model,
        chrome,
        seq,
        roles,
        prompt_text,
        prompt_objects,
        cursor_col,
        vim_mode,
        transcript_messages,
        queue,
        1,
    );
}

#[allow(clippy::too_many_arguments)]
fn stage_split_frame_with_epoch(
    model: &mut Model,
    chrome: &mut Chrome,
    seq: u32,
    roles: &RoleColors,
    prompt_text: &str,
    prompt_objects: Vec<InlineObject>,
    cursor_col: u16,
    vim_mode: u8,
    transcript_messages: Vec<TranscriptMessage>,
    queue: Option<GuiAgentQueue>,
    transcript_epoch: u32,
) {
    let mut editor_win = text_window(
        1,
        1,
        StoreMode::Windowed,
        &[
            "defmodule MingaEditor.Agent.ImageAttach do",
            "  def attach(state, path, at) do",
            "    {:ok, state}",
            "  end",
            "end",
        ],
    );
    let editor_rect = Rect {
        row: 0,
        col: 0,
        width: 48,
        height: 28,
    };
    editor_win.geometry = Some(GuiWindowContentGeometry {
        window_id: 1,
        total_rect: editor_rect.clone(),
        content_rect: editor_rect.clone(),
        text_rect: editor_rect.clone(),
        gutter_rect: Rect::default(),
        clip_rect: editor_rect,
        viewport_top: 0,
        viewport_left: 0,
        viewport_rows: 28,
        viewport_cols: 48,
        viewport_total_lines: 5,
        viewport_visual_row_offset: 0,
        viewport_total_visual_rows: 5,
        line_number_width: 0,
        sign_col_width: 0,
        ..GuiWindowContentGeometry::default()
    });

    let prompt_win = build_prompt_window(prompt_text, prompt_objects, cursor_col, vim_mode);
    let prompt_pres = 200 + u64::from(seq);
    let cursor_utf16: u32 = prompt_text
        .chars()
        .take(usize::from(cursor_col))
        .map(|c| c.len_utf16() as u32)
        .sum();
    let mut cmds = vec![
        Command::GuiTheme(gui_theme_from_roles(roles)),
        full_window(&editor_win),
        prompt_window_command(&prompt_win, prompt_pres, Some((0, cursor_utf16))),
        Command::GuiTextPresentation(GuiTextPresentation {
            window_id: 1,
            presentation_id: 100 + u64::from(seq),
        }),
        Command::GuiTextPresentation(GuiTextPresentation {
            window_id: PROMPT_WINDOW_ID,
            presentation_id: prompt_pres,
        }),
        Command::GuiSurfaceLayout(GuiSurfaceLayout {
            placements: Some(vec![SurfacePlacement {
                surface_id: SURFACE_ID_AGENT_CHAT_CONTENT,
                rect: Rect {
                    row: 0,
                    col: 48,
                    width: 72,
                    height: 28,
                },
                z: 1,
                hit_kind: 0,
            }]),
        }),
        Command::GuiFocusOwner(GuiFocusOwner {
            surface: 2,
            responder: 0,
            window_id: u32::from(PROMPT_WINDOW_ID),
            generation: 200 + seq,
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
                    label: b"claude-sonnet-4".to_vec(),
                }),
                AgentChatSection::InputFocused(true),
                AgentChatSection::Prompt(ChatPrompt {
                    prompt: prompt_text.as_bytes().to_vec(),
                    cursor_line: 0,
                    cursor_col,
                    vim_mode,
                    visible_rows: 2,
                    line_count: 1,
                }),
                AgentChatSection::PromptPresentation(GuiAgentChatPromptPresentation {
                    generation: 200 + u64::from(seq),
                }),
            ],
        }),
        Command::GuiAgentTranscript(Transcript {
            epoch: transcript_epoch,
            truncated: false,
            update: TranscriptUpdate::FullReplace,
            messages: transcript_messages,
        }),
    ];
    if let Some(q) = queue {
        cmds.push(Command::GuiAgentQueue(q));
    }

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
    assert!(matches!(status, Some(minga_model::Status::Applied(_))));
    *chrome = staged.expect("frame staged").chrome;
}

fn char_col(s: &str, byte_idx: usize) -> u16 {
    s[..byte_idx].chars().count() as u16
}

fn child() {
    gtk::init().expect("gtk initializes under Xvfb");
    let capture_dir = std::env::var_os(CAPTURE_ENV).map(PathBuf::from);
    let themes = bundled_themes().expect("bundled themes load");
    let frappe = themes
        .iter()
        .find(|t| t.id == "catppuccin_frappe")
        .expect("frappe theme")
        .roles
        .clone();

    let display = gdk::Display::default().expect("display");
    let sheet = Stylesheet::install(&display, &frappe);

    let outbound: Rc<RefCell<Vec<Outbound>>> = Rc::new(RefCell::new(Vec::new()));
    let outbound_sink = Rc::clone(&outbound);
    let sink = IntentSink::new(move |msg| {
        outbound_sink.borrow_mut().push(msg.clone());
        true
    });

    let cache = AssetCache::new();
    let editor_surface = EditorSurface::new(sink.clone());
    editor_surface.set_theme(EditorTheme::from_roles(&frappe));
    let agent_surface = AgentSurface::new(SurfaceKind::AgentChat, sink.clone());
    agent_surface.set_theme(frappe.clone(), EditorTheme::from_roles(&frappe));
    agent_surface.set_asset_cache(cache.clone());
    let chat = agent_surface.as_chat().expect("agent chat surface").clone();

    let root = gtk::Overlay::builder()
        .hexpand(true)
        .vexpand(true)
        .css_classes(["minga-surface"])
        .build();
    root.set_child(Some(&editor_surface.widget()));
    root.add_overlay(&agent_surface.widget());

    let window = gtk::Window::builder()
        .default_width(980)
        .default_height(560)
        .child(&root)
        .build();
    window.present();
    settle(&window);

    let mut model = Model::new();
    let mut chrome = Chrome::default();
    let mut seq = 1u32;

    // Synthetic test images
    let png_small = make_gradient_png(64, 32, (140, 170, 238), (229, 200, 144));
    let png_large = make_gradient_png(640, 480, (140, 170, 238), (202, 158, 230));
    let jpeg_exif = make_exif_oriented_jpeg(64, 32);
    let gif_anim = make_animated_gif_4x4();
    let bad_webp = b"RIFF\x10\x00\x00\x00WEBPVP8 \xde\xad\xbe\xef\x00\x01\x02\x03".to_vec();

    // ── Test 5: Asset channel multi-chunk reassembly, EXIF orientation, GIF frame 0, decode fallback, AssetRelease ──
    let sha_small = "1111111111111111111111111111111111111111111111111111111111111111";
    let sha_large = "2222222222222222222222222222222222222222222222222222222222222222";
    let sha_exif = "3333333333333333333333333333333333333333333333333333333333333333";
    let sha_gif = "4444444444444444444444444444444444444444444444444444444444444444";
    let sha_bad = "5555555555555555555555555555555555555555555555555555555555555555";
    let sha_missing = "6666666666666666666666666666666666666666666666666666666666666666";

    let split_at = png_small.len() / 2;
    // Deliver chunks out of order (offset > 0 first, then offset == 0) to verify zero-offset does not wipe tail bytes.
    cache.put_chunk(&AssetPut {
        sha256: sha_small.as_bytes().to_vec(),
        total_bytes: png_small.len() as u32,
        offset: split_at as u32,
        media_type: b"image/png".to_vec(),
        data: png_small[split_at..].to_vec(),
    });
    assert!(
        cache.image(sha_small).is_none(),
        "incomplete out-of-order chunk not decoded"
    );
    cache.put_chunk(&AssetPut {
        sha256: sha_small.as_bytes().to_vec(),
        total_bytes: png_small.len() as u32,
        offset: 0,
        media_type: b"image/png".to_vec(),
        data: png_small[..split_at].to_vec(),
    });
    cache.put_chunk(&AssetPut {
        sha256: sha_large.as_bytes().to_vec(),
        total_bytes: png_large.len() as u32,
        offset: 0,
        media_type: b"image/png".to_vec(),
        data: png_large.clone(),
    });
    cache.put_chunk(&AssetPut {
        sha256: sha_exif.as_bytes().to_vec(),
        total_bytes: jpeg_exif.len() as u32,
        offset: 0,
        media_type: b"image/jpeg".to_vec(),
        data: jpeg_exif,
    });
    cache.put_chunk(&AssetPut {
        sha256: sha_gif.as_bytes().to_vec(),
        total_bytes: gif_anim.len() as u32,
        offset: 0,
        media_type: b"image/gif".to_vec(),
        data: gif_anim,
    });
    cache.put_chunk(&AssetPut {
        sha256: sha_bad.as_bytes().to_vec(),
        total_bytes: bad_webp.len() as u32,
        offset: 0,
        media_type: b"image/webp".to_vec(),
        data: bad_webp,
    });

    wait_until("background asset decode completes", || {
        cache.image(sha_small).is_some()
            && cache.image(sha_large).is_some()
            && cache.image(sha_exif).is_some()
            && cache.image(sha_gif).is_some()
            && cache.decode_failed(sha_bad)
    });

    let decoded_small = cache.image(sha_small).expect("small PNG decoded");
    assert_eq!(
        (decoded_small.pixel_width, decoded_small.pixel_height),
        (64, 32)
    );
    assert_eq!(decoded_small.thumbnail.width(), THUMBNAIL_PIXELS);
    assert_eq!(decoded_small.thumbnail.height(), THUMBNAIL_PIXELS);
    assert_eq!(
        (
            decoded_small.preview.width(),
            decoded_small.preview.height()
        ),
        (64, 32),
        "small image must never be upscaled"
    );

    let decoded_large = cache.image(sha_large).expect("large PNG decoded");
    assert_eq!(
        (decoded_large.pixel_width, decoded_large.pixel_height),
        (640, 480)
    );
    assert!(decoded_large.preview.width() <= MAX_PREVIEW_WIDTH);
    assert!(decoded_large.preview.height() <= MAX_PREVIEW_HEIGHT);
    assert_eq!(
        (
            decoded_large.preview.width(),
            decoded_large.preview.height()
        ),
        (320, 240)
    );

    let decoded_exif = cache.image(sha_exif).expect("EXIF JPEG decoded");
    assert_eq!(
        (decoded_exif.pixel_width, decoded_exif.pixel_height),
        (32, 64),
        "EXIF orientation 6 rotates 64x32 to 32x64"
    );

    let decoded_gif = cache.image(sha_gif).expect("animated GIF frame 0 decoded");
    assert_eq!((decoded_gif.pixel_width, decoded_gif.pixel_height), (4, 4));
    assert!(cache.decode_failed(sha_bad) && cache.image(sha_bad).is_none());

    // AssetRelease drops one entry while keeping others intact.
    cache.release(&AssetRelease {
        sha256: sha_gif.as_bytes().to_vec(),
    });
    assert!(cache.image(sha_gif).is_none());
    assert!(cache.image(sha_large).is_some());

    // ── Present split frame with composer image + paste capsules + transcript message images ──
    let img_marker = "\u{F02E9} [Image 1]";
    let paste_marker = "\u{F018F} [pasted 12 lines]";
    let prompt_text = format!("Check {img_marker} and {paste_marker} here");
    let img_byte = prompt_text.find(img_marker).unwrap();
    let img_start = char_col(&prompt_text, img_byte);
    let img_end = img_start + img_marker.chars().count() as u16;
    let paste_byte = prompt_text.find(paste_marker).unwrap();
    let paste_start = char_col(&prompt_text, paste_byte);
    let paste_end = paste_start + paste_marker.chars().count() as u16;

    let transcript_msg = "Compare [Image 1] with [Image 2]";
    let t_img1_start = transcript_msg.find("[Image 1]").unwrap() as u32;
    let t_img1_end = t_img1_start + "[Image 1]".len() as u32;
    let t_img2_start = transcript_msg.find("[Image 2]").unwrap() as u32;
    let t_img2_end = t_img2_start + "[Image 2]".len() as u32;

    cache.set_bindings(&GuiInlineObjectAssets {
        window_id: PROMPT_WINDOW_ID,
        entries: vec![InlineObjectAsset {
            object_id: 1,
            sha256: sha_large.as_bytes().to_vec(),
            media_type: b"image/png".to_vec(),
            byte_size: png_large.len() as u32,
            filename: b"shot.png".to_vec(),
        }],
    });
    cache.set_message_images(&GuiMessageImages {
        surface: MessageImageSurface::Transcript as u8,
        entries: vec![MessageImageEntry {
            message_id: 10,
            images: vec![
                MessageImage {
                    start_byte: t_img1_start,
                    end_byte: t_img1_end,
                    sha256: sha_large.as_bytes().to_vec(),
                    media_type: b"image/png".to_vec(),
                    byte_size: png_large.len() as u32,
                    filename: b"before.png".to_vec(),
                    label: b"[Image 1]".to_vec(),
                    available: 1,
                },
                MessageImage {
                    start_byte: t_img2_start,
                    end_byte: t_img2_end,
                    sha256: sha_missing.as_bytes().to_vec(),
                    media_type: b"image/png".to_vec(),
                    byte_size: 4096,
                    filename: b"after.png".to_vec(),
                    label: b"[Image 2]".to_vec(),
                    available: 0,
                },
            ],
        }],
    });
    let queued_preview_raw = "\n\n    Compare [Image 1]\n  next";
    let q_img_start = queued_preview_raw.find("[Image 1]").unwrap() as u32;
    let q_img_end = q_img_start + "[Image 1]".len() as u32;
    cache.set_message_images(&GuiMessageImages {
        surface: MessageImageSurface::Queue as u8,
        entries: vec![MessageImageEntry {
            message_id: 99,
            images: vec![MessageImage {
                start_byte: q_img_start,
                end_byte: q_img_end,
                sha256: sha_small.as_bytes().to_vec(),
                media_type: b"image/png".to_vec(),
                byte_size: png_small.len() as u32,
                filename: b"queued.png".to_vec(),
                label: b"[Image 1]".to_vec(),
                available: 1,
            }],
        }],
    });

    let queue_msg = GuiAgentQueue {
        visible: 1,
        focused: 0,
        workspace_id: 1,
        record_id: b"q1".to_vec(),
        title: b"Queued".to_vec(),
        summary: b"1 waiting".to_vec(),
        selected_id: 0,
        hints: Vec::new(),
        empty: EmptyList {
            glyph: Vec::new(),
            title: Vec::new(),
            why: Vec::new(),
            selected: 0,
            actions: Vec::new(),
        },
        pending: vec![AgentQueueRow {
            id: 99,
            revision: 1,
            kind: 0,
            label: b"1".to_vec(),
            preview: queued_preview_raw.as_bytes().to_vec(),
            more_lines: 0,
            attachment_count: 0,
            attachments: Vec::new(),
            send_now: 1,
        }],
        removed_note: Vec::new(),
        removed: Vec::new(),
    };

    stage_split_frame(
        &mut model,
        &mut chrome,
        seq,
        &frappe,
        &prompt_text,
        vec![
            InlineObject {
                start_col: img_start,
                end_col: img_end,
                kind: INLINE_OBJECT_IMAGE,
                object_id: 1,
                label: img_marker.as_bytes().to_vec(),
                accessibility_label: b"Image 1, shot.png".to_vec(),
            },
            InlineObject {
                start_col: paste_start,
                end_col: paste_end,
                kind: INLINE_OBJECT_PASTE,
                object_id: 2,
                label: paste_marker.as_bytes().to_vec(),
                accessibility_label: b"Pasted 12 lines".to_vec(),
            },
        ],
        0,
        1,
        vec![
            TranscriptMessage {
                id: 10,
                body: MessageBody::User {
                    text: transcript_msg.as_bytes().to_vec(),
                },
            },
            TranscriptMessage {
                id: 11,
                body: MessageBody::Assistant {
                    text: b"Share another screenshot or inspect Image 1 above.".to_vec(),
                },
            },
        ],
        Some(queue_msg),
    );
    seq += 1;

    let presented = Presented {
        committed: model.committed(),
        chrome: &chrome,
    };
    editor_surface.present(presented);
    agent_surface.set_pane_metrics(editor_surface.cell_metrics(), editor_surface.grid());
    agent_surface.present(presented);
    settle(&window);

    // ── Test 6: Composer capsules (thumbnail + :paste preserved + hover width invariance) ──
    let capsules = chat.composer().editor_view().presented_capsules();
    assert_eq!(capsules.len(), 2, "both image and paste capsules presented");
    assert_eq!(capsules[0].object_id, 1);
    assert_eq!(capsules[0].kind, CapsuleKind::Image);
    assert_eq!(capsules[1].object_id, 2);
    assert_eq!(capsules[1].kind, CapsuleKind::Paste);
    let rest_bounds = chat
        .composer()
        .editor_view()
        .capsule_bounds(1)
        .expect("image capsule bounds");
    chat.composer()
        .editor_view()
        .set_hovered_capsule(Some(HoveredCapsule {
            row: 0,
            object_id: 1,
            kind: CapsuleKind::Image,
            on_remove: true,
        }));
    settle(&window);
    let hover_bounds = chat
        .composer()
        .editor_view()
        .capsule_bounds(1)
        .expect("hovered capsule bounds");
    assert_eq!(
        rest_bounds.width(),
        hover_bounds.width(),
        "hovering × must never change capsule width"
    );
    chat.composer().editor_view().set_hovered_capsule(None);

    // ── Test 9: Orca accessibility includes decoded pixel dimensions ──
    let a11y_items = chat.composer().editor_view().inline_object_accessibility();
    assert_eq!(a11y_items.len(), 2);
    assert!(
        a11y_items[0].description.contains("640 by 480 pixels"),
        "expected pixel dimensions in Orca description, got: {}",
        a11y_items[0].description
    );
    assert!(
        !a11y_items[1].description.contains("pixels"),
        "paste capsule must not gain pixel dimensions"
    );

    // ── Test 1: Conversation file drops (live caret, static caret, captions, refused drop) ──
    outbound.borrow_mut().clear();
    let p_single = chat.preview_drop_paths(&[Path::new("/home/user/shot.png")], Some((50.0, 8.0)));
    assert_eq!(p_single.verdict, DropVerdict::Attach);
    assert_eq!(p_single.caption, "Drop to attach shot.png");
    assert!(chat.drop_overlay().outline_widget().is_visible());
    assert!(chat.drop_overlay().caption_widget().is_visible());
    assert!(
        chat.composer().editor_view().drop_caret_rect().is_some(),
        "valid drag preview over composer must draw a live drop landing caret"
    );
    assert!(
        !editor_surface
            .active_view()
            .is_some_and(|v| v.has_css_class("minga-editor-drop-active")),
        "conversation drag must never outline editor panes"
    );

    let p_multi = chat.preview_drop_paths(&[Path::new("/a/1.png"), Path::new("/a/2.webp")], None);
    assert_eq!(p_multi.caption, "Drop to attach 2 images");
    assert!(
        chat.composer().editor_view().drop_caret_rect().is_some(),
        "valid drag preview over transcript must draw a static drop landing caret"
    );

    let p_mixed = chat.preview_drop_paths(
        &[
            Path::new("/a/1.png"),
            Path::new("/a/2.jpg"),
            Path::new("/a/notes.bmp"),
        ],
        None,
    );
    assert_eq!(p_mixed.verdict, DropVerdict::Mixed);
    assert_eq!(p_mixed.caption, "Attach 2");
    assert_eq!(p_mixed.reason, "\u{00b7} skip 1");

    let p_mixed_supported =
        chat.preview_drop_paths(&[Path::new("/a/1.png"), Path::new("/a/notes.txt")], None);
    assert_eq!(p_mixed_supported.verdict, DropVerdict::Attach);
    assert_eq!(p_mixed_supported.caption, "Drop to attach 2 files");
    assert_eq!(
        p_mixed_supported.reason,
        "\u{00b7} 1 image, 1 text snapshot"
    );

    let p_refused = chat.preview_drop_paths(&[Path::new("/a/notes.bmp")], Some((50.0, 8.0)));
    assert_eq!(p_refused.verdict, DropVerdict::Refused);
    assert!(!p_refused.attaches_anything());
    assert_eq!(p_refused.caption, "Can't attach notes.bmp");
    assert_eq!(p_refused.reason, "\u{00b7} Images or UTF-8 text files only");
    assert!(
        chat.composer().editor_view().drop_caret_rect().is_none(),
        "refused drag preview over composer must clear the drop landing caret"
    );
    let _ = chat.preview_drop_paths(&[Path::new("/a/notes.bmp")], None);
    assert!(
        chat.composer().editor_view().drop_caret_rect().is_none(),
        "refused drag preview over transcript must keep the drop landing caret cleared"
    );

    // Releasing refused files does nothing.
    assert!(!chat.commit_drop_paths(&[Path::new("/a/notes.bmp")], Some((20.0, 8.0))));
    assert!(outbound.borrow().is_empty());

    // Dropping valid file on composer sends DropFiles target Text(PROMPT_WINDOW_ID).
    assert!(chat.commit_drop_paths(&[Path::new("/home/user/shot.png")], Some((50.0, 8.0))));
    let last_drop_id = match outbound.borrow().last() {
        Some(Outbound::GuiAction(GuiAction::DropFiles {
            drop_id,
            target: DropTarget::Text(pos),
            paths,
        })) => {
            assert_eq!(pos.window_id, PROMPT_WINDOW_ID);
            assert_ne!(pos.presentation_id, 0);
            assert_eq!(paths, &[b"/home/user/shot.png".to_vec()]);
            *drop_id
        }
        other => panic!("expected composer DropFiles, got {other:?}"),
    };

    // Dropping on transcript sends DropFiles carrying the release-time composer cursor presentation.
    outbound.borrow_mut().clear();
    assert!(chat.commit_drop_paths(&[Path::new("/home/user/a.png")], None));
    match outbound.borrow().last() {
        Some(Outbound::GuiAction(GuiAction::DropFiles {
            target: DropTarget::Text(pos),
            paths,
            ..
        })) => {
            assert_eq!(pos.window_id, PROMPT_WINDOW_ID);
            assert_ne!(pos.presentation_id, 0);
            assert_eq!(pos.row_index, 0);
            assert_eq!(pos.utf16_offset, 0);
            assert_eq!(paths, &[b"/home/user/a.png".to_vec()]);
        }
        other => {
            panic!("expected transcript DropFiles bound to composer presentation, got {other:?}")
        }
    }

    // ── Test 2: Raw image data drops (composer, transcript, 6 MB pass-through, >25 MB refusal) ──
    outbound.borrow_mut().clear();
    let p_raw = chat.preview_drop_raw_image(Some("chart.png"), Some((30.0, 8.0)));
    assert_eq!(p_raw.caption, "Drop to attach chart.png");
    assert!(chat.commit_drop_raw_image(
        "image/png",
        "chart.png",
        "Firefox",
        &png_small,
        Some((30.0, 8.0)),
    ));
    match outbound.borrow().last() {
        Some(Outbound::GuiAction(GuiAction::DropImageData {
            target: DropTarget::Text(pos),
            media_type,
            suggested_name,
            source_label,
            data,
            ..
        })) => {
            assert_eq!(pos.window_id, PROMPT_WINDOW_ID);
            assert_eq!(media_type, b"image/png");
            assert_eq!(suggested_name, b"chart.png");
            assert_eq!(source_label, b"Firefox");
            assert_eq!(data, &png_small);
        }
        other => panic!("expected composer DropImageData, got {other:?}"),
    }

    outbound.borrow_mut().clear();
    assert!(chat.commit_drop_raw_image("image/png", "", "", &png_small, None));
    match outbound.borrow().last() {
        Some(Outbound::GuiAction(GuiAction::DropImageData {
            target: DropTarget::Text(pos),
            media_type,
            data,
            ..
        })) => {
            assert_eq!(pos.window_id, PROMPT_WINDOW_ID);
            assert_ne!(pos.presentation_id, 0);
            assert_eq!(pos.row_index, 0);
            assert_eq!(pos.utf16_offset, 0);
            assert_eq!(media_type, b"image/png");
            assert_eq!(data, &png_small);
        }
        other => {
            panic!(
                "expected transcript DropImageData bound to composer presentation, got {other:?}"
            )
        }
    }

    // Large (~7 MB) raw image data between 5 MB and 25 MB forwards cleanly to the BEAM for local downscaling.
    outbound.borrow_mut().clear();
    let seven_mb = vec![0x89u8; 7_081_647];
    assert!(chat.commit_drop_raw_image("image/png", "retina.png", "Firefox", &seven_mb, None));
    assert!(matches!(
        outbound.borrow().last(),
        Some(Outbound::GuiAction(GuiAction::DropImageData { data, .. })) if data.len() == 7_081_647
    ));

    // Oversized (> 25 MB) raw image data is refused locally with flash, LogMessage warning, and zero DropImageData.
    outbound.borrow_mut().clear();
    let huge = vec![0x89u8; MAX_DROP_IMAGE_BYTES + 1];
    assert!(!chat.commit_drop_raw_image("image/png", "huge.png", "", &huge, None));
    assert!(chat.drop_overlay().is_flashing());
    assert!(
        outbound
            .borrow()
            .iter()
            .all(|msg| !matches!(msg, Outbound::GuiAction(GuiAction::DropImageData { .. }))),
        "oversized raw image must never emit DropImageData"
    );
    assert!(matches!(
        outbound.borrow().last(),
        Some(Outbound::LogMessage(log))
            if log.level == 1
                && String::from_utf8_lossy(&log.message) == "Not attached: huge.png is 25.0 MB, the limit is 25 MB"
    ));

    // ── Test 3: Effect::DropResult refusal flash (normal and gtk-enable-animations = false) ──
    let settings = gtk::Settings::default().expect("gtk settings");
    settings.set_gtk_enable_animations(true);
    chat.handle_drop_result(&GuiDropResult {
        drop_id: last_drop_id,
        outcome: DropOutcome::Refused,
        announcement: b"Not attached: shot.png is 26.2 MB, the limit is 25 MB".to_vec(),
    });
    assert!(chat.drop_overlay().is_flashing());
    assert!(
        chat.drop_overlay()
            .outline_widget()
            .has_css_class("minga-drop-flash"),
        "normal motion uses CSS refusal flash animation"
    );

    // Second refused drop under Reduce Motion (`gtk-enable-animations = false`).
    assert!(chat.commit_drop_paths(&[Path::new("/home/user/big.png")], None));
    let drop_id_rm = match outbound.borrow().last() {
        Some(Outbound::GuiAction(GuiAction::DropFiles { drop_id, .. })) => *drop_id,
        other => panic!("expected DropFiles, got {other:?}"),
    };
    settings.set_gtk_enable_animations(false);
    chat.handle_drop_result(&GuiDropResult {
        drop_id: drop_id_rm,
        outcome: DropOutcome::Refused,
        announcement: b"Not attached: big.png is 28.0 MB, the limit is 25 MB".to_vec(),
    });
    assert!(chat.drop_overlay().is_flashing());
    assert!(
        !chat
            .drop_overlay()
            .outline_widget()
            .has_css_class("minga-drop-flash"),
        "Reduce Motion skips CSS refusal flash animation"
    );
    settings.set_gtk_enable_animations(true);
    chat.reset_connection_state();

    // ── Test 4: Editor pane file drop outside conversation (AC 5) ──
    outbound.borrow_mut().clear();
    assert!(editor_surface.drop_files_on_pane(1, 24.0, 20.0, &[Path::new("/home/user/main.ex")]));
    match outbound.borrow().last() {
        Some(Outbound::GuiAction(GuiAction::DropFiles {
            drop_id,
            target: DropTarget::Text(pos),
            paths,
        })) => {
            assert_ne!(*drop_id & 0x8000_0000, 0, "editor drop_id uses high bit");
            assert_eq!(pos.window_id, 1);
            assert_ne!(pos.presentation_id, 0);
            assert_eq!(paths, &[b"/home/user/main.ex".to_vec()]);
        }
        other => panic!("expected editor pane DropFiles, got {other:?}"),
    }

    // ── Test 7: Preview popover, K keyboard focus, cursor-line avoidance, Return/x/Esc/dismiss ──
    let marker = chat
        .composer()
        .editor_view()
        .capsule_bounds(1)
        .expect("capsule bounds");
    let (anchor, pos_type) = preview_anchor(marker, chat.composer().editor_view().caret_rect());
    assert!(anchor.height() >= marker.height());
    assert_eq!(pos_type, gtk::PositionType::Top);

    chat.handle_inline_object_preview(&GuiInlineObjectPreview {
        window_id: PROMPT_WINDOW_ID,
        object_id: 1,
    });
    settle(&window);
    assert!(chat.composer().preview_popover().is_visible());
    assert!(chat.composer().preview_popover().is_focused());
    assert_eq!(
        chat.composer().preview_popover().filename_text(),
        "shot.png"
    );
    assert!(
        chat.composer()
            .preview_popover()
            .details_text()
            .contains("640 \u{00d7} 480 \u{00b7} PNG \u{00b7}")
    );
    assert!(chat.composer().preview_popover().has_picture());
    assert_eq!(
        chat.composer().preview_popover().picture_size_request(),
        (320, 240)
    );

    // Return triggers Open and dismisses.
    outbound.borrow_mut().clear();
    assert!(
        chat.composer()
            .handle_preview_key(gdk::Key::Return, gdk::ModifierType::empty())
    );
    assert!(!chat.composer().preview_popover().is_visible());
    assert!(matches!(
        outbound.borrow().last(),
        Some(Outbound::GuiAction(GuiAction::InlineObjectAction {
            object_id: 1,
            operation: InlineObjectOperation::Open,
        }))
    ));

    // K then x triggers Remove and dismisses.
    outbound.borrow_mut().clear();
    chat.handle_inline_object_preview(&GuiInlineObjectPreview {
        window_id: PROMPT_WINDOW_ID,
        object_id: 1,
    });
    assert!(
        chat.composer()
            .handle_preview_key(gdk::Key::x, gdk::ModifierType::empty())
    );
    assert!(!chat.composer().preview_popover().is_visible());
    assert!(matches!(
        outbound.borrow().last(),
        Some(Outbound::GuiAction(GuiAction::InlineObjectAction {
            object_id: 1,
            operation: InlineObjectOperation::Remove,
        }))
    ));

    // K then Escape dismisses without sending Open/Remove.
    outbound.borrow_mut().clear();
    chat.handle_inline_object_preview(&GuiInlineObjectPreview {
        window_id: PROMPT_WINDOW_ID,
        object_id: 1,
    });
    assert!(
        chat.composer()
            .handle_preview_key(gdk::Key::Escape, gdk::ModifierType::empty())
    );
    assert!(!chat.composer().preview_popover().is_visible());
    assert!(outbound.borrow().is_empty());

    // K then object_id == 0 dismisses.
    chat.handle_inline_object_preview(&GuiInlineObjectPreview {
        window_id: PROMPT_WINDOW_ID,
        object_id: 1,
    });
    assert!(chat.composer().preview_popover().is_visible());
    chat.handle_inline_object_preview(&GuiInlineObjectPreview {
        window_id: PROMPT_WINDOW_ID,
        object_id: 0,
    });
    assert!(!chat.composer().preview_popover().is_visible());

    // Inline object Move helper produces valid TextPosition.
    let move_pos = chat
        .composer()
        .text_position_for_cell(PointerCell {
            row: 0,
            col: 2,
            area: PointerArea::Text,
        })
        .expect("composer cell resolves to TextPosition");
    assert_eq!(move_pos.window_id, PROMPT_WINDOW_ID);
    assert_ne!(move_pos.presentation_id, 0);

    let _unused_variant_check = InlineObjectEvent::Move {
        object_id: 1,
        cell: PointerCell {
            row: 0,
            col: 2,
            area: PointerArea::Text,
        },
    };

    // ── Blocker 3 & composer body-click regressions ──
    {
        let view = chat.composer().editor_view();
        let cap1 = view.capsule_bounds(1).expect("capsule 1 bounds");
        let cx = f64::from(cap1.x()) + f64::from(cap1.width()) * 0.75;
        let cy = f64::from(cap1.y()) + f64::from(cap1.height()) * 0.5;

        // Clicking the composer image capsule body opens the preview popover instead of launching the desktop viewer directly; Open inside the preview sends InlineObjectOperation::Open.
        outbound.borrow_mut().clear();
        view.dispatch_pointer_press(gdk::BUTTON_PRIMARY, 1, cx, cy, gdk::ModifierType::empty());
        view.dispatch_pointer_release(gdk::BUTTON_PRIMARY, cx, cy, gdk::ModifierType::empty());
        settle(&window);
        assert!(
            chat.composer().preview_popover().is_visible()
                && chat.composer().preview_popover().is_focused(),
            "clicking composer image capsule body opens focused preview popover"
        );
        assert!(
            outbound.borrow().is_empty(),
            "clicking capsule body must not launch the desktop viewer directly"
        );
        let mut comp_pop_btns = Vec::new();
        find_buttons(
            chat.composer().preview_popover().popover().upcast_ref(),
            &mut comp_pop_btns,
        );
        let comp_open_btn = comp_pop_btns
            .iter()
            .find(|b| find_label_text(b.upcast_ref()).contains("Open"))
            .expect("composer preview popover has Open button");
        comp_open_btn.emit_clicked();
        assert!(!chat.composer().preview_popover().is_visible());
        assert!(matches!(
            outbound.borrow().last(),
            Some(Outbound::GuiAction(GuiAction::InlineObjectAction {
                object_id: 1,
                operation: InlineObjectOperation::Open,
            }))
        ));
        // Clicking the capsule body a second time toggles the focused preview closed.
        outbound.borrow_mut().clear();
        view.dispatch_pointer_press(gdk::BUTTON_PRIMARY, 1, cx, cy, gdk::ModifierType::empty());
        view.dispatch_pointer_release(gdk::BUTTON_PRIMARY, cx, cy, gdk::ModifierType::empty());
        settle(&window);
        assert!(chat.composer().preview_popover().is_visible());
        view.dispatch_pointer_press(gdk::BUTTON_PRIMARY, 1, cx, cy, gdk::ModifierType::empty());
        view.dispatch_pointer_release(gdk::BUTTON_PRIMARY, cx, cy, gdk::ModifierType::empty());
        assert!(!chat.composer().preview_popover().is_visible());
        assert!(outbound.borrow().is_empty());

        // 1) Gesture cancel clears capsule_press and drag drop_caret; subsequent plain-text click is not swallowed.
        outbound.borrow_mut().clear();
        view.dispatch_pointer_press(gdk::BUTTON_PRIMARY, 1, cx, cy, gdk::ModifierType::empty());
        assert!(view.has_capsule_press());
        assert!(view.dispatch_capsule_drag(24.0, 0.0, cx + 24.0, cy));
        assert!(view.drop_caret_rect().is_some());
        view.cancel_capsule_press();
        assert!(!view.has_capsule_press());
        assert!(view.drop_caret_rect().is_none());

        view.dispatch_pointer_press(gdk::BUTTON_PRIMARY, 1, 2.0, cy, gdk::ModifierType::empty());
        view.dispatch_pointer_release(gdk::BUTTON_PRIMARY, 2.0, cy, gdk::ModifierType::empty());
        assert!(
            outbound
                .borrow()
                .iter()
                .all(|m| !matches!(m, Outbound::GuiAction(GuiAction::InlineObjectAction { .. }))),
            "cancelled capsule press must not emit stale InlineObjectAction"
        );
        assert!(
            outbound
                .borrow()
                .iter()
                .any(|m| matches!(m, Outbound::EditorTextEvent(_))),
            "subsequent plain-text click after cancel must not be swallowed"
        );

        // 2) Stale capsule_press before a non-capsule plain-text primary press is cleared immediately.
        outbound.borrow_mut().clear();
        view.dispatch_pointer_press(gdk::BUTTON_PRIMARY, 1, cx, cy, gdk::ModifierType::empty());
        assert!(view.has_capsule_press());
        view.dispatch_pointer_press(gdk::BUTTON_PRIMARY, 1, 2.0, cy, gdk::ModifierType::empty());
        assert!(
            !view.has_capsule_press(),
            "plain-text press must clear any stale capsule_press"
        );
        view.dispatch_pointer_release(gdk::BUTTON_PRIMARY, 2.0, cy, gdk::ModifierType::empty());
        assert!(
            outbound
                .borrow()
                .iter()
                .all(|m| !matches!(m, Outbound::GuiAction(GuiAction::InlineObjectAction { .. }))),
            "stale capsule_press must not fire on plain-text release"
        );

        // 3) Reconnect (`reset_connection_state`) clears capsule_press, hovered_capsule, and drop_caret.
        view.set_hovered_capsule(Some(HoveredCapsule {
            row: 0,
            object_id: 1,
            kind: CapsuleKind::Image,
            on_remove: false,
        }));
        view.dispatch_pointer_press(gdk::BUTTON_PRIMARY, 1, cx, cy, gdk::ModifierType::empty());
        assert!(view.dispatch_capsule_drag(24.0, 0.0, cx + 24.0, cy));
        assert!(view.has_capsule_press() && view.drop_caret_rect().is_some());
        chat.reset_connection_state();
        assert!(!view.has_capsule_press());
        assert!(view.drop_caret_rect().is_none());

        // 4) Capsule disappearing while pressed+dragged is reconciled in `snapshot()`, clearing press & drop_caret.
        outbound.borrow_mut().clear();
        view.dispatch_pointer_press(gdk::BUTTON_PRIMARY, 1, cx, cy, gdk::ModifierType::empty());
        assert!(view.dispatch_capsule_drag(24.0, 0.0, cx + 24.0, cy));
        assert!(view.has_capsule_press() && view.drop_caret_rect().is_some());

        stage_split_frame(
            &mut model,
            &mut chrome,
            seq,
            &frappe,
            "Plain text after capsule removed",
            Vec::new(),
            0,
            1,
            vec![
                TranscriptMessage {
                    id: 10,
                    body: MessageBody::User {
                        text: transcript_msg.as_bytes().to_vec(),
                    },
                },
                TranscriptMessage {
                    id: 11,
                    body: MessageBody::Assistant {
                        text: b"Share another screenshot or inspect Image 1 above.".to_vec(),
                    },
                },
            ],
            None,
        );
        seq += 1;
        let p = Presented {
            committed: model.committed(),
            chrome: &chrome,
        };
        editor_surface.present(p);
        agent_surface.present(p);
        settle(&window);

        assert!(
            !view.has_capsule_press(),
            "snapshot must clear capsule_press when the pressed object disappears"
        );
        assert!(
            view.drop_caret_rect().is_none(),
            "snapshot must clear drag-move drop_caret when the pressed object disappears"
        );
        view.dispatch_pointer_release(gdk::BUTTON_PRIMARY, 2.0, cy, gdk::ModifierType::empty());
        assert!(
            outbound
                .borrow()
                .iter()
                .all(|m| !matches!(m, Outbound::GuiAction(GuiAction::InlineObjectAction { .. }))),
            "release after capsule disappeared must not emit stale InlineObjectAction"
        );
    }

    // Re-present queue and transcript for Test 8 assertions.
    let queue_msg_t8 = GuiAgentQueue {
        visible: 1,
        focused: 0,
        workspace_id: 1,
        record_id: b"q1".to_vec(),
        title: b"Queued".to_vec(),
        summary: b"1 waiting".to_vec(),
        selected_id: 0,
        hints: Vec::new(),
        empty: EmptyList {
            glyph: Vec::new(),
            title: Vec::new(),
            why: Vec::new(),
            selected: 0,
            actions: Vec::new(),
        },
        pending: vec![AgentQueueRow {
            id: 99,
            revision: 1,
            kind: 0,
            label: b"1".to_vec(),
            preview: queued_preview_raw.as_bytes().to_vec(),
            more_lines: 0,
            attachment_count: 0,
            attachments: Vec::new(),
            send_now: 1,
        }],
        removed_note: Vec::new(),
        removed: Vec::new(),
    };
    stage_split_frame(
        &mut model,
        &mut chrome,
        seq,
        &frappe,
        &prompt_text,
        vec![
            InlineObject {
                start_col: img_start,
                end_col: img_end,
                kind: INLINE_OBJECT_IMAGE,
                object_id: 1,
                label: img_marker.as_bytes().to_vec(),
                accessibility_label: b"Image 1, shot.png".to_vec(),
            },
            InlineObject {
                start_col: paste_start,
                end_col: paste_end,
                kind: INLINE_OBJECT_PASTE,
                object_id: 2,
                label: paste_marker.as_bytes().to_vec(),
                accessibility_label: b"Pasted 12 lines".to_vec(),
            },
        ],
        0,
        1,
        vec![
            TranscriptMessage {
                id: 10,
                body: MessageBody::User {
                    text: transcript_msg.as_bytes().to_vec(),
                },
            },
            TranscriptMessage {
                id: 11,
                body: MessageBody::Assistant {
                    text: b"Share another screenshot or inspect Image 1 above.".to_vec(),
                },
            },
        ],
        Some(queue_msg_t8),
    );
    seq += 1;
    let p_t8 = Presented {
        committed: model.committed(),
        chrome: &chrome,
    };
    editor_surface.present(p_t8);
    agent_surface.present(p_t8);
    settle(&window);

    // ── Test 8: Sent transcript and queued MessageImages capsules + missing fallback ──
    let mut t_buttons = Vec::new();
    find_buttons(&chat.transcript_view().widget(), &mut t_buttons);
    let img_capsules: Vec<&gtk::Button> = t_buttons
        .iter()
        .filter(|b| b.has_css_class("minga-message-image-capsule"))
        .collect();
    assert_eq!(img_capsules.len(), 2, "transcript renders both image pills");
    assert!(
        img_capsules[0].is_sensitive(),
        "available pill is interactive"
    );
    assert!(
        !img_capsules[1].is_sensitive()
            && img_capsules[1].has_css_class("minga-message-image-capsule-missing"),
        "missing copy pill is insensitive and muted"
    );
    assert!(
        find_label_text(img_capsules[1].upcast_ref()).contains("(no longer available)"),
        "missing copy shows fallback note"
    );

    // Clicking the available transcript capsule opens its shared preview popover; clicking Open sends surface_action_payload (195).
    outbound.borrow_mut().clear();
    let transcript_preview = chat.transcript_view().preview_popover();
    let transcript_pop = transcript_preview.popover();
    let closed_count = Rc::new(Cell::new(0u32));
    let closed_cb = Rc::clone(&closed_count);
    transcript_pop.connect_closed(move |_| closed_cb.set(closed_cb.get() + 1));
    img_capsules[0].emit_clicked();
    let visible_immediately = transcript_pop.is_visible();
    settle(&window);
    let (pop_min, pop_nat) = transcript_pop.preferred_size();
    let pop_parent = transcript_pop.parent();
    let btn_bounds = pop_parent
        .as_ref()
        .and_then(|p| img_capsules[0].compute_bounds(p));
    assert!(
        transcript_pop.is_visible(),
        "clicking transcript capsule opens preview (immediate={visible_immediately}, visible={}, mapped={}, closed={}, pop_size={}x{}, pop_min={}x{}, pop_nat={}x{}, btn_size={}x{}, btn_bounds={btn_bounds:?}, parent_size={:?})",
        transcript_pop.is_visible(),
        transcript_pop.is_mapped(),
        closed_count.get(),
        transcript_pop.width(),
        transcript_pop.height(),
        pop_min.width(),
        pop_min.height(),
        pop_nat.width(),
        pop_nat.height(),
        img_capsules[0].width(),
        img_capsules[0].height(),
        pop_parent.as_ref().map(|p| (p.width(), p.height())),
    );
    let mut pop_btns = Vec::new();
    find_buttons(transcript_pop.upcast_ref(), &mut pop_btns);
    let open_btn = pop_btns
        .iter()
        .find(|b| find_label_text(b.upcast_ref()).contains("Open"))
        .expect("popover has Open button");
    open_btn.emit_clicked();
    match outbound.borrow().last() {
        Some(Outbound::GuiAction(GuiAction::SurfaceActionPayload {
            surface_id,
            offer,
            action_id,
            row_id,
            aux_id,
            payload,
        })) => {
            assert_eq!(*surface_id, SURFACE_MESSAGE_IMAGES);
            assert_eq!(*offer, SINGLETON_OFFER);
            assert_eq!(action_id, b"open_image");
            assert_eq!(*row_id, 10);
            assert_eq!(*aux_id, MessageImageSurface::Transcript as u64);
            assert_eq!(payload, sha_large.as_bytes());
        }
        other => panic!("expected SurfaceActionPayload open_image, got {other:?}"),
    }
    transcript_pop.popdown();

    // Clicking the same capsule twice opens then toggles the shared preview closed.
    img_capsules[0].emit_clicked();
    settle(&window);
    assert!(transcript_pop.is_visible());
    img_capsules[0].emit_clicked();
    assert!(!transcript_pop.is_visible());

    // Collapsed outbox splits at original spans before flattening blank lines and indentation.
    let mut q_buttons = Vec::new();
    find_buttons(&chat.queue().widget(), &mut q_buttons);
    assert!(
        q_buttons
            .iter()
            .any(|b| b.has_css_class("minga-message-image-capsule")),
        "collapsed outbox preserves inline image capsule after blank line and indentation"
    );
    let q_text = find_label_text(&chat.queue().widget());
    assert!(
        q_text.contains("Compare") && q_text.contains("next") && !q_text.contains("[Image 1]"),
        "collapsed outbox flattens surrounding text while keeping capsule, got: {q_text:?}"
    );

    // ── Async transcript drop conversation-identity & presentation regression ──
    {
        let release_ctx = chat.capture_drop_context();
        let release_target = chat
            .capture_drop_target(None)
            .expect("transcript drop captures release-time composer presentation");
        let release_pres = match &release_target {
            DropTarget::Text(pos) => {
                assert_eq!(pos.window_id, PROMPT_WINDOW_ID);
                assert_ne!(pos.presentation_id, 0);
                pos.presentation_id
            }
            other => {
                panic!(
                    "expected transcript drop target bound to composer presentation, got {other:?}"
                )
            }
        };

        outbound.borrow_mut().clear();
        assert!(chat.finish_pending_drop_paths(
            &release_ctx,
            &[Path::new("/home/user/same_conv.png")],
            release_target.clone(),
        ));
        assert!(matches!(
            outbound.borrow().last(),
            Some(Outbound::GuiAction(GuiAction::DropFiles {
                target: DropTarget::Text(pos),
                ..
            })) if pos.window_id == PROMPT_WINDOW_ID && pos.presentation_id == release_pres
        ));

        outbound.borrow_mut().clear();
        assert!(chat.finish_pending_drop_raw_image(
            &release_ctx,
            "image/png",
            "same_conv.png",
            "",
            &png_small,
            release_target.clone(),
        ));
        assert!(matches!(
            outbound.borrow().last(),
            Some(Outbound::GuiAction(GuiAction::DropImageData {
                target: DropTarget::Text(pos),
                ..
            })) if pos.window_id == PROMPT_WINDOW_ID && pos.presentation_id == release_pres
        ));

        // Switching to a different conversation (epoch 2) rejects stale pending transcript drops.
        stage_split_frame_with_epoch(
            &mut model,
            &mut chrome,
            seq,
            &frappe,
            "Other conversation",
            Vec::new(),
            0,
            1,
            vec![TranscriptMessage {
                id: 20,
                body: MessageBody::Assistant {
                    text: b"Second conversation".to_vec(),
                },
            }],
            None,
            2,
        );
        seq += 1;
        let p_other = Presented {
            committed: model.committed(),
            chrome: &chrome,
        };
        editor_surface.present(p_other);
        agent_surface.present(p_other);
        settle(&window);

        let switched_pres = match chat
            .capture_drop_target(None)
            .expect("switched conversation resolves its own composer presentation")
        {
            DropTarget::Text(pos) => pos.presentation_id,
            other => panic!("expected switched composer presentation, got {other:?}"),
        };
        assert_ne!(
            switched_pres, release_pres,
            "switched conversation must carry a distinct composer presentation id"
        );

        outbound.borrow_mut().clear();
        assert!(
            !chat.finish_pending_drop_paths(
                &release_ctx,
                &[Path::new("/home/user/stale.png")],
                release_target.clone(),
            ),
            "stale async file drop must not attach to a switched conversation"
        );
        assert!(
            !chat.finish_pending_drop_raw_image(
                &release_ctx,
                "image/png",
                "stale.png",
                "",
                &png_small,
                release_target.clone(),
            ),
            "stale async raw image drop must not attach to a switched conversation"
        );
        assert!(outbound.borrow().is_empty());

        // Returning to epoch 1 still rejects the earlier release context.
        stage_split_frame_with_epoch(
            &mut model,
            &mut chrome,
            seq,
            &frappe,
            &prompt_text,
            Vec::new(),
            0,
            1,
            vec![TranscriptMessage {
                id: 10,
                body: MessageBody::User {
                    text: transcript_msg.as_bytes().to_vec(),
                },
            }],
            None,
            1,
        );
        seq += 1;
        let p_back = Presented {
            committed: model.committed(),
            chrome: &chrome,
        };
        editor_surface.present(p_back);
        agent_surface.present(p_back);
        settle(&window);
        outbound.borrow_mut().clear();
        assert!(
            !chat.finish_pending_drop_paths(
                &release_ctx,
                &[Path::new("/home/user/stale_bounce.png")],
                release_target,
            ),
            "bouncing back to the original epoch still rejects an already-superseded release context"
        );
        assert!(outbound.borrow().is_empty());

        // Real `PromptRenderWindow` + `WindowEncoder` `0x80` frames for a single wrapped line (`"aaaabbbbccccddddeeeeffffgggghhhhiii"`, 4x2, unfocused, scrolled to `"eeee"`/`"ffff"`). Both emit `row_type = 0`, `buf_line = 0`, and `cursor_row = 0`; only `accessibility_cursor` distinguishes an off-screen cursor at `{0, 1}` (absent) from an on-screen cursor at `{0, 17}` (`(0, 1)`).
        const REAL_WRAPPED_OFFSCREEN_HEX: &str = "800000015d0a010000000efffe000000000101000006801f6e02000000600000000200100000000000000400000000079a4109000000010000000465656565000100000004c6d0f530344600000000000010000000000000050000000001adda5e000000010000000466666666000100000004c6d0f53034460000000000030000000100040000000200000500000002000006000000020000070000000200000800000050fffe00000000000400020000000000040002000000000004000200000000000000020000000000040002000000000000000200040000000100000004000000090000000001010000000000040002fffe0a00000045fffe0000000000000000000000000000000001000000000000000106801f6e02bca5a2000000010000000000000000000000000000000000000000000000000000000000000c0000001e0000000000000385ffffffffffff0000000c4167656e742070726f6d7074";
        const REAL_WRAPPED_ONSCREEN_HEX: &str = "800000015d0a010000000efffe000000000101000006801f6e02000000600000000200100000000000000400000000079a4109000000010000000465656565000100000004c6d0f530344600000000000010000000000000050000000001adda5e000000010000000466666666000100000004c6d0f53034460000000000030000000100040000000200000500000002000006000000020000070000000200000800000050fffe00000000000400020000000000040002000000000004000200000000000000020000000000040002000000000000000200040000000100000004000000090000000001010000000000040002fffe0a00000045fffe0000000000000000000000000000000001000000000000000106801f6e02bca5a2000000010000000000000000000000000000000000000000000000000000000000000c0000001e00000000000003860000000000010000000c4167656e742070726f6d7074";

        let scrolled_rf = ReferenceFrame::committed(
            1,
            seq,
            0,
            vec![
                Command::GuiTheme(gui_theme_from_roles(&frappe)),
                decode_hex_command(REAL_WRAPPED_OFFSCREEN_HEX),
                Command::GuiTextPresentation(GuiTextPresentation {
                    window_id: PROMPT_WINDOW_ID,
                    presentation_id: 901,
                }),
                Command::GuiAgentChat(GuiAgentChat {
                    sections: vec![
                        AgentChatSection::Header(GuiAgentChatHeader {
                            visible: 1,
                            status: 0,
                        }),
                        AgentChatSection::InputFocused(false),
                        AgentChatSection::Prompt(ChatPrompt {
                            prompt: b"aaaabbbbccccddddeeeeffffgggghhhhiii".to_vec(),
                            cursor_line: 0,
                            cursor_col: 1,
                            vim_mode: 1,
                            visible_rows: 2,
                            line_count: 1,
                        }),
                        AgentChatSection::PromptPresentation(GuiAgentChatPromptPresentation {
                            generation: 901,
                        }),
                    ],
                }),
                Command::GuiAgentTranscript(Transcript {
                    epoch: 1,
                    truncated: false,
                    update: TranscriptUpdate::FullReplace,
                    messages: vec![TranscriptMessage {
                        id: 10,
                        body: MessageBody::User {
                            text: transcript_msg.as_bytes().to_vec(),
                        },
                    }],
                }),
            ],
        );
        seq += 1;
        let minga_reference::FrameEnd::Commit(scrolled_commit) = scrolled_rf.end() else {
            unreachable!()
        };
        let scrolled_frame = Frame {
            begin: scrolled_rf.begin(),
            commands: scrolled_rf.commands(),
            end: FrameEnd::Commit(scrolled_commit),
        };
        let (st_scrolled, staged_scrolled) =
            model.apply_staged(&scrolled_frame, |next, f| chrome.stage(next, f));
        assert!(matches!(st_scrolled, Some(minga_model::Status::Applied(_))));
        chrome = staged_scrolled.expect("scrolled frame staged").chrome;
        let p_scrolled = Presented {
            committed: model.committed(),
            chrome: &chrome,
        };
        agent_surface.present(p_scrolled);
        settle(&window);

        outbound.borrow_mut().clear();
        let offscreen_preview =
            chat.preview_drop_paths(&[Path::new("/home/user/offscreen.png")], None);
        assert!(offscreen_preview.attaches_anything());
        assert!(
            chat.composer().editor_view().drop_caret_rect().is_none(),
            "transcript drag preview must not paint a landing caret when the unfocused wrapped draft is scrolled past its cursor"
        );
        chat.clear_drop_feedback();
        assert!(
            chat.capture_drop_target(None).is_none(),
            "transcript drop target must be None when unfocused wrapped draft is scrolled past its cursor"
        );
        assert!(!chat.commit_drop_paths(&[Path::new("/home/user/offscreen.png")], None));
        assert!(chat.drop_overlay().is_flashing());
        assert!(outbound.borrow().is_empty());

        chat.drop_overlay().clear();
        assert!(!chat.commit_drop_raw_image("image/png", "offscreen.png", "", &png_small, None,));
        assert!(chat.drop_overlay().is_flashing());
        assert!(outbound.borrow().is_empty());

        // Direct drop onto the visible composer still resolves the hovered cell and succeeds.
        assert!(chat.commit_drop_paths(&[Path::new("/home/user/direct.png")], Some((24.0, 8.0))));
        assert!(matches!(
            outbound.borrow().last(),
            Some(Outbound::GuiAction(GuiAction::DropFiles {
                target: DropTarget::Text(pos),
                ..
            })) if pos.window_id == PROMPT_WINDOW_ID && pos.presentation_id == 901
        ));

        // When the same unfocused wrapped draft's cursor lies inside the presented rows (`{0, 17}` -> `(0, 1)`), transcript drops resolve the exact row and UTF-16 offset.
        let onscreen_rf = ReferenceFrame::committed(
            1,
            seq,
            0,
            vec![
                Command::GuiTheme(gui_theme_from_roles(&frappe)),
                decode_hex_command(REAL_WRAPPED_ONSCREEN_HEX),
                Command::GuiTextPresentation(GuiTextPresentation {
                    window_id: PROMPT_WINDOW_ID,
                    presentation_id: 902,
                }),
                Command::GuiAgentChat(GuiAgentChat {
                    sections: vec![
                        AgentChatSection::Header(GuiAgentChatHeader {
                            visible: 1,
                            status: 0,
                        }),
                        AgentChatSection::InputFocused(false),
                        AgentChatSection::Prompt(ChatPrompt {
                            prompt: b"aaaabbbbccccddddeeeeffffgggghhhhiii".to_vec(),
                            cursor_line: 0,
                            cursor_col: 1,
                            vim_mode: 1,
                            visible_rows: 2,
                            line_count: 1,
                        }),
                        AgentChatSection::PromptPresentation(GuiAgentChatPromptPresentation {
                            generation: 902,
                        }),
                    ],
                }),
                Command::GuiAgentTranscript(Transcript {
                    epoch: 1,
                    truncated: false,
                    update: TranscriptUpdate::FullReplace,
                    messages: vec![TranscriptMessage {
                        id: 10,
                        body: MessageBody::User {
                            text: transcript_msg.as_bytes().to_vec(),
                        },
                    }],
                }),
            ],
        );
        seq += 1;
        let minga_reference::FrameEnd::Commit(onscreen_commit) = onscreen_rf.end() else {
            unreachable!()
        };
        let onscreen_frame = Frame {
            begin: onscreen_rf.begin(),
            commands: onscreen_rf.commands(),
            end: FrameEnd::Commit(onscreen_commit),
        };
        let (st_onscreen, staged_onscreen) =
            model.apply_staged(&onscreen_frame, |next, f| chrome.stage(next, f));
        assert!(matches!(st_onscreen, Some(minga_model::Status::Applied(_))));
        chrome = staged_onscreen.expect("onscreen frame staged").chrome;
        let p_onscreen = Presented {
            committed: model.committed(),
            chrome: &chrome,
        };
        agent_surface.present(p_onscreen);
        settle(&window);

        outbound.borrow_mut().clear();
        let unfocused_preview =
            chat.preview_drop_paths(&[Path::new("/home/user/unfocused.png")], None);
        assert!(unfocused_preview.attaches_anything());
        let (caret_x, _caret_y, caret_h) = chat
            .composer()
            .editor_view()
            .drop_caret_rect()
            .expect("unfocused on-screen transcript drag preview must draw the landing caret");
        assert!(
            caret_x > 0.0 && caret_h > 0.0,
            "landing caret must sit at column 1 of row 0 with positive height, got ({caret_x}, {caret_h})"
        );
        chat.clear_drop_feedback();
        assert!(chat.commit_drop_paths(&[Path::new("/home/user/unfocused.png")], None));
        assert!(matches!(
            outbound.borrow().last(),
            Some(Outbound::GuiAction(GuiAction::DropFiles {
                target: DropTarget::Text(pos),
                ..
            })) if pos.window_id == PROMPT_WINDOW_ID
                && pos.presentation_id == 902
                && pos.row_index == 0
                && pos.row_id == 1_152_921_504_606_846_980
                && pos.utf16_offset == 1
        ));

        // Wide characters (CJK) snap pointer preview and release to the same grapheme boundary and never split mid-glyph.
        stage_split_frame_with_epoch(
            &mut model,
            &mut chrome,
            seq,
            &frappe,
            "界x",
            Vec::new(),
            0,
            1,
            vec![TranscriptMessage {
                id: 10,
                body: MessageBody::User {
                    text: transcript_msg.as_bytes().to_vec(),
                },
            }],
            None,
            1,
        );
        seq += 1;
        let p_cjk = Presented {
            committed: model.committed(),
            chrome: &chrome,
        };
        editor_surface.present(p_cjk);
        agent_surface.present(p_cjk);
        settle(&window);

        let composer_view = chat.composer().editor_view();
        let metrics = composer_view.cell_metrics().expect("composer cell metrics");
        let left_x = composer_view
            .snapped_cell_at(0.0, 8.0)
            .1
            .expect("column 0 caret")
            .0;
        let ctx = composer_view.pango_context();
        let font = minga_gtk::editor::FontSpec {
            family: minga_gtk::surface::agent_composer::resolve_interface_font_family(&ctx),
            size_px: f64::from(minga_gtk::style::metrics::TypeStep::Title.px()),
            ..minga_gtk::editor::FontSpec::default()
        };
        let cjk_row = minga_gtk::editor::source::Row {
            row_id: 1,
            content_hash: 1,
            row_type: 0,
            text: std::borrow::Cow::Borrowed("界x"),
            spans: Vec::new(),
            inline_objects: Vec::new(),
        };
        let shaped_cjk =
            minga_gtk::editor::text::shape_row_proportional(&ctx, &font, &metrics, &cjk_row);
        let wide_end_x = left_x + shaped_cjk.x_at_col(2, metrics.cell_w);

        // Left half of 2-column '界': preview paints at column 0 and release attaches at UTF-16 offset 0.
        let left_half_x = left_x + (wide_end_x - left_x) * 0.3;
        outbound.borrow_mut().clear();
        let left_preview =
            chat.preview_drop_paths(&[Path::new("/home/user/cjk.png")], Some((left_half_x, 8.0)));
        assert!(left_preview.attaches_anything());
        let (left_caret_x, _, _) = composer_view
            .drop_caret_rect()
            .expect("left-half wide char preview draws caret");
        assert!(
            (left_caret_x - left_x).abs() < 0.01,
            "left half of wide char must snap caret to col 0 ({left_x}), got {left_caret_x}"
        );
        assert!(
            chat.commit_drop_paths(&[Path::new("/home/user/cjk.png")], Some((left_half_x, 8.0)),)
        );
        assert!(matches!(
            outbound.borrow().last(),
            Some(Outbound::GuiAction(GuiAction::DropFiles {
                target: DropTarget::Text(pos),
                ..
            })) if pos.window_id == PROMPT_WINDOW_ID && pos.utf16_offset == 0
        ));

        // Right half of 2-column '界': preview paints at column 2 and release attaches at UTF-16 offset 1 (after '界').
        let right_half_x = left_x + (wide_end_x - left_x) * 0.7;
        outbound.borrow_mut().clear();
        let right_preview = chat.preview_drop_paths(
            &[Path::new("/home/user/cjk.png")],
            Some((right_half_x, 8.0)),
        );
        assert!(right_preview.attaches_anything());
        let (right_caret_x, _, _) = composer_view
            .drop_caret_rect()
            .expect("right-half wide char preview draws caret");
        assert!(
            (right_caret_x - wide_end_x).abs() < 0.01,
            "right half of wide char must snap caret to col 2 ({wide_end_x}), got {right_caret_x}"
        );
        assert!(chat.commit_drop_paths(
            &[Path::new("/home/user/cjk.png")],
            Some((right_half_x, 8.0)),
        ));
        assert!(matches!(
            outbound.borrow().last(),
            Some(Outbound::GuiAction(GuiAction::DropFiles {
                target: DropTarget::Text(pos),
                ..
            })) if pos.window_id == PROMPT_WINDOW_ID && pos.utf16_offset == 1
        ));
        chat.clear_drop_feedback();

        // Pasting an image captures ConversationDropContext + cursor_text_position and refuses stale target drift.
        let captured_ctx = chat.drop_context_snapshot();
        let captured_pos = chat.composer().cursor_text_position();
        assert!(captured_pos.is_some());
        outbound.borrow_mut().clear();
        assert!(chat.commit_pasted_raw_image(
            &captured_ctx,
            captured_pos.clone(),
            "image/png",
            &png_small
        ));
        assert!(matches!(
            outbound.borrow().last(),
            Some(Outbound::GuiAction(GuiAction::DropImageData { source_label, .. }))
                if source_label == b"clipboard"
        ));

        // Oversized clipboard paste refuses cleanly with warning log and refusal flash without sending DropImageData.
        outbound.borrow_mut().clear();
        let oversized = vec![0x89u8; MAX_DROP_IMAGE_BYTES + 1];
        assert!(!chat.commit_pasted_raw_image(
            &captured_ctx,
            captured_pos.clone(),
            "image/png",
            &oversized
        ));
        assert!(matches!(
            outbound.borrow().last(),
            Some(Outbound::LogMessage(log))
                if log.level == 1 && String::from_utf8_lossy(&log.message).contains("25 MB")
        ));
        assert!(chat.drop_overlay().is_flashing());

        // Switching conversations before the async paste callback completes must reject silently without attaching.
        stage_split_frame_with_epoch(
            &mut model,
            &mut chrome,
            seq,
            &frappe,
            "",
            Vec::new(),
            0,
            1,
            Vec::new(),
            None,
            2,
        );
        seq += 1;
        let p_switched = Presented {
            committed: model.committed(),
            chrome: &chrome,
        };
        editor_surface.present(p_switched);
        agent_surface.present(p_switched);
        settle(&window);
        outbound.borrow_mut().clear();
        assert!(!chat.commit_pasted_raw_image(
            &captured_ctx,
            captured_pos,
            "image/png",
            &png_small
        ));
        assert!(outbound.borrow().is_empty());

        // Real gdk::Clipboard acquisition: PNG offer attaches through acquire_clipboard_paste with source_label "clipboard".
        let clipboard = display.clipboard();
        let png_bytes = glib::Bytes::from(&png_small);
        clipboard
            .set_content(Some(&gdk::ContentProvider::for_bytes(
                "image/png",
                &png_bytes,
            )))
            .expect("sets PNG clipboard offer");
        let fresh_ctx = chat.drop_context_snapshot();
        let fresh_pos = chat.composer().cursor_text_position();
        assert!(fresh_pos.is_some());
        let done = Rc::new(Cell::new(false));
        let done_img = Rc::clone(&done);
        let chat_img = chat.clone();
        outbound.borrow_mut().clear();
        minga_gtk::surface::agent::drop::acquire_clipboard_paste(
            &clipboard,
            |_| panic!("expected image paste, not text"),
            || true,
            move |media_type, bytes| {
                assert!(chat_img.commit_pasted_raw_image(
                    &fresh_ctx,
                    fresh_pos.clone(),
                    media_type,
                    bytes
                ));
                done_img.set(true);
            },
            |err| panic!("unexpected refusal: {err}"),
        );
        wait_until("real GTK clipboard PNG paste completes", || done.get());
        assert!(matches!(
            outbound.borrow().last(),
            Some(Outbound::GuiAction(GuiAction::DropImageData { media_type, source_label, data, .. }))
                if media_type == b"image/png" && source_label == b"clipboard" && data == &png_small
        ));

        // Real gdk::Clipboard plain-text offer falls back to text paste without emitting DropImageData.
        let text_value = "clipboard plain text".to_value();
        clipboard
            .set_content(Some(&gdk::ContentProvider::for_value(&text_value)))
            .expect("sets text clipboard offer");
        let pasted_text = Rc::new(RefCell::new(None::<String>));
        let pasted_text_cb = Rc::clone(&pasted_text);
        outbound.borrow_mut().clear();
        minga_gtk::surface::agent::drop::acquire_clipboard_paste(
            &clipboard,
            move |text| {
                *pasted_text_cb.borrow_mut() = Some(text.to_string());
            },
            || panic!("text offer must not check image eligibility"),
            |_, _| panic!("expected text paste, not image"),
            |err| panic!("unexpected refusal: {err}"),
        );
        wait_until("real GTK clipboard text paste completes", || {
            pasted_text.borrow().is_some()
        });
        assert_eq!(
            pasted_text.borrow().as_deref(),
            Some("clipboard plain text")
        );
        assert!(outbound.borrow().is_empty());

        // AgentHelp open over a focused composer blocks is_composer_paste_target and native image paste acquisition.
        clipboard
            .set_content(Some(&gdk::ContentProvider::for_bytes(
                "image/png",
                &png_bytes,
            )))
            .expect("restores PNG clipboard offer");
        assert!(minga_gtk::surface::agent::drop::is_composer_paste_target(
            &chrome,
            model.committed().conversation().chat(),
        ));
        let rf_help = ReferenceFrame::committed(
            1,
            seq,
            seq - 1,
            vec![Command::GuiAgentHelp(
                minga_wire::hand::gui_agent_help::GuiAgentHelp::Visible(Vec::new()),
            )],
        );
        seq += 1;
        let minga_reference::FrameEnd::Commit(commit_help) = rf_help.end() else {
            unreachable!()
        };
        let help_frame = Frame {
            begin: rf_help.begin(),
            commands: rf_help.commands(),
            end: FrameEnd::Commit(commit_help),
        };
        let (help_status, help_staged) =
            model.apply_staged(&help_frame, |next, f| chrome.stage(next, f));
        assert!(matches!(help_status, Some(minga_model::Status::Applied(_))));
        chrome = help_staged.expect("help frame staged").chrome;
        let _ = seq;
        assert!(!minga_gtk::surface::agent::drop::is_composer_paste_target(
            &chrome,
            model.committed().conversation().chat(),
        ));
        let help_done = Rc::new(Cell::new(false));
        let help_checked = Rc::clone(&help_done);
        outbound.borrow_mut().clear();
        minga_gtk::surface::agent::drop::acquire_clipboard_paste(
            &clipboard,
            |_| panic!("expected no text paste"),
            move || {
                help_checked.set(true);
                false
            },
            |_, _| panic!("AgentHelp open must block clipboard image paste"),
            |err| panic!("unexpected refusal: {err}"),
        );
        wait_until("AgentHelp clipboard guard ran", || help_done.get());
        assert!(outbound.borrow().is_empty());
    }

    // ── Visual PNG captures across ALL THREE bundled themes (AstroDark, Catppuccin Frappé, Catppuccin Latte) ──
    if capture_dir.is_some() {
        for theme_id in ["astrodark", "catppuccin_frappe", "catppuccin_latte"] {
            let roles = themes
                .iter()
                .find(|t| t.id == theme_id)
                .expect("theme exists")
                .roles
                .clone();
            sheet.set_roles(&roles);
            editor_surface.set_theme(EditorTheme::from_roles(&roles));
            agent_surface.set_theme(roles.clone(), EditorTheme::from_roles(&roles));

            // 1) Drag state: split editor + outlined conversation + caption + live caret
            let drag_text = "Here is the bug in the status bar";
            stage_split_frame(
                &mut model,
                &mut chrome,
                seq,
                &roles,
                drag_text,
                Vec::new(),
                8,
                1,
                vec![
                    TranscriptMessage {
                        id: 10,
                        body: MessageBody::User {
                            text: transcript_msg.as_bytes().to_vec(),
                        },
                    },
                    TranscriptMessage {
                        id: 11,
                        body: MessageBody::Assistant {
                            text: b"Drop a screenshot onto the conversation and I will check the layout.".to_vec(),
                        },
                    },
                ],
                None,
            );
            seq += 1;
            let p = Presented {
                committed: model.committed(),
                chrome: &chrome,
            };
            editor_surface.present(p);
            agent_surface.set_pane_metrics(editor_surface.cell_metrics(), editor_surface.grid());
            agent_surface.present(p);
            settle(&window);
            chat.preview_drop_paths(&[Path::new("/home/user/shot.png")], Some((68.0, 8.0)));
            let png = render_png(&window, root.upcast_ref(), None, 980, 560);
            maybe_save(
                capture_dir.as_deref(),
                &format!("5300_drag_{theme_id}.png"),
                &png,
            );
            chat.clear_drop_feedback();

            // 2) Capsules with thumbnails, hover × armed, and sent transcript capsules
            let img1_m = "\u{F02E9} [Image 1]";
            let img2_m = "\u{F02E9} [Image 2]";
            let cap_text = format!("Look at {img1_m} beside {img2_m} here");
            let c1s = char_col(&cap_text, cap_text.find(img1_m).unwrap());
            let c1e = c1s + img1_m.chars().count() as u16;
            let c2s = char_col(&cap_text, cap_text.find(img2_m).unwrap());
            let c2e = c2s + img2_m.chars().count() as u16;
            cache.set_bindings(&GuiInlineObjectAssets {
                window_id: PROMPT_WINDOW_ID,
                entries: vec![
                    InlineObjectAsset {
                        object_id: 1,
                        sha256: sha_large.as_bytes().to_vec(),
                        media_type: b"image/png".to_vec(),
                        byte_size: png_large.len() as u32,
                        filename: b"shot.png".to_vec(),
                    },
                    InlineObjectAsset {
                        object_id: 2,
                        sha256: sha_small.as_bytes().to_vec(),
                        media_type: b"image/png".to_vec(),
                        byte_size: png_small.len() as u32,
                        filename: b"after.png".to_vec(),
                    },
                ],
            });
            stage_split_frame(
                &mut model,
                &mut chrome,
                seq,
                &roles,
                &cap_text,
                vec![
                    InlineObject {
                        start_col: c1s,
                        end_col: c1e,
                        kind: INLINE_OBJECT_IMAGE,
                        object_id: 1,
                        label: img1_m.as_bytes().to_vec(),
                        accessibility_label: b"Image 1, shot.png".to_vec(),
                    },
                    InlineObject {
                        start_col: c2s,
                        end_col: c2e,
                        kind: INLINE_OBJECT_IMAGE,
                        object_id: 2,
                        label: img2_m.as_bytes().to_vec(),
                        accessibility_label: b"Image 2, after.png".to_vec(),
                    },
                ],
                cap_text.chars().count() as u16,
                1,
                vec![
                    TranscriptMessage {
                        id: 10,
                        body: MessageBody::User {
                            text: transcript_msg.as_bytes().to_vec(),
                        },
                    },
                    TranscriptMessage {
                        id: 11,
                        body: MessageBody::Assistant {
                            text: b"Image 1 shows the bar clipping; Image 2 was no longer in the store.".to_vec(),
                        },
                    },
                ],
                None,
            );
            seq += 1;
            let p = Presented {
                committed: model.committed(),
                chrome: &chrome,
            };
            editor_surface.present(p);
            agent_surface.present(p);
            settle(&window);
            chat.composer()
                .editor_view()
                .set_hovered_capsule(Some(HoveredCapsule {
                    row: 0,
                    object_id: 1,
                    kind: CapsuleKind::Image,
                    on_remove: true,
                }));
            let png = render_png(&window, root.upcast_ref(), None, 980, 560);
            maybe_save(
                capture_dir.as_deref(),
                &format!("5300_capsules_{theme_id}.png"),
                &png,
            );
            chat.composer().editor_view().set_hovered_capsule(None);

            // 3) K-focused preview popover anchored cleanly above the composer row
            chat.handle_inline_object_preview(&GuiInlineObjectPreview {
                window_id: PROMPT_WINDOW_ID,
                object_id: 1,
            });
            settle(&window);
            let pop = chat.composer().preview_popover().popover();
            let view = chat.composer().editor_view();
            let marker_rect = view.capsule_bounds(1).expect("marker rect");
            let origin = view
                .compute_point(
                    &root,
                    &graphene::Point::new(marker_rect.x() as f32, marker_rect.y() as f32),
                )
                .unwrap_or_else(|| graphene::Point::new(480.0, 420.0));
            let pop_x = (origin.x() - 20.0).clamp(16.0, (980 - pop.width().max(340) - 16) as f32);
            let pop_y = (origin.y() - pop.height().max(260) as f32 - 6.0).max(16.0);
            let png = render_png(
                &window,
                root.upcast_ref(),
                Some((pop, pop_x, pop_y)),
                980,
                560,
            );
            maybe_save(
                capture_dir.as_deref(),
                &format!("5300_popover_{theme_id}.png"),
                &png,
            );
            chat.composer().dismiss_inline_object_preview();

            // 4) Decode fallback (photo icon for failed WebP beside decoded PNG) + refused file outline
            cache.set_bindings(&GuiInlineObjectAssets {
                window_id: PROMPT_WINDOW_ID,
                entries: vec![
                    InlineObjectAsset {
                        object_id: 1,
                        sha256: sha_bad.as_bytes().to_vec(),
                        media_type: b"image/webp".to_vec(),
                        byte_size: 4096,
                        filename: b"broken.webp".to_vec(),
                    },
                    InlineObjectAsset {
                        object_id: 2,
                        sha256: sha_small.as_bytes().to_vec(),
                        media_type: b"image/png".to_vec(),
                        byte_size: png_small.len() as u32,
                        filename: b"after.png".to_vec(),
                    },
                ],
            });
            settle(&window);
            chat.preview_drop_paths(&[Path::new("/home/user/notes.bmp")], None);
            let png = render_png(&window, root.upcast_ref(), None, 980, 560);
            maybe_save(
                capture_dir.as_deref(),
                &format!("5300_fallback_{theme_id}.png"),
                &png,
            );
            chat.clear_drop_feedback();
        }
    }

    window.close();
}
