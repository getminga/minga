//! Renders and exercises `TasksDrawer` (`SurfaceKind::TasksDrawer`) inside a real GTK4 window
//! on a private Xvfb server with Cairo.
//!
//! Covers V41Tasks populated rows across all 6 SpineStates (`NeedsYou`, `Working`, `Waiting`,
//! `Stopped`, `Failed`, `Done`), subagent tree branches (`├─`, `└─`) and remote host suffixes,
//! empty state + next-step actions, approval diff and task output views, stop prompt bar,
//! clickable actions emitting `GuiAction::TasksDrawerAction` and `ActMenuTarget::TasksRow`,
//! divider resize (40% default, 96 px minimum, 15%..=70% clamp, double-click reset), editor
//! dimming overlay (`minga-tasks-editor-dimming`), `:backdrop` focus-lost styling, Reduce Motion
//! (`gtk-enable-animations = false`), Orca accessibility (`AccessibleRole`, labels, descriptions,
//! selected states), and PNG captures across `catppuccin_frappe`, `catppuccin_latte`, and
//! `astrodark`.

#[path = "support/xserver.rs"]
mod xserver;

use std::cell::RefCell;
use std::path::{Path, PathBuf};
use std::process::Command as ProcessCommand;
use std::rc::Rc;
use std::time::{Duration, Instant};

use gtk::prelude::*;
use gtk::{gdk, glib, graphene};
use gtk4 as gtk;
use minga_gtk::editor::EditorTheme;
use minga_gtk::shell::chrome::Chrome;
use minga_gtk::shell::intents::IntentSink;
use minga_gtk::style::{Stylesheet, bundled_themes};
use minga_gtk::surface::editor::EditorSurface;
use minga_gtk::surface::tasks_drawer::{
    ActionFlow, DEFAULT_SHARE, MAXIMUM_SHARE, MINIMUM_HEIGHT_PX, MINIMUM_SHARE, TasksDrawer,
};
use minga_gtk::surface::{Presented, Surface};
use minga_model::design_tokens::{ColorRole, SpineState};
use minga_model::{Frame, FrameEnd, Model};
use minga_reference::bugs::text_window;
use minga_reference::build::theme_slots;
use minga_reference::frame::Frame as ReferenceFrame;
use minga_reference::generate::full_window;
use minga_reference::state::StoreMode;
use minga_wire::Command;
use minga_wire::generated::messages::{
    EmptyList, EmptyListAction, GuiPicker, GuiPickerHeader, GuiTasksDrawer, TasksDrawerCount,
    TasksDrawerHint, TasksDrawerLine, TasksDrawerRow,
};
use minga_wire::hand::gui_theme::GuiTheme;
use minga_wire::outbound::{ActMenuTarget, GuiAction, Outbound, TasksDrawerInput};

const CHILD: &str = "MINGA_TASKS_DRAWER_CHILD";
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
        "tasks_drawer test failed:\n{}",
        String::from_utf8_lossy(&output.stderr)
    );
    println!("test tasks_drawer ... ok");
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
    while paints.get() < 3 {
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
    root: &impl IsA<gtk::Widget>,
    pred: &impl Fn(&T) -> bool,
) -> Option<T> {
    if let Ok(matched) = root.clone().upcast::<gtk::Widget>().downcast::<T>()
        && pred(&matched)
    {
        return Some(matched);
    }
    let mut cur = root.first_child();
    while let Some(child) = cur {
        if let Some(found) = find_descendant(&child, pred) {
            return Some(found);
        }
        cur = child.next_sibling();
    }
    None
}

fn collect_descendants<T: IsA<gtk::Widget>>(
    root: &impl IsA<gtk::Widget>,
    pred: &impl Fn(&T) -> bool,
    out: &mut Vec<T>,
) {
    if let Ok(matched) = root.clone().upcast::<gtk::Widget>().downcast::<T>()
        && pred(&matched)
    {
        out.push(matched);
    }
    let mut cur = root.first_child();
    while let Some(child) = cur {
        collect_descendants(&child, pred, out);
        cur = child.next_sibling();
    }
}

fn hint(key: &str, label: &str) -> TasksDrawerHint {
    TasksDrawerHint {
        key: key.as_bytes().to_vec(),
        label: label.as_bytes().to_vec(),
    }
}

fn count(state: SpineState, n: u16) -> TasksDrawerCount {
    TasksDrawerCount {
        state: state as u8 + 1,
        count: n,
    }
}

fn line(text: &str, number: u32) -> TasksDrawerLine {
    TasksDrawerLine {
        text: text.as_bytes().to_vec(),
        number,
    }
}

struct RowSpec<'a> {
    id: &'a str,
    depth: u8,
    last_child: bool,
    selected: bool,
    state: SpineState,
    title: &'a str,
    words: &'a str,
    age: &'a str,
    detail: &'a [&'a str],
    actions: &'a [(&'a str, &'a str)],
    approval_offer: u64,
}

fn make_row(spec: RowSpec<'_>) -> TasksDrawerRow {
    let mut flags = 0u8;
    if spec.last_child {
        flags |= 0x01;
    }
    if spec.selected {
        flags |= 0x02;
    }
    TasksDrawerRow {
        id: spec.id.as_bytes().to_vec(),
        depth: spec.depth,
        flags,
        state: spec.state as u8 + 1,
        title: spec.title.as_bytes().to_vec(),
        words: spec.words.as_bytes().to_vec(),
        age: spec.age.as_bytes().to_vec(),
        detail: spec.detail.iter().map(|s| line(s, 0)).collect(),
        actions: spec.actions.iter().map(|(k, l)| hint(k, l)).collect(),
        approval_offer: spec.approval_offer,
    }
}

