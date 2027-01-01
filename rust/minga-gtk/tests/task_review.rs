//! Renders and exercises `TaskReviewSurface` inside a real GTK4 window on a private Xvfb server with Cairo.
//!
//! Covers split placement beside an `EditorSurface` pane (without overlapping source text), multi-file unreviewed + inline diff + kept sections, accept/reject/diff/keep-all/next/prev/talk/close/disclose/select `GuiAction::TaskReviewAction` emission (pointer and keyboard), zero-offer disabled state, empty state (`Nothing to review.` + inline header + next-step rows), conflict/incomplete state, all-decided (`Passt.`) state, `:backdrop` dimming, and PNG captures under `MINGA_CAPTURE_DIR` across `catppuccin_frappe`, `catppuccin_latte`, and `astrodark`.

#[path = "support/xserver.rs"]
mod xserver;

use std::cell::RefCell;
use std::path::Path;
use std::process::Command as ProcessCommand;
use std::rc::Rc;
use std::time::{Duration, Instant};

use gtk::prelude::*;
use gtk::{gdk, glib, graphene};
use gtk4 as gtk;
use minga_gtk::editor::{EditorTheme, PointerEvent};
use minga_gtk::shell::chrome::Chrome;
use minga_gtk::shell::intents::IntentSink;
use minga_gtk::shell::pointer::{PaneOrigin, PointerIntent, ScrollRemainder, translate};
use minga_gtk::shell::source::ModelSource;
use minga_gtk::style::{Stylesheet, bundled_themes};
use minga_gtk::surface::editor::EditorSurface;
use minga_gtk::surface::task_review::{CHROME_FIRST, NO_SELECTION, TaskReviewSurface};
use minga_gtk::surface::{Presented, Surface};
use minga_model::design_tokens::ColorRole;
use minga_model::{Frame, FrameEnd, Model};
use minga_reference::build::{Sections, theme_slots, window_content};
use minga_reference::frame::Frame as ReferenceFrame;
use minga_reference::state::{HiddenRange, Row as RefRow};
use minga_wire::Command;
use minga_wire::generated::enums::{TaskReviewFieldRole, TaskReviewNodeKind};
use minga_wire::generated::messages::{
    GuiFocusOwner, GuiTaskReview, GuiWindowContentGeometry, GuiWindowContentHeader,
    GuiWindowContentScrollPresentation, Rect, TaskReviewField, TaskReviewFold, TaskReviewNode,
};
use minga_wire::hand::gui_theme::GuiTheme;
use minga_wire::outbound::{
    GuiAction, Outbound, ScrollBatch, ScrollDirection, TaskReviewCommand, TaskReviewDecision,
};

const CHILD: &str = "MINGA_TASK_REVIEW_CHILD";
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
        "task_review test failed:\n{}",
        String::from_utf8_lossy(&output.stderr)
    );
    println!("test task_review ... ok");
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

fn button_has_label(btn: &gtk::Button, needle: &str) -> bool {
    let mut labels: Vec<gtk::Label> = Vec::new();
    collect_descendants(btn.upcast_ref(), &mut labels);
    labels.iter().any(|l| l.text().as_str() == needle)
}

fn find_header_button(header_root: &gtk::Widget, label: &str) -> Option<gtk::Button> {
    let matches = |btn: &gtk::Button| {
        if button_has_label(btn, label) {
            return true;
        }
        let prefix = format!("{label} (");
        btn.tooltip_text()
            .is_some_and(|tip| tip.as_str().starts_with(&prefix))
    };
    if let Some(btn) = find_descendant(header_root, matches) {
        return Some(btn);
    }
    let menu_btn: gtk::MenuButton = find_descendant(header_root, |_: &gtk::MenuButton| true)?;
    let pop_child = menu_btn.popover()?.child()?;
    find_descendant(&pop_child, matches)
}

fn field(
    role: TaskReviewFieldRole,
    state: u8,
    action: u8,
    first_byte: u32,
    text: &str,
) -> TaskReviewField {
    TaskReviewField {
        role,
        state,
        action,
        first_byte,
        last_byte: first_byte + text.len() as u32,
        text: text.as_bytes().to_vec(),
    }
}

fn row_fields(specs: &[(TaskReviewFieldRole, u8, u8, &str)]) -> Vec<TaskReviewField> {
    let mut byte = 0u32;
    specs
        .iter()
        .map(|&(role, state, action, text)| {
            let f = field(role, state, action, byte, text);
            byte += text.len() as u32;
            f
        })
        .collect()
}

fn node(
    id: &str,
    parent_id: &str,
    kind: TaskReviewNodeKind,
    line: u32,
    flags: u8,
    specs: &[(TaskReviewFieldRole, u8, u8, &str)],
) -> TaskReviewNode {
    TaskReviewNode {
        id: id.as_bytes().to_vec(),
        parent_id: parent_id.as_bytes().to_vec(),
        kind,
        line,
        flags,
        fields: row_fields(specs),
    }
}

fn build_active_review(offer: u64, generation: u64) -> (GuiTaskReview, Vec<String>) {
    use TaskReviewFieldRole as R;
    use TaskReviewNodeKind as K;

    let nodes = vec![
        node(
            "header",
            "",
            K::Header,
            CHROME_FIRST,
            0,
            &[
                (R::Title, 0, 0, "*minga-review*"),
                (R::Title, 0, 0, " · Fix auth lookup"),
                (R::Meta, 0, 0, " · SPC a r"),
            ],
        ),
        node(
            "actions:primary",
            "header",
            K::Actions,
            CHROME_FIRST + 1,
            0,
            &[
                (R::KeepKey, 0, 4, "y"),
                (R::Action, 0, 4, " Keep"),
                (R::RejectKey, 0, 4, "n"),
                (R::Action, 0, 4, " Reject"),
                (R::Key, 0, 4, "="),
                (R::Action, 0, 4, " Hide diff"),
                (R::Key, 0, 3, "Y"),
                (R::Action, 0, 3, " Keep all"),
                (R::Key, 0, 3, "]h"),
                (R::Action, 0, 3, " Next"),
                (R::Key, 0, 4, "↩"),
                (R::Action, 0, 4, " Go to"),
                (R::Key, 0, 3, "q"),
                (R::Action, 0, 3, " Close"),
            ],
        ),
        node(
            "actions:secondary",
            "header",
            K::Actions,
            CHROME_FIRST + 2,
            0,
            &[
                (R::Key, 0, 3, "[h"),
                (R::Action, 0, 3, " Prev"),
                (R::Key, 0, 3, "Tab"),
                (R::Action, 0, 3, " Talk"),
                (R::Key, 0, 3, ":Minga review"),
                (R::Action, 0, 3, " Quickfix"),
            ],
        ),
        node(
            "task",
            "",
            K::Task,
            CHROME_FIRST + 3,
            0,
            &[
                (R::Plain, 0, 0, "  "),
                (R::State, 6, 0, "● "),
                (
                    R::Title,
                    0,
                    0,
                    "Show the plan limit instead of \"rate limited\"",
                ),
            ],
        ),
        node(
            "summary",
            "task",
            K::Summary,
            CHROME_FIRST + 4,
            0,
            &[
                (R::Meta, 0, 0, "  Done 3 min ago · 3 files"),
                (R::Addition, 0, 0, "+40"),
                (R::Removal, 0, 0, " −12"),
                (R::Meta, 0, 0, " · 2 of 4 changes kept"),
            ],
        ),
        node(
            "sec:unreviewed",
            "task",
            K::Section,
            0,
            0,
            &[
                (R::Section, 0, 0, "Unreviewed · 2 changes"),
                (R::Meta, 0, 0, " / 2 files"),
            ],
        ),
        node(
            "file:chrome",
            "sec:unreviewed",
            K::File,
            1,
            1,
            &[
                (R::Connector, 0, 2, "├─ "),
                (R::File, 0, 0, "lib/minga_editor/session/chrome_state.ex"),
                (R::Plain, 0, 0, "  "),
                (R::Meta, 0, 0, "1"),
            ],
        ),
        node(
            "change:1",
            "file:chrome",
            K::Change,
            2,
            0,
            &[
                (R::Connector, 0, 1, "│  └─ "),
                (R::Position, 0, 1, "L231:1 "),
                (R::Current, 0, 1, "replaced 1 line with 3"),
            ],
        ),
        node(
            "diff:1:hunk",
            "change:1",
            K::Diff,
            3,
            0,
            &[
                (R::Plain, 0, 0, "   "),
                (R::Hunk, 0, 0, "@@ -231,1 +231,3 @@"),
            ],
        ),
        node(
            "diff:1:rem",
            "change:1",
            K::Diff,
            4,
            0,
            &[
                (R::Plain, 0, 0, "   "),
                (R::Removed, 0, 0, "- "),
                (
                    R::DiffCode,
                    0,
                    0,
                    "ws.payload.agent_status |> status_label()",
                ),
            ],
        ),
        node(
            "diff:1:add",
            "change:1",
            K::Diff,
            5,
            0,
            &[
                (R::Plain, 0, 0, "   "),
                (R::Added, 0, 0, "+ "),
                (R::DiffCode, 0, 0, "ws |> payload() |> AgentPresence.of()"),
            ],
        ),
        node(
            "file:usage",
            "sec:unreviewed",
            K::File,
            6,
            3,
            &[
                (R::Connector, 0, 2, "└─ "),
                (R::File, 0, 0, "lib/minga_agent/usage_limit.ex"),
                (R::Plain, 0, 0, "  "),
                (R::Addition, 0, 0, "new · 1"),
            ],
        ),
        node(
            "change:2",
            "file:usage",
            K::Change,
            7,
            0,
            &[
                (R::Connector, 0, 1, "   └─ "),
                (R::Position, 0, 1, "L1:1 "),
                (R::Current, 0, 1, "created · 18 lines"),
            ],
        ),
        node("space:2", "", K::Space, 8, 0, &[]),
        node(
            "sec:kept",
            "task",
            K::Section,
            9,
            1,
            &[(R::Section, 0, 0, "Kept · 2 changes")],
        ),
        node(
            "file:retry",
            "sec:kept",
            K::File,
            10,
            0,
            &[
                (R::Connector, 0, 0, "└─ "),
                (R::File, 0, 0, "lib/minga_agent/retry.ex"),
                (R::Plain, 0, 0, "  "),
                (R::Meta, 0, 0, "2"),
                (R::Meta, 0, 0, " · "),
                (R::Addition, 0, 0, "+6"),
                (R::Removal, 0, 0, " −9"),
            ],
        ),
        node("space:3", "", K::Space, 11, 0, &[]),
        node(
            "hint:0",
            "",
            K::Hint,
            12,
            0,
            &[
                (R::Plain, 0, 0, "  "),
                (
                    R::Meta,
                    0,
                    0,
                    "Kept lines stay marked until your next commit.",
                ),
            ],
        ),
    ];

    let texts: Vec<String> = nodes
        .iter()
        .filter(|n| n.line < CHROME_FIRST)
        .map(|n| {
            n.fields
                .iter()
                .map(|f| String::from_utf8_lossy(&f.text).into_owned())
                .collect::<Vec<_>>()
                .concat()
        })
        .collect();

    let review = GuiTaskReview {
        window_id: 7,
        generation,
        offer,
        selected_line: 2,
        closed_groups: vec![TaskReviewFold { line: 6 }],
        replace_nodes: 1,
        nodes,
    };
    (review, texts)
}