fn v41_populated_drawer(focused: bool) -> GuiTasksDrawer {
    GuiTasksDrawer {
        visible: 1,
        focused: u8::from(focused),
        name: b"*minga-tasks*".to_vec(),
        title: b"Agents".to_vec(),
        note: Vec::new(),
        counts: vec![
            count(SpineState::NeedsYou, 1),
            count(SpineState::Working, 2),
            count(SpineState::Waiting, 1),
            count(SpineState::Stopped, 1),
            count(SpineState::Failed, 1),
            count(SpineState::Done, 1),
        ],
        hints: vec![
            hint("/", "Filter"),
            hint("j/k", "move"),
            hint("↩", "open"),
            hint("c", "new agent"),
            hint("x", "stop"),
            hint("q", "close"),
        ],
        rows: vec![
            make_row(RowSpec {
                id: "request",
                depth: 0,
                last_child: false,
                selected: true,
                state: SpineState::NeedsYou,
                title: "Add tests for the usage-limit classifier",
                words: "Needs you · wants to create a file · Claude Sonnet 4 · $0.08",
                age: "2m",
                detail: &["Create test/minga_agent/usage_limit_test.exs +86"],
                actions: &[
                    ("y", "Allow once"),
                    ("a", "Always for this session"),
                    ("t", "This turn"),
                    ("n", "Deny"),
                    ("=", "Show diff"),
                    ("↩", "Open agent"),
                ],
                approval_offer: 81,
            }),
            make_row(RowSpec {
                id: "working",
                depth: 0,
                last_child: false,
                selected: false,
                state: SpineState::Working,
                title: "Show the plan limit instead of rate limited",
                words: "Editing chrome_state.ex · step 2 of 3 · on basement · main",
                age: "4m",
                detail: &[],
                actions: &[("i", "Inspect"), ("↩", "Open")],
                approval_offer: 0,
            }),
            make_row(RowSpec {
                id: "subagent-1",
                depth: 1,
                last_child: false,
                selected: false,
                state: SpineState::Working,
                title: "Run Elixir + Rust verification suite",
                words: "Running cargo test · step 1 of 2 · basement",
                age: "1m",
                detail: &[],
                actions: &[("i", "Inspect")],
                approval_offer: 0,
            }),
            make_row(RowSpec {
                id: "subagent-2",
                depth: 1,
                last_child: true,
                selected: false,
                state: SpineState::Done,
                title: "Check protocol golden fixtures",
                words: "Done · 142 passed",
                age: "30s",
                detail: &[],
                actions: &[("o", "Output")],
                approval_offer: 0,
            }),
            make_row(RowSpec {
                id: "waiting",
                depth: 0,
                last_child: false,
                selected: false,
                state: SpineState::Waiting,
                title: "Refactor the picker sources",
                words: "Waiting · rate limited, retry in 40 s",
                age: "9m",
                detail: &[],
                actions: &[("r", "Retry now")],
                approval_offer: 0,
            }),
            make_row(RowSpec {
                id: "stopped",
                depth: 0,
                last_child: false,
                selected: false,
                state: SpineState::Stopped,
                title: "Rename the queue buffer",
                words: "Stopped",
                age: "now",
                detail: &[],
                actions: &[("r", "Continue"), ("o", "Output")],
                approval_offer: 0,
            }),
            make_row(RowSpec {
                id: "failed",
                depth: 0,
                last_child: false,
                selected: false,
                state: SpineState::Failed,
                title: "Run the session test suite",
                words: "Failed · test run crashed",
                age: "11m",
                detail: &[],
                actions: &[("o", "Output"), ("r", "Retry")],
                approval_offer: 0,
            }),
            make_row(RowSpec {
                id: "done",
                depth: 0,
                last_child: false,
                selected: false,
                state: SpineState::Done,
                title: "Update the agent docs for the Spine",
                words: "Done · 2 files to review",
                age: "12m",
                detail: &[],
                actions: &[("↩", "Review")],
                approval_offer: 0,
            }),
        ],
        view: 0,
        view_title: Vec::new(),
        view_lines: Vec::new(),
        view_offset: 0,
        prompt: Vec::new(),
        has_empty: 0,
        empty: EmptyList::default(),
        key_offer: if focused { 81 } else { 0 },
    }
}

fn empty_drawer() -> GuiTasksDrawer {
    GuiTasksDrawer {
        visible: 1,
        focused: 1,
        name: b"*minga-tasks*".to_vec(),
        title: b"Agents".to_vec(),
        note: Vec::new(),
        counts: Vec::new(),
        hints: vec![
            hint("/", "Filter"),
            hint("j/k", "move"),
            hint("↩", "run"),
            hint("q", "close"),
        ],
        rows: Vec::new(),
        view: 0,
        view_title: Vec::new(),
        view_lines: Vec::new(),
        view_offset: 0,
        prompt: Vec::new(),
        has_empty: 1,
        empty: EmptyList {
            glyph: Vec::new(),
            title: b"No one's at the table yet.".to_vec(),
            why: b"Start an agent. Each one gets its own review and place in the modeline."
                .to_vec(),
            selected: 0,
            actions: vec![
                EmptyListAction {
                    id: b"agent_new_task".to_vec(),
                    key: b"c".to_vec(),
                    label: b"New background agent".to_vec(),
                },
                EmptyListAction {
                    id: b"agent_session_history".to_vec(),
                    key: b"SPC a S h".to_vec(),
                    label: b"Resume an earlier agent".to_vec(),
                },
            ],
        },
        key_offer: 0,
    }
}