fn build_empty_review(offer: u64, generation: u64) -> GuiTaskReview {
    use TaskReviewFieldRole as R;
    use TaskReviewNodeKind as K;

    let nodes = vec![
        node(
            "header",
            "",
            K::Header,
            CHROME_FIRST,
            0,
            &[
                (R::Title, 0, 0, "*minga-review*"),
                (R::Meta, 0, 0, " · SPC a r"),
            ],
        ),
        node(
            "actions:primary",
            "header",
            K::Actions,
            CHROME_FIRST + 1,
            0,
            &[(R::Key, 0, 3, "q"), (R::Action, 0, 3, " Close")],
        ),
        node(
            "outcome:0",
            "",
            K::Outcome,
            0,
            0,
            &[
                (R::Plain, 0, 0, "  "),
                (R::Title, 0, 0, "Nothing to review."),
            ],
        ),
        node(
            "outcome:1",
            "",
            K::Outcome,
            1,
            0,
            &[
                (R::Plain, 0, 0, "  "),
                (
                    R::Meta,
                    0,
                    0,
                    "Minga's changes appear here when an agent finishes or asks you to look.",
                ),
            ],
        ),
        node("outcome:2", "", K::Outcome, 2, 0, &[]),
        node(
            "empty:0",
            "",
            K::EmptyAction,
            3,
            0,
            &[
                (R::PrimaryKey, 0, 3, "SPC a l"),
                (R::PrimaryAction, 0, 3, " Show agents"),
            ],
        ),
        node(
            "empty:1",
            "",
            K::EmptyAction,
            4,
            0,
            &[
                (R::Key, 0, 3, "SPC a t"),
                (R::Action, 0, 3, " New background agent"),
            ],
        ),
    ];

    GuiTaskReview {
        window_id: 7,
        generation,
        offer,
        selected_line: NO_SELECTION,
        closed_groups: Vec::new(),
        replace_nodes: 1,
        nodes,
    }
}

fn build_conflict_review(offer: u64, generation: u64) -> GuiTaskReview {
    use TaskReviewFieldRole as R;
    use TaskReviewNodeKind as K;

    let nodes = vec![
        node(
            "header",
            "",
            K::Header,
            CHROME_FIRST,
            0,
            &[
                (R::Title, 0, 0, "*minga-review*"),
                (R::Meta, 0, 0, " · SPC a r"),
            ],
        ),
        node(
            "actions:primary",
            "header",
            K::Actions,
            CHROME_FIRST + 1,
            0,
            &[(R::Key, 0, 3, "q"), (R::Action, 0, 3, " Close")],
        ),
        node(
            "task",
            "",
            K::Task,
            CHROME_FIRST + 3,
            0,
            &[
                (R::Plain, 0, 0, "  "),
                (R::State, 6, 0, "● "),
                (R::Title, 0, 0, "Update rate limit retry"),
            ],
        ),
        node(
            "summary",
            "task",
            K::Summary,
            CHROME_FIRST + 4,
            0,
            &[(R::Meta, 0, 0, "  Done 5 min ago · 1 file")],
        ),
        node(
            "outcome:conflict",
            "",
            K::Outcome,
            0,
            0,
            &[
                (R::Plain, 0, 0, "  "),
                (R::Blocked, 0, 0, "Review incomplete"),
            ],
        ),
        node("space:1", "", K::Space, 1, 0, &[]),
        node(
            "sec:unavail",
            "task",
            K::Section,
            2,
            0,
            &[(R::Section, 0, 0, "History unavailable · 1 file")],
        ),
        node(
            "file:unavail",
            "sec:unavail",
            K::File,
            3,
            0,
            &[
                (R::Connector, 0, 0, "─ "),
                (R::File, 0, 0, "lib/minga_agent/conflict.ex"),
            ],
        ),
    ];

    GuiTaskReview {
        window_id: 7,
        generation,
        offer,
        selected_line: NO_SELECTION,
        closed_groups: Vec::new(),
        replace_nodes: 1,
        nodes,
    }
}

fn build_decided_review(offer: u64, generation: u64) -> GuiTaskReview {
    use TaskReviewFieldRole as R;
    use TaskReviewNodeKind as K;

    let nodes = vec![
        node(
            "header",
            "",
            K::Header,
            CHROME_FIRST,
            0,
            &[
                (R::Title, 0, 0, "*minga-review*"),
                (R::Meta, 0, 0, " · SPC a r"),
            ],
        ),
        node(
            "actions:primary",
            "header",
            K::Actions,
            CHROME_FIRST + 1,
            0,
            &[
                (R::Key, 0, 3, "↩"),
                (R::Action, 0, 3, " Reply to Minga"),
                (R::Key, 0, 3, "q"),
                (R::Action, 0, 3, " Close"),
            ],
        ),
        node(
            "task",
            "",
            K::Task,
            CHROME_FIRST + 3,
            0,
            &[
                (R::Plain, 0, 0, "  "),
                (R::State, 6, 0, "● "),
                (
                    R::Title,
                    0,
                    0,
                    "Show the plan limit instead of \"rate limited\"",
                ),
                (R::Done, 0, 0, "Passt."),
            ],
        ),
        node(
            "summary",
            "task",
            K::Summary,
            CHROME_FIRST + 4,
            0,
            &[
                (R::Meta, 0, 0, "  Done 3 min ago · 2 files"),
                (R::Addition, 0, 0, "+6"),
                (R::Removal, 0, 0, " −9"),
                (R::Meta, 0, 0, " · 3 of 4 changes kept"),
                (R::Meta, 0, 0, " · 1 rejected"),
            ],
        ),
        node(
            "sec:kept",
            "task",
            K::Section,
            0,
            1,
            &[(R::Section, 0, 0, "Kept · 3 changes")],
        ),
        node(
            "file:retry",
            "sec:kept",
            K::File,
            1,
            0,
            &[
                (R::Connector, 0, 0, "└─ "),
                (R::File, 0, 0, "lib/minga_agent/retry.ex"),
                (R::Plain, 0, 0, "  "),
                (R::Meta, 0, 0, "3"),
                (R::Addition, 0, 0, " +6"),
                (R::Removal, 0, 0, " −9"),
            ],
        ),
        node(
            "sec:rejected",
            "task",
            K::Section,
            2,
            1,
            &[(R::Section, 0, 0, "Rejected · 1 change")],
        ),
        node(
            "file:usage",
            "sec:rejected",
            K::File,
            3,
            0,
            &[
                (R::Connector, 0, 0, "└─ "),
                (R::File, 0, 0, "lib/minga_agent/usage_limit.ex"),
                (R::Plain, 0, 0, "  "),
                (R::Meta, 0, 0, "rejected"),
            ],
        ),
        node(
            "hint:0",
            "",
            K::Hint,
            4,
            0,
            &[(
                R::Meta,
                0,
                0,
                "Kept lines stay marked until your next commit.",
            )],
        ),
    ];

    GuiTaskReview {
        window_id: 7,
        generation,
        offer,
        selected_line: NO_SELECTION,
        closed_groups: Vec::new(),
        replace_nodes: 1,
        nodes,
    }
}

fn resident_window_command_with_scroll(
    window_id: u16,
    rect: Rect,
    texts: &[String],
    hidden_line: Option<u32>,
    scroll_presentation: Option<GuiWindowContentScrollPresentation>,
) -> Command {
    let rows: Vec<RefRow> = texts
        .iter()
        .enumerate()
        .map(|(i, text)| RefRow {
            row_type: 0,
            row_id: (i + 1) as u64,
            buf_line: i as u32,
            content_hash: (i + 1) as u32,
            source_lines: 1,
            text: text.as_bytes().to_vec(),
            spans: Vec::new(),
            inline_objects: Vec::new(),
        })
        .collect();
    let count = texts.len() as u32;
    let hidden_rows = hidden_line.map(|line| {
        vec![HiddenRange {
            start_row: line + 1,
            row_count: 1,
        }]
    });
    let anchor_top = scroll_presentation.as_ref().map_or(0, |s| s.anchor_top);
    let content_epoch = scroll_presentation
        .as_ref()
        .map_or(1, |s| s.content_epoch.max(1));
    let header = GuiWindowContentHeader {
        window_id,
        flags: 0x04, // resident unwrapped
        content_epoch,
        cursor_row: 0,
        cursor_col: 0,
        cursor_shape: 0,
        scroll_left: 0,
    };
    let sections = Sections {
        geometry: Some(GuiWindowContentGeometry {
            window_id,
            total_rect: rect.clone(),
            content_rect: rect.clone(),
            text_rect: rect.clone(),
            gutter_rect: Rect {
                row: rect.row,
                col: rect.col,
                width: 0,
                height: rect.height,
            },
            clip_rect: rect,
            viewport_top: anchor_top,
            viewport_left: 0,
            viewport_rows: count as u16,
            viewport_cols: 60,
            viewport_total_lines: count,
            viewport_visual_row_offset: 0,
            viewport_total_visual_rows: count,
            line_number_width: 0,
            sign_col_width: 0,
            hit_regions: Vec::new(),
        }),
        scroll_presentation,
        hidden_rows,
        ..Sections::default()
    };
    window_content(Some(&header), Some(&rows), &sections)
}

fn resident_window_command(
    window_id: u16,
    rect: Rect,
    texts: &[String],
    hidden_line: Option<u32>,
) -> Command {
    resident_window_command_with_scroll(window_id, rect, texts, hidden_line, None)
}

fn theme_cmd_for(roles: &minga_gtk::style::RoleColors) -> Command {
    let mut by_slot: std::collections::HashMap<u8, (u8, u8, u8)> = ColorRole::ALL
        .iter()
        .map(|r| {
            let c = roles.get(*r);
            (r.slot(), (c.0, c.1, c.2))
        })
        .collect();
    let s = roles.get(ColorRole::Surface);
    let t = roles.get(ColorRole::Text);
    let f = roles.get(ColorRole::Focus);
    by_slot.insert(0x01, (s.0, s.1, s.2));
    by_slot.insert(0x02, (t.0, t.1, t.2));
    by_slot.insert(0x5B, (f.0, f.1, f.2));
    let slots = theme_slots(1)
        .into_iter()
        .map(|mut slot| {
            if let Some(&(r, g, b)) = by_slot.get(&slot.slot_id) {
                slot.r = r;
                slot.g = g;
                slot.b = b;
            }
            slot
        })
        .collect();
    Command::GuiTheme(GuiTheme { slots })
}

fn apply_frame(
    model: &mut Model,
    chrome: &mut Chrome,
    seq: u32,
    base_seq: u32,
    commands: Vec<Command>,
) {
    let rf = ReferenceFrame::committed(1, seq, base_seq, commands);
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
        "frame seq={seq} rejected: status={status:?}"
    );
    *chrome = staged.expect("frame staged").chrome;
}