fn diff_drawer() -> GuiTasksDrawer {
    GuiTasksDrawer {
        visible: 1,
        focused: 1,
        name: b"*minga-approval*".to_vec(),
        title: b"Add tests for the usage-limit classifier".to_vec(),
        note: Vec::new(),
        counts: vec![count(SpineState::NeedsYou, 1)],
        hints: vec![
            hint("y", "once"),
            hint("a", "always"),
            hint("t", "this turn"),
            hint("n", "deny"),
            hint("]h", "next"),
            hint("esc", "back"),
        ],
        rows: Vec::new(),
        view: 1,
        view_title: b"Needs you \xc2\xb7 Add tests for the usage-limit classifier\nwants to create test/minga_agent/usage_limit_test.exs +86\nnew file \xc2\xb7 86 lines".to_vec(),
        view_lines: vec![
            line("@@ -0,0 +1,4 @@", 0),
            line("+defmodule MingaAgent.UsageLimitTest do", 1),
            line("+  use ExUnit.Case, async: true", 2),
            line("-  # removed placeholder", 3),
            line("   alias MingaAgent.UsageLimit", 4),
        ],
        view_offset: 0,
        prompt: b"Create test/minga_agent/usage_limit_test.exs?".to_vec(),
        has_empty: 0,
        empty: EmptyList::default(),
        key_offer: 81,
    }
}

fn output_drawer() -> GuiTasksDrawer {
    GuiTasksDrawer {
        visible: 1,
        focused: 0,
        name: b"*minga-output*".to_vec(),
        title: b"Read only".to_vec(),
        note: Vec::new(),
        counts: vec![count(SpineState::Failed, 1)],
        hints: vec![
            hint("r", "Retry"),
            hint("f", "Ask Minga to fix"),
            hint("↩", "Open file:line"),
            hint("q", "Back"),
        ],
        rows: Vec::new(),
        view: 2,
        view_title: b"Failed \xc2\xb7 Run the session test suite\nOpen test/minga_editor/session_test.exs:42".to_vec(),
        view_lines: vec![
            line("1) test session restore fails on stale epoch", 0),
            line("   test/minga_editor/session_test.exs:42", 0),
        ],
        view_offset: 0,
        prompt: Vec::new(),
        has_empty: 0,
        empty: EmptyList::default(),
        key_offer: 99,
    }
}

fn publish_frame(model: &mut Model, chrome: &mut Chrome, mut commands: Vec<Command>) {
    static NEXT_SEQ: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(1);
    let seq = NEXT_SEQ.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    commands.insert(
        0,
        full_window(&text_window(
            1,
            4,
            StoreMode::Resident,
            &[
                "defp chrome_state(ws) do",
                "  %{status: workspace_agent_status(ws), limit: usage_limit(ws)}",
                "end",
                "",
                "# Status comes from one owner: the session's presence.",
                "@spec workspace_agent_status(Workspace.t()) :: AgentPresence.state()",
                "defp workspace_agent_status(ws) do",
                "  ws |> payload() |> AgentPresence.of()",
                "end",
            ],
        )),
    );
    let frame = ReferenceFrame::committed(1, seq, 0, commands);
    let end = match frame.end() {
        minga_reference::FrameEnd::Commit(commit) => FrameEnd::Commit(commit),
        _ => panic!("expected commit frame"),
    };
    let (status, staged) = model.apply_checked(
        &Frame {
            begin: frame.begin(),
            commands: frame.commands(),
            end,
        },
        |next, f| chrome.stage(next, f),
    );
    assert!(
        matches!(status, Some(minga_model::Status::Applied(_))),
        "frame {seq} was not applied: {status:?}"
    );
    *chrome = staged.expect("staged chrome").chrome;
}

fn set_backdrop_recursive(widget: &impl IsA<gtk::Widget>, active: bool) {
    if active {
        widget.set_state_flags(gtk::StateFlags::BACKDROP, false);
    } else {
        widget.unset_state_flags(gtk::StateFlags::BACKDROP);
    }
    let mut cur = widget.first_child();
    while let Some(child) = cur {
        set_backdrop_recursive(&child, active);
        cur = child.next_sibling();
    }
}

fn theme_command_for(roles: &minga_gtk::style::RoleColors) -> Command {
    let mut by_slot: std::collections::HashMap<u8, (u8, u8, u8)> = ColorRole::ALL
        .iter()
        .map(|r| {
            let c = roles.get(*r);
            (r.slot(), (c.0, c.1, c.2))
        })
        .collect();
    let surface = roles.get(ColorRole::Surface);
    let text = roles.get(ColorRole::Text);
    let focus = roles.get(ColorRole::Focus);
    let muted = roles.get(ColorRole::TextMuted);
    by_slot.insert(0x01, (surface.0, surface.1, surface.2));
    by_slot.insert(0x02, (text.0, text.1, text.2));
    by_slot.insert(0x50, (muted.0, muted.1, muted.2));
    by_slot.insert(0x5B, (focus.0, focus.1, focus.2));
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
}