fn child() {
    gtk::init().expect("gtk init");

    let capture_dir = std::env::var_os(CAPTURE_ENV).map(std::path::PathBuf::from);
    let themes = bundled_themes().expect("bundled themes load");
    let frappe = themes
        .iter()
        .find(|t| t.id == "catppuccin_frappe")
        .expect("catppuccin_frappe");
    let latte = themes
        .iter()
        .find(|t| t.id == "catppuccin_latte")
        .expect("catppuccin_latte");
    let astrodark = themes
        .iter()
        .find(|t| t.id == "astrodark")
        .expect("astrodark");

    let display = gdk::Display::default().expect("display");
    let sheet = Stylesheet::install(&display, &frappe.roles);

    let sent: Rc<RefCell<Vec<Outbound>>> = Rc::new(RefCell::new(Vec::new()));
    let log = Rc::clone(&sent);
    let sink = IntentSink::new(move |msg| {
        log.borrow_mut().push(msg.clone());
        true
    });

    let editor = EditorSurface::new(sink.clone());
    editor.set_theme(EditorTheme::from_roles(&frappe.roles));

    let review_surface = Rc::new(TaskReviewSurface::new(sink.clone()));
    review_surface.set_theme(frappe.roles.clone());

    let overlay = gtk::Overlay::builder().hexpand(true).vexpand(true).build();
    overlay.set_child(Some(&editor.widget()));
    let review_widget = review_surface.widget();
    review_widget.set_halign(gtk::Align::Fill);
    review_widget.set_valign(gtk::Align::Fill);
    overlay.add_overlay(&review_widget);

    let window = gtk::Window::builder()
        .default_width(1120)
        .default_height(640)
        .build();
    window.set_child(Some(&overlay));
    window.present();
    settle(&window);

    let metrics = editor.cell_metrics();
    let grid = editor.grid().expect("editor grid");
    review_surface.set_pane_metrics(metrics, Some(grid));

    let left_cols = 60u16.min(grid.cols / 2);
    let right_col = left_cols + 1;
    let right_cols = grid.cols.saturating_sub(right_col).max(10);

    let source_texts = vec![
        "defmodule MingaEditor.Session.ChromeState do".to_string(),
        "  def workspace_payload(ws), do: ws.payload".to_string(),
        "  def status_label(ws) do".to_string(),
        "    ws |> payload() |> AgentPresence.of()".to_string(),
        "  end".to_string(),
        "end".to_string(),
    ];
    let (active_review, review_texts) = build_active_review(101, 1);

    let mut model = Model::new();
    let mut chrome = Chrome::default();
    let present_both = |model: &Model, chrome: &Chrome| {
        let p = Presented {
            committed: model.committed(),
            chrome,
        };
        editor.present(p);
        review_surface.present(p);
    };

    apply_frame(
        &mut model,
        &mut chrome,
        1,
        0,
        vec![
            theme_cmd_for(&frappe.roles),
            resident_window_command(
                1,
                Rect {
                    row: 0,
                    col: right_col,
                    width: right_cols,
                    height: grid.rows,
                },
                &source_texts,
                None,
            ),
            resident_window_command(
                7,
                Rect {
                    row: 0,
                    col: 0,
                    width: left_cols,
                    height: grid.rows,
                },
                &review_texts,
                Some(6),
            ),
            Command::GuiFocusOwner(GuiFocusOwner {
                responder: 0,
                surface: 0,
                window_id: 7,
                generation: 1,
            }),
            Command::GuiTaskReview(active_review.clone()),
        ],
    );
    present_both(&model, &chrome);

    let png_frappe = render_png(&window, &overlay.clone().upcast(), 1120, 640);
    maybe_save(
        capture_dir.as_deref(),
        "task-review-active-catppuccin_frappe.png",
        &png_frappe,
    );

    // Verify split bounds do not overlap the right editor pane: hit-test inside left sidebar vs right pane.
    let split_x = f64::from(left_cols) * metrics.cell_w;
    assert!(review_widget.contains(20.0, 20.0));
    assert!(
        !review_widget.contains(split_x + 40.0, 20.0),
        "TaskReviewFrame must not intercept hits over the right-hand editor pane"
    );
    assert!(review_surface.is_open());
    assert!(review_surface.last_fit().is_some());
    assert!(sent.borrow().iter().any(|m| matches!(
        m,
        Outbound::GuiAction(GuiAction::TaskReviewAction {
            window_id: 7,
            generation: 1,
            command: TaskReviewCommand::Fit { .. },
        })
    )));
    sent.borrow_mut().clear();

    // Verify Direction A header rail, summary card, decision pills, overflow menu, and body rows.
    let header_root: gtk::Widget = review_surface.header_widget().clone().upcast();
    let body_root: gtk::Widget = review_surface.body_widget().clone().upcast();
    assert!(
        find_descendant(&header_root, |l: &gtk::Label| l.text().as_str() == "Review").is_some(),
        "32 px header rail must show Review title"
    );
    assert!(
        find_descendant(&header_root, |l: &gtk::Label| l.text().as_str()
            == "Completed task")
        .is_some(),
        "Summary card must show Completed task kicker"
    );
    assert!(
        find_descendant(&header_root, |l: &gtk::Label| l.text().as_str()
            == "2 of 4 decided")
        .is_some(),
        "Summary card must show decided count"
    );
    assert!(
        find_descendant(&body_root, |w: &gtk::Box| w
            .has_css_class("minga-review-diff-box"))
        .is_some(),
        "Contiguous diff rows must be grouped inside a recessed diff box"
    );
    assert!(
        find_descendant(&body_root, |l: &gtk::Label| l.text().as_str() == "new").is_some(),
        "New files must show the green new badge"
    );
    assert!(
        find_descendant(&body_root, |l: &gtk::Label| l.text().as_str() == "current").is_some(),
        "Selected hunk row must show current badge"
    );

    let keep_btn = find_descendant(&header_root, |b: &gtk::Button| button_has_label(b, "Keep"))
        .expect("Keep button");
    let reject_btn = find_descendant(&header_root, |b: &gtk::Button| {
        button_has_label(b, "Reject")
    })
    .expect("Reject button");
    let diff_btn = find_header_button(&header_root, "Hide diff").expect("Hide diff button");
    let keep_all_btn = find_header_button(&header_root, "Keep all").expect("Keep all button");
    let close_btn = find_header_button(&header_root, "Close").expect("Close button");

    assert!(keep_btn.is_sensitive());
    assert!(reject_btn.is_sensitive());
    assert!(diff_btn.is_sensitive());
    assert!(keep_all_btn.is_sensitive());
    assert!(close_btn.is_sensitive());

    keep_btn.emit_clicked();
    reject_btn.emit_clicked();
    diff_btn.emit_clicked();
    keep_all_btn.emit_clicked();
    close_btn.emit_clicked();

    let overflow_btn: gtk::MenuButton =
        find_descendant(&header_root, |_: &gtk::MenuButton| true).expect("overflow menu button");
    let overflow_pop = overflow_btn.popover().expect("overflow popover");
    let pop_child = overflow_pop.child().expect("popover child");
    let expand_all_btn = find_descendant(&pop_child, |b: &gtk::Button| {
        button_has_label(b, "Expand all files")
    })
    .expect("Expand all files button");
    let collapse_settled_btn = find_descendant(&pop_child, |b: &gtk::Button| {
        button_has_label(b, "Collapse settled")
    })
    .expect("Collapse settled button");
    let open_session_btn = find_descendant(&pop_child, |b: &gtk::Button| {
        button_has_label(b, "Open source session")
    })
    .expect("Open source session button");
    let reject_remaining_btn = find_descendant(&pop_child, |b: &gtk::Button| {
        button_has_label(b, "Reject remaining (2)")
    })
    .expect("Reject remaining (2) button");
    assert!(reject_remaining_btn.is_sensitive());

    expand_all_btn.emit_clicked();
    collapse_settled_btn.emit_clicked();
    open_session_btn.emit_clicked();
    reject_remaining_btn.emit_clicked();

    let disclose_btn = find_descendant(&body_root, |b: &gtk::Button| {
        b.has_css_class("minga-review-row-btn")
            && b.first_child()
                .and_then(|c| c.first_child())
                .is_some_and(|w| w.is::<gtk::DrawingArea>())
    })
    .expect("file disclosure button");
    disclose_btn.emit_clicked();

    let change_btn = find_descendant(&body_root, |b: &gtk::Button| button_has_label(b, "L231:1 "))
        .expect("change select button");
    change_btn.emit_clicked();

    let press_fields: Vec<(u32, u16)> = sent
        .borrow()
        .iter()
        .filter_map(|m| match m {
            Outbound::GuiAction(GuiAction::TaskReviewAction {
                window_id: 7,
                generation: 1,
                command:
                    TaskReviewCommand::Press {
                        offer: 101,
                        line,
                        field_index,
                    },
            }) => Some((*line, *field_index)),
            _ => None,
        })
        .collect();
    assert_eq!(
        press_fields,
        vec![
            (CHROME_FIRST + 1, 0),  // Keep
            (CHROME_FIRST + 1, 2),  // Reject
            (CHROME_FIRST + 1, 4),  // Hide diff
            (CHROME_FIRST + 1, 6),  // Keep all
            (CHROME_FIRST + 1, 12), // Close
            (1, 0),                 // Disclose file
            (2, 1),                 // Select change
        ]
    );
    let executed_cmds: Vec<String> = sent
        .borrow()
        .iter()
        .filter_map(|m| match m {
            Outbound::GuiAction(GuiAction::ExecuteCommand { name }) => {
                Some(String::from_utf8_lossy(name).into_owned())
            }
            _ => None,
        })
        .collect();
    assert_eq!(
        executed_cmds,
        vec![
            "task_review_expand_all",
            "task_review_collapse_settled",
            "task_review_conversation",
            "task_review_reject_all",
        ]
    );
    sent.borrow_mut().clear();

    // Keyboard decision checks (`y`, `n`, `Y`).
    assert!(review_surface.accepts_keyboard_decision(7));
    assert!(review_surface.decide_key('y', 0));
    assert!(review_surface.decide_key('n', 0));
    assert!(review_surface.decide_key('Y', 0x01));
    assert!(!review_surface.decide_key('q', 0));
    let decisions: Vec<TaskReviewDecision> = sent
        .borrow()
        .iter()
        .filter_map(|m| match m {
            Outbound::GuiAction(GuiAction::TaskReviewAction {
                window_id: 7,
                generation: 1,
                command:
                    TaskReviewCommand::Decision {
                        offer: 101,
                        decision,
                    },
            }) => Some(*decision),
            _ => None,
        })
        .collect();
    assert_eq!(
        decisions,
        vec![
            TaskReviewDecision::Keep,
            TaskReviewDecision::Reject,
            TaskReviewDecision::KeepAll,
        ]
    );
    sent.borrow_mut().clear();

    // Theme captures for astrodark and catppuccin_latte.
    let mut seq = 2u32;
    for (theme_name, bundle) in [("astrodark", astrodark), ("catppuccin_latte", latte)] {
        sheet.set_roles(&bundle.roles);
        editor.set_theme(EditorTheme::from_roles(&bundle.roles));
        apply_frame(
            &mut model,
            &mut chrome,
            seq,
            0,
            vec![
                theme_cmd_for(&bundle.roles),
                resident_window_command(
                    1,
                    Rect {
                        row: 0,
                        col: right_col,
                        width: right_cols,
                        height: grid.rows,
                    },
                    &source_texts,
                    None,
                ),
                resident_window_command(
                    7,
                    Rect {
                        row: 0,
                        col: 0,
                        width: left_cols,
                        height: grid.rows,
                    },
                    &review_texts,
                    Some(6),
                ),
                Command::GuiFocusOwner(GuiFocusOwner {
                    responder: 0,
                    surface: 0,
                    window_id: 7,
                    generation: 1,
                }),
                Command::GuiTaskReview(active_review.clone()),
            ],
        );
        seq += 1;
        present_both(&model, &chrome);
        let png = render_png(&window, &overlay.clone().upcast(), 1120, 640);
        maybe_save(
            capture_dir.as_deref(),
            &format!("task-review-active-{theme_name}.png"),
            &png,
        );
    }

    // Back to catppuccin_frappe for remaining states + backdrop.
    sheet.set_roles(&frappe.roles);
    editor.set_theme(EditorTheme::from_roles(&frappe.roles));

    // Unfocused / backdrop capture (delta retaining nodes while setting offer == 0 and moving focus to editor window 1).
    apply_frame(
        &mut model,
        &mut chrome,
        seq,
        seq - 1,
        vec![
            Command::GuiFocusOwner(GuiFocusOwner {
                responder: 0,
                surface: 0,
                window_id: 1,
                generation: 1,
            }),
            Command::GuiTaskReview(GuiTaskReview {
                offer: 0,
                replace_nodes: 0,
                nodes: Vec::new(),
                ..active_review.clone()
            }),
        ],
    );
    seq += 1;
    present_both(&model, &chrome);
    // With offer == 0, decision buttons are disabled and keyboard `y` is consumed without emitting Decision.
    let keep_disabled =
        find_descendant(&header_root, |b: &gtk::Button| button_has_label(b, "Keep"))
            .expect("Keep button when offer=0");
    assert!(!keep_disabled.is_sensitive());
    let close_enabled =
        find_header_button(&header_root, "Close").expect("Close button when offer=0");
    assert!(close_enabled.is_sensitive());
    assert!(review_surface.decide_key('y', 0));
    assert!(sent.borrow().is_empty());

    // Simulate GTK :backdrop state by opening a small unfocused helper window or setting StateFlags::BACKDROP.
    review_surface
        .pane_widget()
        .set_state_flags(gtk::StateFlags::BACKDROP, false);
    let png_backdrop = render_png(&window, &overlay.clone().upcast(), 1120, 640);
    maybe_save(
        capture_dir.as_deref(),
        "task-review-backdrop-catppuccin_frappe.png",
        &png_backdrop,
    );
    review_surface
        .pane_widget()
        .unset_state_flags(gtk::StateFlags::BACKDROP);

    // Empty state (`Nothing to review.` + inline header + EmptyAction buttons).
    let empty_review = build_empty_review(201, 2);
    let empty_texts: Vec<String> = empty_review
        .nodes
        .iter()
        .filter(|n| n.line < CHROME_FIRST)
        .map(|n| {
            n.fields
                .iter()
                .map(|f| String::from_utf8_lossy(&f.text).into_owned())
                .collect::<Vec<_>>()
                .concat()
        })
        .collect();
    apply_frame(
        &mut model,
        &mut chrome,
        seq,
        0,
        vec![
            theme_cmd_for(&frappe.roles),
            resident_window_command(
                1,
                Rect {
                    row: 0,
                    col: right_col,
                    width: right_cols,
                    height: grid.rows,
                },
                &source_texts,
                None,
            ),
            resident_window_command(
                7,
                Rect {
                    row: 0,
                    col: 0,
                    width: left_cols,
                    height: grid.rows,
                },
                &empty_texts,
                None,
            ),
            Command::GuiFocusOwner(GuiFocusOwner {
                responder: 0,
                surface: 0,
                window_id: 7,
                generation: 2,
            }),
            Command::GuiTaskReview(empty_review),
        ],
    );
    seq += 1;
    present_both(&model, &chrome);
    let png_empty = render_png(&window, &overlay.clone().upcast(), 1120, 640);
    maybe_save(
        capture_dir.as_deref(),
        "task-review-empty-catppuccin_frappe.png",
        &png_empty,
    );

    assert!(!review_surface.accepts_keyboard_decision(7));
    assert!(
        find_descendant(&header_root, |_: &gtk::MenuButton| true).is_none(),
        "Overflow menu must be hidden on empty review"
    );
    let show_agents_btn = find_descendant(&body_root, |b: &gtk::Button| {
        button_has_label(b, "Show agents")
    })
    .expect("Show agents button");
    sent.borrow_mut().clear();
    show_agents_btn.emit_clicked();
    assert!(matches!(
        sent.borrow().as_slice(),
        [Outbound::GuiAction(GuiAction::TaskReviewAction {
            window_id: 7,
            generation: 2,
            command: TaskReviewCommand::Press {
                offer: 201,
                line: 3,
                field_index: 0
            },
        })]
    ));
    sent.borrow_mut().clear();

    // Conflict / incomplete state (`Review incomplete`).
    let conflict_review = build_conflict_review(202, 3);
    let conflict_texts: Vec<String> = conflict_review
        .nodes
        .iter()
        .filter(|n| n.line < CHROME_FIRST)
        .map(|n| {
            n.fields
                .iter()
                .map(|f| String::from_utf8_lossy(&f.text).into_owned())
                .collect::<Vec<_>>()
                .concat()
        })
        .collect();
    apply_frame(
        &mut model,
        &mut chrome,
        seq,
        0,
        vec![
            theme_cmd_for(&frappe.roles),
            resident_window_command(
                1,
                Rect {
                    row: 0,
                    col: right_col,
                    width: right_cols,
                    height: grid.rows,
                },
                &source_texts,
                None,
            ),
            resident_window_command(
                7,
                Rect {
                    row: 0,
                    col: 0,
                    width: left_cols,
                    height: grid.rows,
                },
                &conflict_texts,
                None,
            ),
            Command::GuiTaskReview(conflict_review),
        ],
    );
    seq += 1;
    present_both(&model, &chrome);
    let png_conflict = render_png(&window, &overlay.clone().upcast(), 1120, 640);
    maybe_save(
        capture_dir.as_deref(),
        "task-review-conflict-catppuccin_frappe.png",
        &png_conflict,
    );
    assert!(
        find_descendant(&body_root, |l: &gtk::Label| l.text().as_str()
            == "Review incomplete")
        .is_some()
    );

    // All-decided (`Passt. · All changes reviewed` inside Summary Card).
    let decided_review = build_decided_review(203, 4);
    let decided_texts: Vec<String> = decided_review
        .nodes
        .iter()
        .filter(|n| n.line < CHROME_FIRST)
        .map(|n| {
            n.fields
                .iter()
                .map(|f| String::from_utf8_lossy(&f.text).into_owned())
                .collect::<Vec<_>>()
                .concat()
        })
        .collect();
    apply_frame(
        &mut model,
        &mut chrome,
        seq,
        0,
        vec![
            theme_cmd_for(&frappe.roles),
            resident_window_command(
                1,
                Rect {
                    row: 0,
                    col: right_col,
                    width: right_cols,
                    height: grid.rows,
                },
                &source_texts,
                None,
            ),
            resident_window_command(
                7,
                Rect {
                    row: 0,
                    col: 0,
                    width: left_cols,
                    height: grid.rows,
                },
                &decided_texts,
                None,
            ),
            Command::GuiTaskReview(decided_review),
        ],
    );
    seq += 1;
    present_both(&model, &chrome);
    let png_decided = render_png(&window, &overlay.clone().upcast(), 1120, 640);
    maybe_save(
        capture_dir.as_deref(),
        "task-review-decided-catppuccin_frappe.png",
        &png_decided,
    );
    assert!(
        find_descendant(&header_root, |l: &gtk::Label| l.text().as_str()
            == "Passt. \u{00B7} All changes reviewed")
        .is_some()
    );
    assert!(
        find_descendant(&body_root, |l: &gtk::Label| l.text().as_str() == "kept").is_none(),
        "Settled file rows must strip redundant kept status text"
    );
    let settled_overflow: gtk::MenuButton =
        find_descendant(&header_root, |_: &gtk::MenuButton| true).expect("decided overflow menu");
    let settled_pop = settled_overflow
        .popover()
        .and_then(|p| p.child())
        .expect("decided popover child");
    let reject_zero = find_descendant(&settled_pop, |b: &gtk::Button| {
        button_has_label(b, "Reject remaining (0)")
    })
    .expect("Reject remaining (0)");
    assert!(
        !reject_zero.is_sensitive(),
        "Reject remaining (0) must be disabled when all changes are decided"
    );

    // Focus switches from TaskReview (window 7) to an editor pane (window 1) while TaskReview stays open.
    apply_frame(
        &mut model,
        &mut chrome,
        seq,
        seq - 1,
        vec![Command::GuiFocusOwner(GuiFocusOwner {
            responder: 0,
            surface: 0,
            window_id: 7,
            generation: 2,
        })],
    );
    seq += 1;
    present_both(&model, &chrome);
    settle(&window);
    assert!(
        review_surface.pane_widget().has_focus(),
        "TaskReview pane must hold GTK focus when BEAM focuses its window"
    );

    apply_frame(
        &mut model,
        &mut chrome,
        seq,
        seq - 1,
        vec![Command::GuiFocusOwner(GuiFocusOwner {
            responder: 0,
            surface: 0,
            window_id: 1,
            generation: 3,
        })],
    );
    seq += 1;
    present_both(&model, &chrome);
    settle(&window);
    assert!(
        editor
            .active_view()
            .expect("active editor view")
            .has_focus(),
        "EditorView must reclaim GTK focus when BEAM switches focus from TaskReview to an editor pane"
    );
    assert!(
        !review_surface.pane_widget().has_focus(),
        "TaskReview must yield GTK focus when focus moves to an editor pane"
    );

    // Focus returns to TaskReview, then TaskReview closes (`generation == 0`): active EditorView must reclaim focus.
    apply_frame(
        &mut model,
        &mut chrome,
        seq,
        seq - 1,
        vec![Command::GuiFocusOwner(GuiFocusOwner {
            responder: 0,
            surface: 0,
            window_id: 7,
            generation: 4,
        })],
    );
    seq += 1;
    present_both(&model, &chrome);
    settle(&window);
    assert!(review_surface.pane_widget().has_focus());

    // Closing (`generation == 0`) hides the review surface and returns GTK focus to the active EditorView.
    apply_frame(
        &mut model,
        &mut chrome,
        seq,
        0,
        vec![
            theme_cmd_for(&frappe.roles),
            resident_window_command(
                1,
                Rect {
                    row: 0,
                    col: 0,
                    width: grid.cols,
                    height: grid.rows,
                },
                &source_texts,
                None,
            ),
            Command::GuiFocusOwner(GuiFocusOwner {
                responder: 0,
                surface: 0,
                window_id: 1,
                generation: 5,
            }),
            Command::GuiTaskReview(GuiTaskReview {
                window_id: 0,
                generation: 0,
                offer: 0,
                selected_line: NO_SELECTION,
                closed_groups: Vec::new(),
                replace_nodes: 1,
                nodes: Vec::new(),
            }),
        ],
    );
    present_both(&model, &chrome);
    settle(&window);
    assert!(!review_surface.is_open());
    assert!(
        editor
            .active_view()
            .expect("active editor view")
            .has_focus(),
        "EditorView must reclaim GTK focus when TaskReview closes"
    );

    verify_task_review_wheel_scroll(
        &window,
        &editor,
        &review_surface,
        &sent,
        &frappe.roles,
        grid.cols,
        grid.rows,
        left_cols,
        right_col,
        right_cols,
        &source_texts,
        seq + 1,
    );

    verify_editor_wheel_scroll(
        &window,
        &editor,
        &sent,
        &frappe.roles,
        Rect {
            row: 0,
            col: 0,
            width: grid.cols,
            height: grid.rows,
        },
    );

    verify_task_review_skips_unchanged_rebuilds(
        &window,
        &editor,
        &review_surface,
        &sent,
        &frappe.roles,
        &latte.roles,
        grid.cols,
        grid.rows,
        left_cols,
        right_col,
        right_cols,
        &source_texts,
    );

    window.destroy();
}

fn scroll_controller(widget: &impl IsA<gtk::Widget>) -> gtk::EventControllerScroll {
    let controllers = widget.observe_controllers();
    (0..controllers.n_items())
        .filter_map(|idx| {
            controllers
                .item(idx)
                .and_then(|obj| obj.downcast::<gtk::EventControllerScroll>().ok())
        })
        .next()
        .expect("pane has a scroll controller")
}

fn verify_editor_wheel_scroll(
    window: &gtk::Window,
    editor: &Rc<EditorSurface>,
    sent: &RefCell<Vec<Outbound>>,
    roles: &minga_gtk::style::RoleColors,
    rect: Rect,
) {
    let texts: Vec<_> = (0..100).map(|row| format!("Scroll row {row}")).collect();
    let scroll_frame = |top, ack| {
        resident_window_command_with_scroll(
            1,
            rect.clone(),
            &texts,
            None,
            Some(GuiWindowContentScrollPresentation {
                window_id: 1,
                anchor_top: top,
                visible_start_line: top,
                visible_end_line: top + u32::from(rect.height),
                overscan_end_line: texts.len() as u32,
                content_epoch: 1,
                layout_generation: 1,
                scroll_ack: ack,
                ..Default::default()
            }),
        )
    };

    let mut model = Model::new();
    let mut chrome = Chrome::default();
    let present = |model: &Model, chrome: &Chrome| {
        editor.present(Presented {
            committed: model.committed(),
            chrome,
        });
        settle(window);
    };
    apply_frame(
        &mut model,
        &mut chrome,
        1,
        0,
        vec![
            theme_cmd_for(roles),
            scroll_frame(10, 0),
            Command::GuiFocusOwner(GuiFocusOwner {
                window_id: 1,
                generation: 1,
                ..Default::default()
            }),
        ],
    );
    present(&model, &chrome);
    let view = editor.active_view().expect("editor pane is visible");
    let controller = scroll_controller(&view);
    let first_line = || view.accessible_text().0.lines().next().unwrap().to_owned();
    assert_eq!(first_line(), "Scroll row 10");

    let source = ModelSource::new(model.committed().window(1).unwrap(), chrome.window(1));
    let metrics = view.cell_metrics().expect("editor pane has cell metrics");
    for rows in [-1, 1] {
        let trackpad = PointerEvent::Scroll {
            dx: 0.0,
            dy: f64::from(rows) * metrics.pitch * 0.75,
            unit: gdk::ScrollUnit::Surface,
            pitch: metrics.pitch,
            cell_w: metrics.cell_w,
        };
        let mut remainder = ScrollRemainder::default();
        let mut translate = || translate(&trackpad, &source, PaneOrigin::default(), &mut remainder);
        assert!(translate().is_empty(), "the first event is less than a row");
        assert_eq!(
            translate(),
            vec![PointerIntent::Scroll { window_id: 1, rows }]
        );
    }

    for (frame, dy, direction, delta, top, expected) in [
        (2, -1.0, ScrollDirection::Up, -3, 7, "Scroll row 7"),
        (3, 1.0, ScrollDirection::Down, 3, 10, "Scroll row 10"),
    ] {
        sent.borrow_mut().clear();
        assert!(controller.emit_by_name::<bool>("scroll", &[&0.0_f64, &dy]));
        settle(window);
        assert_eq!(first_line(), expected, "before BEAM ack");
        let ack = sent
            .borrow()
            .iter()
            .find_map(|event| match event {
                Outbound::ScrollBatch(batch) => {
                    assert_eq!(batch.window_id, 1);
                    assert_eq!(batch.direction, direction);
                    assert_eq!(batch.delta_rows, delta);
                    assert_eq!(batch.anchor_line, top);
                    Some(batch.seq)
                }
                _ => None,
            })
            .expect("the wheel emits a scroll batch");
        apply_frame(
            &mut model,
            &mut chrome,
            frame,
            frame - 1,
            vec![scroll_frame(top, ack)],
        );
        present(&model, &chrome);
        assert_eq!(first_line(), expected, "after BEAM ack");
    }
}