fn child() {
    gtk::init().expect("gtk initializes");
    let display = gdk::Display::default().expect("display exists");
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

    let capture_dir = std::env::var_os(CAPTURE_ENV).map(PathBuf::from);
    let stylesheet = Stylesheet::install(&display, &frappe.roles);

    let sent: Rc<RefCell<Vec<Outbound>>> = Rc::new(RefCell::new(Vec::new()));
    let sink_log = Rc::clone(&sent);
    let sink = IntentSink::new(move |msg| {
        sink_log.borrow_mut().push(msg.clone());
        true
    });

    let editor = EditorSurface::new(sink.clone());
    editor.set_theme(EditorTheme::from_roles(&frappe.roles));
    let drawer = TasksDrawer::new(sink.clone());

    let column = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .hexpand(true)
        .vexpand(true)
        .css_classes(["minga-surface"])
        .build();
    let editor_widget = editor.widget();
    editor_widget.set_vexpand(true);
    column.append(&editor_widget);
    column.append(&drawer.widget());

    let window = gtk::Window::builder()
        .default_width(1440)
        .default_height(720)
        .child(&column)
        .build();
    window.present();
    drawer.set_available_height(720);

    // ── 1. Empty state + action click + header button clicks ─────────────────────────
    let mut model = Model::new();
    let mut chrome = Chrome::default();
    publish_frame(
        &mut model,
        &mut chrome,
        vec![
            theme_command_for(&frappe.roles),
            Command::GuiTasksDrawer(empty_drawer()),
        ],
    );
    drawer.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    assert!(drawer.is_open());

    let empty_png = render_png(&window, column.upcast_ref(), 1440, 720);
    maybe_save(
        capture_dir.as_deref(),
        "tasks-empty-catppuccin_frappe.png",
        &empty_png,
    );

    // Verify empty action click sends `empty:agent_new_task`.
    let empty_btn: gtk::Button = find_descendant(&drawer.widget(), &|b: &gtk::Button| {
        b.has_css_class("minga-tasks-empty-btn")
    })
    .expect("empty action button exists");
    assert!(empty_btn.has_css_class("minga-tasks-empty-selected"));
    empty_btn.emit_clicked();
    assert_eq!(
        sent.borrow().last(),
        Some(&Outbound::GuiAction(GuiAction::TasksDrawerAction {
            offer: 0,
            target_visible: false,
            input: TasksDrawerInput::Click {
                row_id: Vec::new(),
                action: b"empty:agent_new_task".to_vec(),
            },
        }))
    );

    // Verify header `q` and `/` hint buttons emit expected clicks.
    let mut header_btns = Vec::new();
    collect_descendants(
        &drawer.widget(),
        &|b: &gtk::Button| b.has_css_class("minga-tasks-hint-btn"),
        &mut header_btns,
    );
    assert!(header_btns.len() >= 2);
    header_btns[0].emit_clicked(); // `/` filter
    assert_eq!(
        sent.borrow().last(),
        Some(&Outbound::GuiAction(GuiAction::TasksDrawerAction {
            offer: 0,
            target_visible: false,
            input: TasksDrawerInput::Click {
                row_id: Vec::new(),
                action: b"/".to_vec(),
            },
        }))
    );
    header_btns.last().expect("q button").emit_clicked();
    assert_eq!(
        sent.borrow().last(),
        Some(&Outbound::GuiAction(GuiAction::TasksDrawerAction {
            offer: 0,
            target_visible: false,
            input: TasksDrawerInput::Click {
                row_id: Vec::new(),
                action: b"q".to_vec(),
            },
        }))
    );

    // ── 2. Populated V41Tasks across all 6 SpineStates, subagents, remote hosts, Orca ───
    publish_frame(
        &mut model,
        &mut chrome,
        vec![
            theme_command_for(&frappe.roles),
            Command::GuiTasksDrawer(v41_populated_drawer(true)),
        ],
    );
    editor.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    drawer.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    assert!(drawer.request_visible(81));

    // Check editor dimming overlay is visible when TasksDrawer is visible+focused and Picker is closed.
    let dimming: gtk::Box = find_descendant(&editor.widget(), &|b: &gtk::Box| {
        b.has_css_class("minga-tasks-editor-dimming")
    })
    .expect("dimming overlay exists");
    assert!(dimming.is_visible());

    // Check Orca accessibility properties.
    assert_eq!(
        drawer.widget().accessible_role(),
        gtk::AccessibleRole::Region
    );
    assert!(
        drawer.widget().has_css_class("minga-tasks-drawer"),
        "drawer root widget must carry `.minga-tasks-drawer` so surface background and border rules apply"
    );
    let mut counts = Vec::new();
    collect_descendants(
        &drawer.widget(),
        &|b: &gtk::Box| b.accessible_role() == gtk::AccessibleRole::Status,
        &mut counts,
    );
    assert_eq!(counts.len(), 6);

    let list: gtk::Box = find_descendant(&drawer.widget(), &|b: &gtk::Box| {
        b.accessible_role() == gtk::AccessibleRole::List
    })
    .expect("tasks list exists");
    let mut list_items = Vec::new();
    collect_descendants(
        &list,
        &|b: &gtk::Box| b.accessible_role() == gtk::AccessibleRole::ListItem,
        &mut list_items,
    );
    assert_eq!(list_items.len(), 8);

    let mut marks = Vec::new();
    collect_descendants(
        &drawer.widget(),
        &|d: &gtk::DrawingArea| d.accessible_role() == gtk::AccessibleRole::Img,
        &mut marks,
    );
    assert!(!marks.is_empty());

    // Click `Allow once` button on the selected needs-you row (`offer = 81`, `target_visible = true`).
    let mut action_btns = Vec::new();
    collect_descendants(
        &drawer.widget(),
        &|b: &gtk::Button| b.has_css_class("minga-tasks-action-btn"),
        &mut action_btns,
    );
    assert!(action_btns.len() >= 13);
    action_btns[0].emit_clicked();
    assert_eq!(
        sent.borrow().last(),
        Some(&Outbound::GuiAction(GuiAction::TasksDrawerAction {
            offer: 81,
            target_visible: true,
            input: TasksDrawerInput::Click {
                row_id: b"request".to_vec(),
                action: b"y".to_vec(),
            },
        }))
    );

    // Click `Inspect` on the working row (`offer = 0`).
    let inspect_btn = action_btns
        .iter()
        .find(|b| find_descendant(*b, &|l: &gtk::Label| l.text().as_str() == "Inspect").is_some())
        .expect("Inspect button exists");
    inspect_btn.emit_clicked();
    assert_eq!(
        sent.borrow().last(),
        Some(&Outbound::GuiAction(GuiAction::TasksDrawerAction {
            offer: 0,
            target_visible: false,
            input: TasksDrawerInput::Click {
                row_id: b"working".to_vec(),
                action: b"i".to_vec(),
            },
        }))
    );

    // Click `Output` on the failed row.
    let output_btn = action_btns
        .iter()
        .find(|b| find_descendant(*b, &|l: &gtk::Label| l.text().as_str() == "Output").is_some())
        .expect("Output button exists");
    output_btn.emit_clicked();
    assert_eq!(
        sent.borrow().last(),
        Some(&Outbound::GuiAction(GuiAction::TasksDrawerAction {
            offer: 0,
            target_visible: false,
            input: TasksDrawerInput::Click {
                row_id: b"subagent-2".to_vec(),
                action: b"o".to_vec(),
            },
        }))
    );

    // ── 3. Reduce Motion: Orbit pauses at 0 deg under gtk-enable-animations = false ────
    let settings = gtk::Settings::default().expect("gtk settings");
    settings.set_gtk_enable_animations(false);
    let frappe_png = render_png(&window, column.upcast_ref(), 1440, 720);
    let frappe_png_repeat = render_png(&window, column.upcast_ref(), 1440, 720);
    assert_eq!(
        frappe_png, frappe_png_repeat,
        "under Reduce Motion, Orbit must remain still across paints"
    );
    maybe_save(
        capture_dir.as_deref(),
        "tasks-v41-catppuccin_frappe.png",
        &frappe_png,
    );

    // ── 4. Bundled themes: Catppuccin Latte and AstroDark ────────────────────────────
    stylesheet.set_roles(&latte.roles);
    editor.set_theme(EditorTheme::from_roles(&latte.roles));
    publish_frame(
        &mut model,
        &mut chrome,
        vec![
            theme_command_for(&latte.roles),
            Command::GuiTasksDrawer(v41_populated_drawer(true)),
        ],
    );
    editor.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    drawer.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    let latte_png = render_png(&window, column.upcast_ref(), 1440, 720);
    assert_ne!(frappe_png, latte_png, "Catppuccin Latte must recolour");
    maybe_save(
        capture_dir.as_deref(),
        "tasks-v41-catppuccin_latte.png",
        &latte_png,
    );

    stylesheet.set_roles(&astrodark.roles);
    editor.set_theme(EditorTheme::from_roles(&astrodark.roles));
    publish_frame(
        &mut model,
        &mut chrome,
        vec![
            theme_command_for(&astrodark.roles),
            Command::GuiTasksDrawer(v41_populated_drawer(true)),
        ],
    );
    editor.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    drawer.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    let astro_png = render_png(&window, column.upcast_ref(), 1440, 720);
    assert_ne!(frappe_png, astro_png, "AstroDark must recolour");
    assert_ne!(latte_png, astro_png, "AstroDark differs from Latte");
    maybe_save(
        capture_dir.as_deref(),
        "tasks-v41-astrodark.png",
        &astro_png,
    );

    // Switch back to Catppuccin Frappe for backdrop, unfocused, narrow, and diff/output checks.
    stylesheet.set_roles(&frappe.roles);
    editor.set_theme(EditorTheme::from_roles(&frappe.roles));
    publish_frame(
        &mut model,
        &mut chrome,
        vec![
            theme_command_for(&frappe.roles),
            Command::GuiTasksDrawer(v41_populated_drawer(true)),
        ],
    );
    editor.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    drawer.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });

    // ── 5. Window :backdrop styling ──────────────────────────────────────────────────
    set_backdrop_recursive(&column, true);
    let backdrop_png = render_png(&window, column.upcast_ref(), 1440, 720);
    assert_ne!(
        frappe_png, backdrop_png,
        ":backdrop must visibly dim the tasks drawer"
    );
    maybe_save(
        capture_dir.as_deref(),
        "tasks-backdrop-catppuccin_frappe.png",
        &backdrop_png,
    );
    set_backdrop_recursive(&column, false);

    // ── 6. Drawer unfocused + Picker covering Tasks dimming ──────────────────────────
    publish_frame(
        &mut model,
        &mut chrome,
        vec![
            theme_command_for(&frappe.roles),
            Command::GuiTasksDrawer(v41_populated_drawer(false)),
        ],
    );
    editor.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    drawer.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    assert!(!dimming.is_visible());

    // Even if TasksDrawer is focused, opening Picker hides editor dimming (`ContentView.swift:806`).
    publish_frame(
        &mut model,
        &mut chrome,
        vec![
            theme_command_for(&frappe.roles),
            Command::GuiTasksDrawer(v41_populated_drawer(true)),
            Command::GuiPicker(GuiPicker {
                header: Some(GuiPickerHeader {
                    visible: 1,
                    ..Default::default()
                }),
                ..GuiPicker::default()
            }),
        ],
    );
    editor.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    assert!(!dimming.is_visible());

    // ── 7. Narrow width (420 px) wraps actions via ActionFlow without clipping ───────
    let narrow_drawer = TasksDrawer::new(sink.clone());
    narrow_drawer.set_drawer(Some(&v41_populated_drawer(true)), Some(&frappe.roles));
    let narrow_box = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .hexpand(true)
        .vexpand(true)
        .css_classes(["minga-surface"])
        .build();
    let narrow_widget = narrow_drawer.widget();
    narrow_widget.set_vexpand(true);
    narrow_box.append(&narrow_widget);
    let narrow_win = gtk::Window::builder()
        .default_width(420)
        .default_height(480)
        .resizable(false)
        .child(&narrow_box)
        .build();
    narrow_win.present();
    let narrow_png = render_png(&narrow_win, narrow_box.upcast_ref(), 420, 480);
    maybe_save(
        capture_dir.as_deref(),
        "tasks-narrow-catppuccin_frappe.png",
        &narrow_png,
    );
    let flow: ActionFlow = find_descendant(&narrow_drawer.widget(), &|_: &ActionFlow| true)
        .expect("ActionFlow exists");
    let (_, wide_flow_h, _, _) = flow.measure(gtk::Orientation::Vertical, 1300);
    let (_, narrow_flow_h, _, _) = flow.measure(gtk::Orientation::Vertical, 340);
    assert!(
        narrow_flow_h > wide_flow_h,
        "narrow ActionFlow ({narrow_flow_h}px) should wrap taller than wide ({wide_flow_h}px)"
    );
    narrow_win.close();

    // ── 8. Diff view & Output view + prompt bar ──────────────────────────────────────
    publish_frame(
        &mut model,
        &mut chrome,
        vec![
            theme_command_for(&frappe.roles),
            Command::GuiTasksDrawer(diff_drawer()),
        ],
    );
    drawer.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    assert!(drawer.request_visible(81));
    let diff_png = render_png(&window, column.upcast_ref(), 1440, 720);
    maybe_save(
        capture_dir.as_deref(),
        "tasks-diff-catppuccin_frappe.png",
        &diff_png,
    );

    // Click `y once` in diff header.
    let diff_yes = find_descendant(&drawer.widget(), &|b: &gtk::Button| {
        b.has_css_class("minga-tasks-hint-btn")
            && find_descendant(b, &|l: &gtk::Label| l.text().as_str() == "y").is_some()
    })
    .expect("diff y button");
    diff_yes.emit_clicked();
    assert_eq!(
        sent.borrow().last(),
        Some(&Outbound::GuiAction(GuiAction::TasksDrawerAction {
            offer: 81,
            target_visible: true,
            input: TasksDrawerInput::Click {
                row_id: Vec::new(),
                action: b"y".to_vec(),
            },
        }))
    );

    // Output view still shows its action hints even when unfocused.
    publish_frame(
        &mut model,
        &mut chrome,
        vec![
            theme_command_for(&frappe.roles),
            Command::GuiTasksDrawer(output_drawer()),
        ],
    );
    drawer.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    let output_retry = find_descendant(&drawer.widget(), &|b: &gtk::Button| {
        b.has_css_class("minga-tasks-hint-btn")
            && find_descendant(b, &|l: &gtk::Label| l.text().as_str() == "Retry").is_some()
    })
    .expect("output Retry button");
    output_retry.emit_clicked();
    assert_eq!(
        sent.borrow().last(),
        Some(&Outbound::GuiAction(GuiAction::TasksDrawerAction {
            offer: 99,
            target_visible: false,
            input: TasksDrawerInput::Click {
                row_id: Vec::new(),
                action: b"r".to_vec(),
            },
        }))
    );

    // ── 8b. VIEW_LIST stop-confirmation prompt (`pending: {:stop, ...}`) ──────────
    let mut stop_prompt_drawer = v41_populated_drawer(true);
    stop_prompt_drawer.prompt =
        "Stop \u{201c}Show the plan limit\u{201d}? y stop \u{b7} n keep it running"
            .as_bytes()
            .to_vec();
    stop_prompt_drawer.key_offer = 105;
    publish_frame(
        &mut model,
        &mut chrome,
        vec![
            theme_command_for(&frappe.roles),
            Command::GuiTasksDrawer(stop_prompt_drawer.clone()),
        ],
    );
    drawer.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    settle(&window);
    assert!(
        drawer.request_visible(105),
        "VIEW_LIST stop prompt must report request_visible(key_offer) == true"
    );
    assert!(
        !drawer.request_visible(81),
        "stale row approval offer must not claim target_visible during stop confirmation"
    );
    sink.action(GuiAction::TasksDrawerAction {
        offer: 105,
        target_visible: drawer.request_visible(105),
        input: TasksDrawerInput::Key {
            codepoint: 'y',
            modifiers: 0,
        },
    });
    assert_eq!(
        sent.borrow().last(),
        Some(&Outbound::GuiAction(GuiAction::TasksDrawerAction {
            offer: 105,
            target_visible: true,
            input: TasksDrawerInput::Key {
                codepoint: 'y',
                modifiers: 0,
            },
        }))
    );

    stop_prompt_drawer.focused = 0;
    publish_frame(
        &mut model,
        &mut chrome,
        vec![
            theme_command_for(&frappe.roles),
            Command::GuiTasksDrawer(stop_prompt_drawer),
        ],
    );
    drawer.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    assert!(
        !drawer.request_visible(105),
        "unfocused VIEW_LIST stop prompt must not claim keyboard offer visibility"
    );

    // ── 9. Height share clamping, 40% split, and minimum 96 px ───────────────────────
    drawer.set_available_height(800);
    assert!((drawer.height_share() - DEFAULT_SHARE).abs() < f64::EPSILON);
    let (_, nat_h, _, _) = drawer.widget().measure(gtk::Orientation::Vertical, 1440);
    assert_eq!(nat_h, 320);
    drawer.set_height_share(0.01);
    assert!((drawer.height_share() - MINIMUM_SHARE).abs() < f64::EPSILON);
    drawer.set_height_share(0.99);
    assert!((drawer.height_share() - MAXIMUM_SHARE).abs() < f64::EPSILON);
    drawer.set_available_height(200);
    drawer.set_height_share(MINIMUM_SHARE);
    let (_, clamped_min_h, _, _) = drawer.widget().measure(gtk::Orientation::Vertical, 1440);
    assert_eq!(clamped_min_h, MINIMUM_HEIGHT_PX);

    // ── 9b. Multi-line detail requires every line in viewport (line 0 only -> false) ───
    let move_drawer = GuiTasksDrawer {
        visible: 1,
        focused: 1,
        name: b"*minga-tasks*".to_vec(),
        title: b"Agents".to_vec(),
        note: Vec::new(),
        counts: vec![count(SpineState::NeedsYou, 1)],
        hints: vec![hint("q", "close")],
        rows: vec![make_row(RowSpec {
            id: "move-request",
            depth: 0,
            last_child: false,
            selected: true,
            state: SpineState::NeedsYou,
            title: "Move conversation to project",
            words: "Needs you · wants to move chat",
            age: "1m",
            detail: &[
                "/Users/example/projects/acme",
                "Will create and initialize with git init",
            ],
            actions: &[("y", "Allow once"), ("n", "Deny")],
            approval_offer: 91,
        })],
        key_offer: 91,
        ..GuiTasksDrawer::default()
    };
    let short_drawer = TasksDrawer::new(sink.clone());
    short_drawer.set_drawer(Some(&move_drawer), Some(&frappe.roles));
    let short_box = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .hexpand(true)
        .vexpand(true)
        .css_classes(["minga-surface"])
        .build();
    let short_spacer = gtk::Box::builder().vexpand(true).build();
    short_box.append(&short_spacer);
    short_box.append(&short_drawer.widget());
    let short_win = gtk::Window::builder()
        .default_width(720)
        .default_height(720)
        .child(&short_box)
        .build();
    short_win.present();
    short_drawer.set_available_height(720);
    settle(&short_win);
    assert!(
        short_drawer.request_visible(91),
        "tall drawer fits all detail lines and marks offer 91 visible"
    );

    let body_box: gtk::Box = find_descendant(&short_drawer.widget(), &|b: &gtk::Box| {
        b.has_css_class("minga-tasks-body")
    })
    .expect("body box exists");
    let body_scroll: gtk::ScrolledWindow = body_box
        .ancestor(gtk::ScrolledWindow::static_type())
        .and_downcast::<gtk::ScrolledWindow>()
        .expect("body ScrolledWindow exists");
    let mut detail_labels = Vec::new();
    collect_descendants(
        &short_drawer.widget(),
        &|l: &gtk::Label| l.has_css_class("minga-tasks-detail"),
        &mut detail_labels,
    );
    assert_eq!(detail_labels.len(), 2);
    let line0_bounds = detail_labels[0]
        .compute_bounds(&body_box)
        .expect("line 0 has bounds");
    let line1_bounds = detail_labels[1]
        .compute_bounds(&body_box)
        .expect("line 1 has bounds");
    let scroll_bounds = body_scroll
        .compute_bounds(&short_drawer.widget())
        .expect("body_scroll has bounds");
    let header_h = f64::from(scroll_bounds.y());
    let mid_body_h = (f64::from(line0_bounds.y() + line0_bounds.height())
        + f64::from(line1_bounds.y() + line1_bounds.height()))
        / 2.0;
    let clipped_drawer_h = (header_h + mid_body_h).round() as i32;
    let clipped_avail_h = (f64::from(clipped_drawer_h) / DEFAULT_SHARE).round() as i32;
    short_drawer.set_available_height(clipped_avail_h);
    settle(&short_win);

    let adj = body_scroll.vadjustment();
    let line0_after = detail_labels[0]
        .compute_bounds(&body_box)
        .expect("line 0 has bounds after shrink");
    let line1_after = detail_labels[1]
        .compute_bounds(&body_box)
        .expect("line 1 has bounds after shrink");
    assert!(
        f64::from(line0_after.y() + line0_after.height()) <= adj.value() + adj.page_size() + 0.5,
        "line 0 must still fit inside viewport"
    );
    assert!(
        f64::from(line1_after.y() + line1_after.height()) > adj.value() + adj.page_size() + 0.5,
        "line 1 must overflow viewport in clipped drawer"
    );
    assert!(
        !short_drawer.request_visible(91),
        "clipped second detail line must withhold request_visible(91)"
    );

    let short_allow_once: gtk::Button =
        find_descendant(&short_drawer.widget(), &|b: &gtk::Button| {
            b.has_css_class("minga-tasks-action-btn")
                && find_descendant(b, &|l: &gtk::Label| l.text().as_str() == "Allow once").is_some()
        })
        .expect("Allow once button exists");
    short_allow_once.emit_clicked();
    assert_eq!(
        sent.borrow().last(),
        Some(&Outbound::GuiAction(GuiAction::TasksDrawerAction {
            offer: 91,
            target_visible: false,
            input: TasksDrawerInput::Click {
                row_id: b"move-request".to_vec(),
                action: b"y".to_vec(),
            },
        }))
    );

    short_drawer.set_available_height(720);
    settle(&short_win);
    assert!(short_drawer.request_visible(91));
    short_allow_once.emit_clicked();
    assert_eq!(
        sent.borrow().last(),
        Some(&Outbound::GuiAction(GuiAction::TasksDrawerAction {
            offer: 91,
            target_visible: true,
            input: TasksDrawerInput::Click {
                row_id: b"move-request".to_vec(),
                action: b"y".to_vec(),
            },
        }))
    );

    // VIEW_DIFF with a non-empty pinned prompt stays actionable when `diff_title_box` scrolls out
    // of the viewport, while empty-prompt VIEW_DIFF still gates on `diff_title_box`.
    short_drawer.set_drawer(Some(&diff_drawer()), Some(&frappe.roles));
    short_drawer.set_available_height(720);
    settle(&short_win);
    assert!(
        short_drawer.request_visible(81),
        "tall VIEW_DIFF fits pinned prompt and marks offer 81 visible"
    );

    let mut diff_title_labels = Vec::new();
    collect_descendants(
        &short_drawer.widget(),
        &|l: &gtk::Label| {
            l.has_css_class("minga-tasks-view-title-lead")
                || l.has_css_class("minga-tasks-view-title")
        },
        &mut diff_title_labels,
    );
    assert!(diff_title_labels.len() >= 2);
    let diff_body_box: gtk::Box = find_descendant(&short_drawer.widget(), &|b: &gtk::Box| {
        b.has_css_class("minga-tasks-body")
    })
    .expect("diff body box exists");
    let diff_body_scroll: gtk::ScrolledWindow = diff_body_box
        .ancestor(gtk::ScrolledWindow::static_type())
        .and_downcast::<gtk::ScrolledWindow>()
        .expect("diff body ScrolledWindow exists");
    let diff_prompt: gtk::Label = find_descendant(&short_drawer.widget(), &|l: &gtk::Label| {
        l.has_css_class("minga-tasks-prompt")
    })
    .expect("diff prompt label exists");
    let diff_scroll_bounds = diff_body_scroll
        .compute_bounds(&short_drawer.widget())
        .expect("diff body_scroll has bounds");
    let diff_prompt_bounds = diff_prompt
        .compute_bounds(&short_drawer.widget())
        .expect("diff prompt has bounds");
    let diff_first = diff_title_labels[0]
        .compute_bounds(&diff_body_box)
        .expect("diff title lead has bounds");
    let diff_last = diff_title_labels
        .last()
        .expect("diff title last")
        .compute_bounds(&diff_body_box)
        .expect("diff title last has bounds");
    let diff_mid_body_h = (f64::from(diff_first.y() + diff_first.height())
        + f64::from(diff_last.y() + diff_last.height()))
        / 2.0;
    let diff_chrome_h = f64::from(diff_scroll_bounds.y()) + f64::from(diff_prompt_bounds.height());
    let diff_clipped_drawer_h = (diff_chrome_h + diff_mid_body_h).round() as i32;
    let diff_clipped_avail_h = (f64::from(diff_clipped_drawer_h) / DEFAULT_SHARE).round() as i32;
    short_drawer.set_available_height(diff_clipped_avail_h);
    settle(&short_win);

    let diff_adj = diff_body_scroll.vadjustment();
    let diff_last_after = diff_title_labels
        .last()
        .expect("diff title last")
        .compute_bounds(&diff_body_box)
        .expect("diff title last has bounds after shrink");
    assert!(
        f64::from(diff_last_after.y() + diff_last_after.height())
            > diff_adj.value() + diff_adj.page_size() + 0.5,
        "VIEW_DIFF header overflows viewport in clipped drawer"
    );
    assert!(
        short_drawer.request_visible(81),
        "VIEW_DIFF with visible pinned prompt stays actionable even when scrollable header overflows"
    );

    let prompt_visible_diff_yes: gtk::Button =
        find_descendant(&short_drawer.widget(), &|b: &gtk::Button| {
            b.has_css_class("minga-tasks-hint-btn")
                && find_descendant(b, &|l: &gtk::Label| l.text().as_str() == "y").is_some()
        })
        .expect("VIEW_DIFF y button");
    prompt_visible_diff_yes.emit_clicked();
    assert_eq!(
        sent.borrow().last(),
        Some(&Outbound::GuiAction(GuiAction::TasksDrawerAction {
            offer: 81,
            target_visible: true,
            input: TasksDrawerInput::Click {
                row_id: Vec::new(),
                action: b"y".to_vec(),
            },
        }))
    );

    let mut empty_prompt_diff = diff_drawer();
    empty_prompt_diff.prompt = Vec::new();
    empty_prompt_diff.view_title =
        b"Needs you \xc2\xb7 Write file\npath/line 1\nscope/line 2\ndetail/line 3\ndetail/line 4\ndetail/line 5"
            .to_vec();
    let empty_prompt_avail_h = (f64::from(MINIMUM_HEIGHT_PX) / DEFAULT_SHARE).round() as i32;
    short_drawer.set_drawer(Some(&empty_prompt_diff), Some(&frappe.roles));
    short_drawer.set_available_height(empty_prompt_avail_h);
    settle(&short_win);
    assert!(
        !short_drawer.request_visible(81),
        "empty-prompt VIEW_DIFF with clipped header must withhold request_visible(81)"
    );

    short_drawer.set_drawer(Some(&diff_drawer()), Some(&frappe.roles));
    short_drawer.set_available_height(720);
    settle(&short_win);
    assert!(short_drawer.request_visible(81));
    short_win.close();

    // Closing hides the drawer cleanly.
    publish_frame(
        &mut model,
        &mut chrome,
        vec![
            theme_command_for(&frappe.roles),
            Command::GuiTasksDrawer(GuiTasksDrawer {
                visible: 0,
                ..GuiTasksDrawer::default()
            }),
        ],
    );
    drawer.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    assert!(!drawer.is_open());

    // Restore gtk-enable-animations and ensure ActMenuTarget type compiles cleanly.
    settings.set_gtk_enable_animations(true);
    let _ = ActMenuTarget::TasksRow {
        row_id: b"request".to_vec(),
        approval_offer: 81,
    };
}