#[allow(clippy::too_many_arguments)]
fn verify_task_review_wheel_scroll(
    window: &gtk::Window,
    editor: &Rc<EditorSurface>,
    review_surface: &Rc<TaskReviewSurface>,
    sent: &Rc<RefCell<Vec<Outbound>>>,
    roles: &minga_gtk::style::RoleColors,
    grid_cols: u16,
    grid_rows: u16,
    left_cols: u16,
    right_col: u16,
    right_cols: u16,
    source_texts: &[String],
    mut seq: u32,
) {
    let settled_review = build_decided_review(202, 2);
    let settled_texts: Vec<String> = settled_review
        .nodes
        .iter()
        .filter(|n| n.line < CHROME_FIRST)
        .map(|n| {
            n.fields
                .iter()
                .map(|f| String::from_utf8_lossy(&f.text).into_owned())
                .collect::<Vec<_>>()
                .concat()
        })
        .collect();
    let mut model = Model::new();
    let mut chrome = Chrome::default();
    let present_both = |model: &Model, chrome: &Chrome| {
        let p = Presented {
            committed: model.committed(),
            chrome,
        };
        editor.present(p);
        review_surface.present(p);
    };

    let review_rect = Rect {
        row: 0,
        col: 0,
        width: left_cols,
        height: grid_rows,
    };
    let source_rect = Rect {
        row: 0,
        col: right_col,
        width: right_cols,
        height: grid_rows,
    };
    let initial_scroll = GuiWindowContentScrollPresentation {
        window_id: 7,
        flags: 0,
        anchor_top: 0,
        anchor_left: 0,
        anchor_visual_row_offset: 0,
        visible_start_line: 0,
        visible_end_line: settled_texts.len() as u32,
        overscan_start_line: 0,
        overscan_end_line: settled_texts.len() as u32,
        content_epoch: 19,
        layout_generation: 1,
        scroll_seq: 0,
        horizontal_pan_ack: 0,
        horizontal_pan_limit: 0,
        scroll_ack: 0,
        authoritative_scroll_seq: 4,
        fold_generation: 3,
        buffer_sequence: 12,
    };

    apply_frame(
        &mut model,
        &mut chrome,
        seq,
        0,
        vec![
            theme_cmd_for(roles),
            resident_window_command(1, source_rect.clone(), source_texts, None),
            resident_window_command_with_scroll(
                7,
                review_rect.clone(),
                &settled_texts,
                None,
                Some(initial_scroll),
            ),
            Command::GuiFocusOwner(GuiFocusOwner {
                responder: 0,
                surface: 0,
                window_id: 7,
                generation: 6,
            }),
            Command::GuiTaskReview(settled_review.clone()),
        ],
    );
    seq += 1;
    present_both(&model, &chrome);
    settle(window);

    let body_root: gtk::Widget = review_surface.body_widget().clone().upcast();
    assert!(
        find_descendant(&body_root, |l: &gtk::Label| l.text().as_str()
            == "Kept · 3 changes")
        .is_some(),
        "initial review body at anchor_top=0 must display line 0"
    );

    let scroll_ctrl = scroll_controller(review_surface.body_widget());

    sent.borrow_mut().clear();
    // Sub-row scroll accumulates locally without emitting, then crossing a whole row emits with the pane's fences.
    assert!(scroll_ctrl.emit_by_name::<bool>("scroll", &[&0.0_f64, &0.2_f64]));
    assert!(
        sent.borrow().is_empty(),
        "sub-row fractional wheel must stay local before accumulating a full row"
    );
    assert!(scroll_ctrl.emit_by_name::<bool>("scroll", &[&0.0_f64, &0.8_f64]));

    let batches: Vec<ScrollBatch> = sent
        .borrow()
        .iter()
        .filter_map(|m| match m {
            Outbound::ScrollBatch(b) => Some(b.clone()),
            _ => None,
        })
        .collect();
    assert_eq!(batches.len(), 1, "expected one scroll_batch: {batches:?}");
    let first_batch = &batches[0];
    assert_eq!(first_batch.window_id, 7);
    assert_eq!(first_batch.flags, 0);
    assert_eq!(first_batch.delta_rows, 3);
    assert_eq!(first_batch.direction, ScrollDirection::Down);
    assert!(first_batch.seq > 0);
    assert_eq!(first_batch.buffer_sequence, 12);
    assert_eq!(first_batch.authoritative_scroll_seq, 4);
    assert_eq!(first_batch.fold_generation, 3);
    assert_eq!(first_batch.content_epoch, 19);

    // Committing the scrolled anchor_top=3 moves the rendered review viewport past lines 0..2.
    let scrolled_presentation = GuiWindowContentScrollPresentation {
        window_id: 7,
        flags: 0,
        anchor_top: 3,
        anchor_left: 0,
        anchor_visual_row_offset: 0,
        visible_start_line: 3,
        visible_end_line: settled_texts.len() as u32,
        overscan_start_line: 0,
        overscan_end_line: settled_texts.len() as u32,
        content_epoch: 19,
        layout_generation: 1,
        scroll_seq: 0,
        horizontal_pan_ack: 0,
        horizontal_pan_limit: 0,
        scroll_ack: first_batch.seq,
        authoritative_scroll_seq: 4,
        fold_generation: 3,
        buffer_sequence: 12,
    };
    apply_frame(
        &mut model,
        &mut chrome,
        seq,
        0,
        vec![
            theme_cmd_for(roles),
            resident_window_command(1, source_rect, source_texts, None),
            resident_window_command_with_scroll(
                7,
                review_rect.clone(),
                &settled_texts,
                None,
                Some(scrolled_presentation),
            ),
            Command::GuiTaskReview(settled_review.clone()),
        ],
    );
    seq += 1;
    present_both(&model, &chrome);
    settle(window);

    assert!(
        find_descendant(&body_root, |l: &gtk::Label| l.text().as_str()
            == "Kept · 3 changes")
        .is_none(),
        "scrolled review viewport at anchor_top=3 must drop earlier rows"
    );
    assert!(
        find_descendant(&body_root, |l: &gtk::Label| l.text().as_str()
            == "lib › minga_agent ›")
        .is_some()
            && find_descendant(&body_root, |l: &gtk::Label| l.text().as_str()
                == "usage_limit.ex")
            .is_some(),
        "scrolled review viewport at anchor_top=3 must show line 3 as path-then-file breadcrumb"
    );

    // An authoritative jump/epoch advance updates the fences stamped on the next wheel and clears stale remainder.
    let jumped_presentation = GuiWindowContentScrollPresentation {
        window_id: 7,
        flags: 0x01,
        anchor_top: 1,
        anchor_left: 0,
        anchor_visual_row_offset: 0,
        visible_start_line: 1,
        visible_end_line: settled_texts.len() as u32,
        overscan_start_line: 0,
        overscan_end_line: settled_texts.len() as u32,
        content_epoch: 23,
        layout_generation: 2,
        scroll_seq: 1,
        horizontal_pan_ack: 0,
        horizontal_pan_limit: 0,
        scroll_ack: first_batch.seq + 40,
        authoritative_scroll_seq: 5,
        fold_generation: 4,
        buffer_sequence: 15,
    };
    // Seed partial remainder (0.2 * 3.0 = 0.6 row) before the authoritative jump.
    assert!(scroll_ctrl.emit_by_name::<bool>("scroll", &[&0.0_f64, &0.2_f64]));
    apply_frame(
        &mut model,
        &mut chrome,
        seq,
        0,
        vec![
            theme_cmd_for(roles),
            resident_window_command_with_scroll(
                7,
                review_rect.clone(),
                &settled_texts,
                None,
                Some(jumped_presentation.clone()),
            ),
            Command::GuiTaskReview(settled_review.clone()),
        ],
    );
    seq += 1;
    present_both(&model, &chrome);

    sent.borrow_mut().clear();
    // Fractional upward input must emit -3 rows in total. A stale +0.6 row from before the jump would make it -2.
    assert!(scroll_ctrl.emit_by_name::<bool>("scroll", &[&0.0_f64, &-0.2_f64]));
    assert!(
        sent.borrow().is_empty(),
        "the first event is less than a row"
    );
    assert!(scroll_ctrl.emit_by_name::<bool>("scroll", &[&0.0_f64, &-0.8_f64]));
    let jumped_batches: Vec<ScrollBatch> = sent
        .borrow()
        .iter()
        .filter_map(|m| match m {
            Outbound::ScrollBatch(b) => Some(b.clone()),
            _ => None,
        })
        .collect();
    assert_eq!(jumped_batches.len(), 1);
    assert_eq!(jumped_batches[0].seq, first_batch.seq + 41);
    assert_eq!(jumped_batches[0].delta_rows, -3);
    assert_eq!(jumped_batches[0].direction, ScrollDirection::Up);
    assert_eq!(jumped_batches[0].buffer_sequence, 15);
    assert_eq!(jumped_batches[0].authoritative_scroll_seq, 5);
    assert_eq!(jumped_batches[0].fold_generation, 4);
    assert_eq!(jumped_batches[0].content_epoch, 23);

    apply_frame(
        &mut model,
        &mut chrome,
        seq,
        seq - 1,
        vec![
            resident_window_command_with_scroll(
                7,
                review_rect,
                &settled_texts,
                None,
                Some(GuiWindowContentScrollPresentation {
                    flags: 0,
                    anchor_top: 0,
                    visible_start_line: 0,
                    scroll_ack: jumped_batches[0].seq,
                    ..jumped_presentation
                }),
            ),
            Command::GuiTaskReview(settled_review),
        ],
    );
    seq += 1;
    present_both(&model, &chrome);
    settle(window);
    assert!(
        find_descendant(&body_root, |l: &gtk::Label| l.text().as_str()
            == "Kept · 3 changes")
        .is_some(),
        "committing the up-scroll returns the Review viewport to its first row"
    );

    // Closing the review pane makes the wheel handler propagate without emitting a ScrollBatch.
    apply_frame(
        &mut model,
        &mut chrome,
        seq,
        0,
        vec![
            theme_cmd_for(roles),
            resident_window_command(
                1,
                Rect {
                    row: 0,
                    col: 0,
                    width: grid_cols,
                    height: grid_rows,
                },
                source_texts,
                None,
            ),
            Command::GuiTaskReview(GuiTaskReview {
                window_id: 0,
                generation: 0,
                offer: 0,
                selected_line: NO_SELECTION,
                closed_groups: Vec::new(),
                replace_nodes: 1,
                nodes: Vec::new(),
            }),
        ],
    );
    present_both(&model, &chrome);
    sent.borrow_mut().clear();
    assert!(!scroll_ctrl.emit_by_name::<bool>("scroll", &[&0.0_f64, &1.0_f64]));
    assert!(sent.borrow().is_empty());
}

#[allow(clippy::too_many_arguments)]
fn verify_task_review_skips_unchanged_rebuilds(
    window: &gtk::Window,
    editor: &Rc<EditorSurface>,
    review_surface: &Rc<TaskReviewSurface>,
    sent: &Rc<RefCell<Vec<Outbound>>>,
    roles: &minga_gtk::style::RoleColors,
    alt_roles: &minga_gtk::style::RoleColors,
    _grid_cols: u16,
    grid_rows: u16,
    left_cols: u16,
    right_col: u16,
    right_cols: u16,
    source_texts: &[String],
) {
    let review = build_decided_review(303, 3);
    let review_texts: Vec<String> = review
        .nodes
        .iter()
        .filter(|n| n.line < CHROME_FIRST)
        .map(|n| {
            n.fields
                .iter()
                .map(|f| String::from_utf8_lossy(&f.text).into_owned())
                .collect::<Vec<_>>()
                .concat()
        })
        .collect();
    let review_rect = Rect {
        row: 0,
        col: 0,
        width: left_cols,
        height: grid_rows,
    };
    let source_rect = Rect {
        row: 0,
        col: right_col,
        width: right_cols,
        height: grid_rows,
    };
    let initial_scroll = GuiWindowContentScrollPresentation {
        window_id: 7,
        flags: 0,
        anchor_top: 0,
        anchor_left: 0,
        anchor_visual_row_offset: 0,
        visible_start_line: 0,
        visible_end_line: review_texts.len() as u32,
        overscan_start_line: 0,
        overscan_end_line: review_texts.len() as u32,
        content_epoch: 31,
        layout_generation: 1,
        scroll_seq: 0,
        horizontal_pan_ack: 0,
        horizontal_pan_limit: 0,
        scroll_ack: 0,
        authoritative_scroll_seq: 1,
        fold_generation: 1,
        buffer_sequence: 1,
    };

    let mut model = Model::new();
    let mut chrome = Chrome::default();
    let mut seq = 1u32;
    let present_both = |model: &Model, chrome: &Chrome| {
        let p = Presented {
            committed: model.committed(),
            chrome,
        };
        editor.present(p);
        review_surface.present(p);
    };

    apply_frame(
        &mut model,
        &mut chrome,
        seq,
        0,
        vec![
            theme_cmd_for(roles),
            resident_window_command(1, source_rect.clone(), source_texts, None),
            resident_window_command_with_scroll(
                7,
                review_rect.clone(),
                &review_texts,
                None,
                Some(initial_scroll.clone()),
            ),
            Command::GuiFocusOwner(GuiFocusOwner {
                responder: 0,
                surface: 0,
                window_id: 7,
                generation: 1,
            }),
            Command::GuiTaskReview(review.clone()),
        ],
    );
    present_both(&model, &chrome);
    settle(window);

    let header_initial = review_surface
        .header_widget()
        .first_child()
        .expect("header child exists");
    let body_initial = review_surface
        .body_widget()
        .first_child()
        .expect("body child exists");
    assert!(
        review_surface
            .pane_widget()
            .has_css_class("minga-review-focused")
    );

    // 1. Delta frame touching only editor window 1 (omitting GuiTaskReview and window 7) must skip rebuilding both header and body.
    let mut edited_source = source_texts.to_vec();
    if let Some(first) = edited_source.first_mut() {
        first.push_str(" // typed");
    }
    let prev = seq;
    seq += 1;
    apply_frame(
        &mut model,
        &mut chrome,
        seq,
        prev,
        vec![resident_window_command(
            1,
            source_rect.clone(),
            &edited_source,
            None,
        )],
    );
    present_both(&model, &chrome);
    assert_eq!(
        review_surface.header_widget().first_child().as_ref(),
        Some(&header_initial),
        "unchanged delta frame must skip rebuilding header_box"
    );
    assert_eq!(
        review_surface.body_widget().first_child().as_ref(),
        Some(&body_initial),
        "unchanged delta frame must skip rebuilding body_box"
    );

    // 2. Delta frame advancing only scroll_ack must acknowledge the scroll without rebuilding header/body.
    let ack_value = 500u32;
    let mut ack_scroll = initial_scroll.clone();
    ack_scroll.scroll_ack = ack_value;
    let prev = seq;
    seq += 1;
    apply_frame(
        &mut model,
        &mut chrome,
        seq,
        prev,
        vec![minga_reference::build::rows_delta(
            Some(&minga_wire::generated::messages::GuiWindowRowsDeltaHeader {
                window_id: 7,
                content_epoch: 31,
                flags: 0,
                cursor_row: 0,
                cursor_col: 0,
                cursor_shape: 0,
                scroll_left: 0,
            }),
            None,
            Some(&minga_reference::build::SpliceList {
                base_row_count: review_texts.len() as u32,
                result_row_count: review_texts.len() as u32,
                splices: Vec::new(),
            }),
            &Sections {
                scroll_presentation: Some(ack_scroll),
                ..Sections::default()
            },
        )],
    );
    present_both(&model, &chrome);
    assert_eq!(
        review_surface.header_widget().first_child().as_ref(),
        Some(&header_initial),
        "scroll_ack-only delta must skip rebuilding header_box"
    );
    assert_eq!(
        review_surface.body_widget().first_child().as_ref(),
        Some(&body_initial),
        "scroll_ack-only delta must skip rebuilding body_box"
    );
    let scroll_ctrl = {
        let controllers = review_surface.body_widget().observe_controllers();
        (0..controllers.n_items())
            .filter_map(|idx| {
                controllers
                    .item(idx)
                    .and_then(|obj| obj.downcast::<gtk::EventControllerScroll>().ok())
            })
            .next()
            .expect("EventControllerScroll attached")
    };
    sent.borrow_mut().clear();
    assert!(scroll_ctrl.emit_by_name::<bool>("scroll", &[&0.0_f64, &1.0_f64]));
    let acked_seq = sent
        .borrow()
        .iter()
        .find_map(|m| match m {
            Outbound::ScrollBatch(b) => Some(b.seq),
            _ => None,
        })
        .expect("wheel emits scroll batch");
    assert_eq!(acked_seq, ack_value + 1);

    // 3. Focus change must update focus CSS classes and rebuild.
    let prev = seq;
    seq += 1;
    apply_frame(
        &mut model,
        &mut chrome,
        seq,
        prev,
        vec![Command::GuiFocusOwner(GuiFocusOwner {
            responder: 0,
            surface: 0,
            window_id: 1,
            generation: 2,
        })],
    );
    present_both(&model, &chrome);
    assert!(
        review_surface
            .pane_widget()
            .has_css_class("minga-review-unfocused")
    );
    let header_unfocused = review_surface
        .header_widget()
        .first_child()
        .expect("header rebuilt on focus change");
    assert_ne!(header_unfocused, header_initial);

    // 4. Metadata-only GuiTaskReview fold change (replace_nodes = 0) must rebuild.
    let prev = seq;
    seq += 1;
    apply_frame(
        &mut model,
        &mut chrome,
        seq,
        prev,
        vec![Command::GuiTaskReview(GuiTaskReview {
            window_id: review.window_id,
            generation: review.generation,
            offer: review.offer,
            selected_line: review.selected_line,
            closed_groups: vec![TaskReviewFold { line: 0 }],
            replace_nodes: 0,
            nodes: Vec::new(),
        })],
    );
    present_both(&model, &chrome);
    let body_folded = review_surface
        .body_widget()
        .first_child()
        .expect("body rebuilt on fold change");
    assert_ne!(body_folded, body_initial);

    // 5. Theme role change must rebuild.
    let prev = seq;
    seq += 1;
    apply_frame(
        &mut model,
        &mut chrome,
        seq,
        prev,
        vec![theme_cmd_for(alt_roles)],
    );
    present_both(&model, &chrome);
    let header_themed = review_surface
        .header_widget()
        .first_child()
        .expect("header rebuilt on theme change");
    assert_ne!(header_themed, header_unfocused);

    // 6. Backing window row content change must rebuild body.
    let mut edited_review_texts = review_texts.clone();
    if let Some(first) = edited_review_texts.first_mut() {
        first.push_str(" (updated)");
    }
    let prev = seq;
    seq += 1;
    apply_frame(
        &mut model,
        &mut chrome,
        seq,
        prev,
        vec![resident_window_command_with_scroll(
            7,
            review_rect.clone(),
            &edited_review_texts,
            None,
            Some(initial_scroll.clone()),
        )],
    );
    present_both(&model, &chrome);
    let body_updated = review_surface
        .body_widget()
        .first_child()
        .expect("body rebuilt on window content change");
    assert_ne!(body_updated, body_folded);

    // 7. Closing clears header/body and resets cached presentation so reopening rebuilds cleanly.
    let prev = seq;
    seq += 1;
    apply_frame(
        &mut model,
        &mut chrome,
        seq,
        prev,
        vec![Command::GuiTaskReview(GuiTaskReview {
            window_id: 0,
            generation: 0,
            offer: 0,
            selected_line: NO_SELECTION,
            closed_groups: Vec::new(),
            replace_nodes: 1,
            nodes: Vec::new(),
        })],
    );
    present_both(&model, &chrome);
    assert!(!review_surface.is_open());
    assert!(review_surface.header_widget().first_child().is_none());
    assert!(review_surface.body_widget().first_child().is_none());

    let prev = seq;
    seq += 1;
    apply_frame(
        &mut model,
        &mut chrome,
        seq,
        prev,
        vec![
            theme_cmd_for(roles),
            resident_window_command_with_scroll(
                7,
                review_rect,
                &review_texts,
                None,
                Some(initial_scroll),
            ),
            Command::GuiTaskReview(review),
        ],
    );
    present_both(&model, &chrome);
    assert!(review_surface.is_open());
    assert!(review_surface.header_widget().first_child().is_some());
    assert!(review_surface.body_widget().first_child().is_some());
}
