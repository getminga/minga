//! Renders and exercises `ActMenu` (`SurfaceKind::ActMenu`) inside a real GTK4 window on a private Xvfb server with Cairo.
//!
//! Covers approval-card and tasks-drawer right-clicks (`ActMenuTarget`), editor-text right-click (`EditorTextEvent`), all four `ActMenuAction` variants (`Pointer`, `PointerBound`, `Key`, `FilterText`), BEAM-authoritative selection, centered/caret/grid anchoring with edge clamping, empty/no-match/disabled/long-scrollable states, instant appearance/dismissal and Reduce Motion (`gtk-enable-animations = false`), accessibility roles and names with `GTK_A11Y=test`, `:backdrop` focus-lost styling, and PNG captures across `catppuccin_frappe`, `catppuccin_latte`, and `astrodark`.

#[path = "support/xserver.rs"]
mod xserver;

use std::cell::RefCell;
use std::path::{Path, PathBuf};
use std::process::Command as ProcessCommand;
use std::rc::Rc;
use std::time::{Duration, Instant};

use gtk::glib::translate::IntoGlib;
use gtk::prelude::*;
use gtk::{gdk, glib, graphene};
use gtk4 as gtk;
use minga_gtk::editor::{PointerArea, PointerCell, PointerEvent};
use minga_gtk::shell::chrome::Chrome;
use minga_gtk::shell::composition::Ime;
use minga_gtk::shell::intents::IntentSink;
use minga_gtk::shell::keys::{self, Commit, CommitOwner};
use minga_gtk::shell::pointer::{
    PaneOrigin, PointerIntent, ScrollRemainder, button, event, translate,
};
use minga_gtk::shell::source::ModelSource;
use minga_gtk::style::{Stylesheet, bundled_themes};
use minga_gtk::surface::act_menu::{ActMenu, AnchorContext};
use minga_gtk::surface::agent_approval_card::AgentApprovalCard;
use minga_gtk::surface::tasks_drawer::TasksDrawer;
use minga_gtk::surface::{Placement, Presented, Surface, SurfaceKind, SurfacePlacement};
use minga_model::{Frame, FrameEnd, Model};
use minga_reference::bugs::text_window;
use minga_reference::build::theme_slots;
use minga_reference::frame::Frame as ReferenceFrame;
use minga_reference::generate::full_window;
use minga_reference::state::StoreMode;
use minga_wire::Command;
use minga_wire::generated::enums::AgentApprovalDecision;
use minga_wire::generated::messages::{
    ActMenuRow, GuiActMenu, GuiTasksDrawer, TasksDrawerHint, TasksDrawerRow,
};
use minga_wire::hand::agent_conversation::{ApprovalAction, ApprovalCard, PreviewKind};
use minga_wire::hand::gui_text_presentation::GuiTextPresentation;
use minga_wire::hand::gui_theme::GuiTheme;
use minga_wire::outbound::{ActMenuAction, ActMenuTarget, GuiAction, Outbound};

const CHILD: &str = "MINGA_ACT_MENU_CHILD";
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
        .env("GTK_A11Y", "test")
        .env_remove("WAYLAND_DISPLAY");
    if let Some(dir) = std::env::var_os(CAPTURE_ENV) {
        cmd.env(CAPTURE_ENV, dir);
    }
    let output = cmd.output().expect("the child runs");
    print!("{}", String::from_utf8_lossy(&output.stdout));
    assert!(
        output.status.success(),
        "act_menu test failed:\n{}",
        String::from_utf8_lossy(&output.stderr)
    );
    println!("test act_menu ... ok");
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

fn collect_descendants<T: IsA<gtk::Widget>>(root: &impl IsA<gtk::Widget>, out: &mut Vec<T>) {
    if let Ok(typed) = root.clone().upcast::<gtk::Widget>().downcast::<T>() {
        out.push(typed);
    }
    let mut cur = root.first_child();
    while let Some(child) = cur {
        collect_descendants(&child, out);
        cur = child.next_sibling();
    }
}

fn find_descendant<T: IsA<gtk::Widget>>(
    root: &impl IsA<gtk::Widget>,
    pred: &impl Fn(&T) -> bool,
) -> Option<T> {
    if let Ok(typed) = root.clone().upcast::<gtk::Widget>().downcast::<T>()
        && pred(&typed)
    {
        return Some(typed);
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

fn find_gesture_click(widget: &impl IsA<gtk::Widget>, button: u32) -> Option<gtk::GestureClick> {
    let controllers = widget.observe_controllers();
    for idx in 0..controllers.n_items() {
        if let Some(obj) = controllers.item(idx)
            && let Ok(gesture) = obj.downcast::<gtk::GestureClick>()
            && gesture.button() == button
        {
            return Some(gesture);
        }
    }
    None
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

fn apply_frame(
    model: &mut Model,
    chrome: &mut Chrome,
    seq: u32,
    base: u32,
    commands: Vec<Command>,
) {
    let frame = ReferenceFrame::committed(1, seq, base, commands);
    let end = match frame.end() {
        minga_reference::FrameEnd::Commit(c) => FrameEnd::Commit(c),
        other => panic!("unexpected end: {other:?}"),
    };
    let (status, staged) = model.apply_staged(
        &Frame {
            begin: frame.begin(),
            commands: frame.commands(),
            end,
        },
        |next, frame| chrome.stage(next, frame),
    );
    assert!(
        matches!(status, Some(minga_model::Status::Applied(_))),
        "frame {seq} not applied: {status:?}"
    );
    *chrome = staged.expect("frame staged").chrome;
}

fn row(
    id: u16,
    key: &str,
    label: &str,
    hint: &str,
    detail: &str,
    section: &str,
    destructive: bool,
) -> ActMenuRow {
    ActMenuRow {
        id,
        key: key.as_bytes().to_vec(),
        label: label.as_bytes().to_vec(),
        hint: hint.as_bytes().to_vec(),
        detail: detail.as_bytes().to_vec(),
        section: section.as_bytes().to_vec(),
        destructive: u8::from(destructive),
    }
}

fn minga_change_menu() -> GuiActMenu {
    GuiActMenu {
        visible: 1,
        offer_id: 77,
        role: 1,
        bound_keys: 0,
        anchor_row: 4,
        anchor_column: 12,
        selected: 1,
        title: "\u{25cb} Minga\u{2019}s change \u{00b7} 4 lines \u{00b7} unreviewed"
            .as_bytes()
            .to_vec(),
        query: Vec::new(),
        lead: vec![
            row(
                1,
                "y",
                "Keep change",
                "SPC a y",
                "Accept Minga text on 4 lines",
                "This change",
                false,
            ),
            row(
                2,
                "n",
                "Reject change",
                "SPC a d",
                "Remove Minga text; restore 1 line",
                "This change",
                true,
            ),
        ],
        rows: vec![
            row(3, "=", "Show diff", "", "", "This change", false),
            row(4, "o", "Open agent", "", "", "This change", false),
            row(5, "l", "Copy file:line link", "", "", "This file", false),
            row(
                6,
                "a",
                "Ask Minga about this",
                "SPC a ?",
                "",
                "Anywhere",
                false,
            ),
        ],
    }
}

fn approval_bound_menu() -> GuiActMenu {
    GuiActMenu {
        visible: 1,
        offer_id: 88,
        role: 1,
        bound_keys: 1,
        anchor_row: 0xFFFF,
        anchor_column: 0xFFFF,
        selected: 1,
        title: "Needs you \u{00b7} Tool approval: Edit lib/minga_editor/session.ex"
            .as_bytes()
            .to_vec(),
        query: Vec::new(),
        lead: vec![
            row(
                1,
                "y",
                "Allow once",
                "y",
                "Runs this tool call once",
                "This request",
                false,
            ),
            row(
                2,
                "n",
                "Deny",
                "n",
                "Does not run this tool call",
                "This request",
                true,
            ),
        ],
        rows: vec![
            row(
                3,
                "t",
                "This turn",
                "t",
                "Allows future calls in this turn",
                "This tool",
                false,
            ),
            row(
                4,
                "a",
                "Always for this session",
                "a",
                "Allows future calls in this session",
                "This tool",
                false,
            ),
        ],
    }
}

fn diagnostic_failure_menu() -> GuiActMenu {
    GuiActMenu {
        visible: 1,
        offer_id: 91,
        role: 2,
        bound_keys: 0,
        anchor_row: 2,
        anchor_column: 8,
        selected: 1,
        title: "Error \u{00b7} Retry.after_ms/2 is undefined"
            .as_bytes()
            .to_vec(),
        query: Vec::new(),
        lead: vec![row(
            1,
            "f",
            "Fix: call after_ms/1",
            "SPC c a",
            "edits 1 line",
            "This diagnostic",
            false,
        )],
        rows: vec![
            row(
                2,
                "?",
                "Ask Minga to fix",
                "SPC a ?",
                "",
                "This diagnostic",
                false,
            ),
            row(3, "l", "Copy file:line link", "", "", "This file", false),
        ],
    }
}

fn child() {
    gtk::init().expect("GTK initializes on Xvfb");
    let capture_dir = std::env::var_os(CAPTURE_ENV).map(PathBuf::from);
    let themes = bundled_themes().expect("bundled themes load");
    let display = gdk::Display::default().expect("default display");
    let stylesheet = Stylesheet::install(&display, &themes[1].roles); // catppuccin_frappe

    assert_eq!(
        SurfaceKind::ActMenu.placement(),
        Placement::Window,
        "ActMenu must be placed as a window-level overlay"
    );

    let (sink, sent) = recording_sink();
    let act_menu = ActMenu::new(sink.clone());
    act_menu.set_anchor_context(AnchorContext {
        editor_origin: Some((40.0, 20.0)),
        cell_w: 9.0,
        pitch: 18.0,
        caret_rect: Some((148.0, 92.0, 9.0, 18.0)),
    });

    // Build real sibling targets alongside ActMenu inside a real GTK4 window.
    let approval_card = AgentApprovalCard::new(sink.clone());
    approval_card.set_card(&ApprovalCard {
        session_id: b"sess-1".to_vec(),
        request_id: b"req-9".to_vec(),
        tool_call_id: b"call-7".to_vec(),
        name: b"Write".to_vec(),
        summary: b"Write lib/retry.ex".to_vec(),
        preview_kind: PreviewKind::Diff,
        preview_lines: vec![b"+  def after_ms(n), do: n".to_vec()],
        access_lines: Vec::new(),
        rule_text: Vec::new(),
        actions: vec![
            ApprovalAction {
                key: b"y".to_vec(),
                label: b"Allow once".to_vec(),
                decision: AgentApprovalDecision::Approve,
            },
            ApprovalAction {
                key: b"n".to_vec(),
                label: b"Deny".to_vec(),
                decision: AgentApprovalDecision::Reject,
            },
        ],
        key_hint_keys: Vec::new(),
        key_hint_action: Vec::new(),
        status: 0,
    });

    let tasks_drawer = TasksDrawer::new(sink.clone());

    let bg = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(12)
        .hexpand(true)
        .vexpand(true)
        .css_classes(["minga-surface"])
        .build();
    bg.append(&approval_card.widget());
    bg.append(&tasks_drawer.widget());

    let overlay = gtk::Overlay::builder().hexpand(true).vexpand(true).build();
    overlay.set_child(Some(&bg));
    overlay.add_overlay(&act_menu.widget());

    let window = gtk::Window::builder()
        .default_width(820)
        .default_height(620)
        .child(&overlay)
        .build();
    window.present();
    settle(&window);

    let mut model = Model::new();
    let mut chrome = Chrome::default();
    let mut seq = 1u32;
    apply_frame(
        &mut model,
        &mut chrome,
        seq,
        0,
        vec![
            Command::GuiTheme(GuiTheme {
                slots: theme_slots(1),
            }),
            full_window(&text_window(1, 1, StoreMode::Windowed, &["alpha beta"])),
            Command::GuiTextPresentation(GuiTextPresentation {
                window_id: 1,
                presentation_id: 12,
            }),
        ],
    );

    // 1. Target check (AC 5 & 9): right-click ApprovalCard -> emits ActMenuTarget::Approval.
    sent.borrow_mut().clear();
    let card_right_click =
        find_gesture_click(&approval_card.widget(), 3).expect("approval card has secondary click");
    card_right_click.emit_by_name::<()>("pressed", &[&1i32, &24.0f64, &16.0f64]);
    assert_eq!(
        sent.borrow().as_slice(),
        &[Outbound::GuiAction(GuiAction::ActMenuTarget(
            ActMenuTarget::Approval {
                session_id: b"sess-1".to_vec(),
                request_id: b"req-9".to_vec(),
                tool_call_id: b"call-7".to_vec(),
            }
        ))]
    );

    // 2. Target check (AC 5): right-click TasksDrawer row -> emits ActMenuTarget::TasksRow.
    let drawer_cmd = GuiTasksDrawer {
        visible: 1,
        focused: 1,
        name: b"*minga-tasks*".to_vec(),
        title: b"Agents".to_vec(),
        rows: vec![TasksDrawerRow {
            id: b"task-42".to_vec(),
            state: 2,
            title: b"Fix retry timing".to_vec(),
            words: b"Needs you".to_vec(),
            age: b"1m".to_vec(),
            approval_offer: 55,
            actions: vec![TasksDrawerHint {
                key: b"y".to_vec(),
                label: b"Allow once".to_vec(),
            }],
            ..TasksDrawerRow::default()
        }],
        ..GuiTasksDrawer::default()
    };
    seq += 1;
    apply_frame(
        &mut model,
        &mut chrome,
        seq,
        seq - 1,
        vec![Command::GuiTasksDrawer(drawer_cmd)],
    );
    tasks_drawer.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    settle(&window);
    sent.borrow_mut().clear();
    let task_row_widget = find_descendant(&tasks_drawer.widget(), &|w: &gtk::Box| {
        w.has_css_class("minga-tasks-row-wrap")
    })
    .expect("tasks drawer row rendered");
    let row_right_click =
        find_gesture_click(&task_row_widget, 3).expect("tasks row has secondary click");
    row_right_click.emit_by_name::<()>("released", &[&1i32, &12.0f64, &12.0f64]);
    assert_eq!(
        sent.borrow().as_slice(),
        &[Outbound::GuiAction(GuiAction::ActMenuTarget(
            ActMenuTarget::TasksRow {
                row_id: b"task-42".to_vec(),
                approval_offer: 55,
            }
        ))]
    );

    // 3. Target check (AC 5): editor text right-click translates to EditorTextEvent with button::RIGHT.
    let source = ModelSource::new(
        model.committed().window(1).expect("window 1 committed"),
        chrome.window(1),
    );
    let editor_intents = translate(
        &PointerEvent::Press {
            cell: PointerCell {
                row: 0,
                col: 3,
                area: PointerArea::Text,
            },
            button: gdk::BUTTON_SECONDARY,
            n_press: 1,
            modifiers: gdk::ModifierType::empty(),
        },
        &source,
        PaneOrigin::default(),
        &mut ScrollRemainder::default(),
    );
    match editor_intents.as_slice() {
        [PointerIntent::Text(ev)] => {
            assert_eq!(ev.button, button::RIGHT);
            assert_eq!(ev.event_type, event::PRESS);
            assert_eq!(ev.presentation_id, 12);
        }
        other => panic!("expected EditorTextEvent for right-click on text, got {other:?}"),
    }

    // 4. Present the bound approval ActMenu after right-clicking ApprovalCard (AC 9) -> click item -> PointerBound.
    seq += 1;
    apply_frame(
        &mut model,
        &mut chrome,
        seq,
        seq - 1,
        vec![Command::GuiActMenu(approval_bound_menu())],
    );
    act_menu.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    settle(&window);
    assert!(act_menu.is_open());
    assert!(act_menu.request_visible(88));

    // Verify accessibility roles, labels, descriptions, and selected state with GTK_A11Y=test (AC 7).
    let panel = act_menu.panel_widget();
    assert_eq!(panel.accessible_role(), gtk::AccessibleRole::Menu);
    let mut headings = Vec::new();
    collect_descendants(&panel, &mut headings);
    let heading_labels: Vec<String> = headings
        .iter()
        .filter(|w: &&gtk::Label| w.accessible_role() == gtk::AccessibleRole::Heading)
        .map(|w| w.text().to_string())
        .collect();
    assert!(
        heading_labels
            .iter()
            .any(|t| t.contains("Needs you") && t.contains("Tool approval")),
        "expected title heading in {heading_labels:?}"
    );
    assert!(heading_labels.contains(&"This tool".to_string()));

    let mut menu_items: Vec<gtk::Button> = Vec::new();
    collect_descendants(&panel, &mut menu_items);
    let menu_items: Vec<gtk::Button> = menu_items
        .into_iter()
        .filter(|b| b.accessible_role() == gtk::AccessibleRole::MenuItem)
        .collect();
    assert_eq!(menu_items.len(), 4);
    assert_eq!(
        panel.at_context().accessible_role(),
        gtk::AccessibleRole::Menu
    );
    assert_eq!(
        menu_items[0].at_context().accessible_role(),
        gtk::AccessibleRole::MenuItem
    );
    let allow_lbl = find_descendant(&menu_items[0], &|l: &gtk::Label| l.text() == "Allow once");
    assert!(allow_lbl.is_some());
    assert!(menu_items[0].has_css_class("minga-act-selected"));
    assert!(!menu_items[1].has_css_class("minga-act-selected"));

    // Click item 3 ("This turn") -> sends PointerBound { offer_id: 88, action_id: 3, target_visible: true },
    // and surface holds NO local selection (button 0 stays selected until BEAM updates).
    sent.borrow_mut().clear();
    menu_items[2].emit_clicked();
    assert_eq!(
        sent.borrow().as_slice(),
        &[Outbound::GuiAction(GuiAction::ActMenuAction(
            ActMenuAction::PointerBound {
                offer_id: 88,
                action_id: 3,
                target_visible: true,
            }
        ))]
    );
    assert!(menu_items[0].has_css_class("minga-act-selected"));
    assert!(!menu_items[2].has_css_class("minga-act-selected"));

    // Key press and filter text on bound menu (AC 4).
    sent.borrow_mut().clear();
    assert!(act_menu.send_filter_text("tur"));
    assert_eq!(
        sent.borrow().as_slice(),
        &[Outbound::GuiAction(GuiAction::ActMenuAction(
            ActMenuAction::FilterText {
                offer_id: 88,
                text: b"tur".to_vec(),
            }
        ))]
    );
    // Test IME composition -> FilterText through keys::commit & Ime.
    let im = gtk::IMMulticontext::new();
    let ime_commits = Rc::new(RefCell::new(Vec::new()));
    let ime_log = Rc::clone(&ime_commits);
    let _ime = Ime::connect(
        &im,
        || CommitOwner::ActMenuBound { offer_id: 88 },
        |_| {},
        move |c| ime_log.borrow_mut().push(c),
    );
    assert_eq!(
        keys::commit("y", false, CommitOwner::ActMenuBound { offer_id: 88 }),
        Commit::Keys(vec!['y'])
    );
    assert_eq!(
        keys::commit("é", true, CommitOwner::ActMenuBound { offer_id: 88 }),
        Commit::ActMenuFilter {
            offer_id: 88,
            text: "é".into()
        }
    );

    // Driving key controller directly on host sends ActMenuAction::Key for bound menu.
    sent.borrow_mut().clear();
    let host_key_ctrl = {
        let controllers = act_menu.widget().observe_controllers();
        let mut found = None;
        for idx in 0..controllers.n_items() {
            if let Some(c) = controllers
                .item(idx)
                .and_then(|o| o.downcast::<gtk::EventControllerKey>().ok())
            {
                found = Some(c);
                break;
            }
        }
        found.expect("ActMenu host has EventControllerKey")
    };
    let handled: bool = host_key_ctrl.emit_by_name(
        "key-pressed",
        &[&gdk::Key::y.into_glib(), &0u32, &gdk::ModifierType::empty()],
    );
    assert!(handled);
    assert_eq!(
        sent.borrow().as_slice(),
        &[Outbound::GuiAction(GuiAction::ActMenuAction(
            ActMenuAction::Key {
                offer_id: 88,
                codepoint: 'y',
                modifiers: 0,
                target_visible: true,
            }
        ))]
    );

    // 5. Unbound menu (AC 1, 2, 4): Minga's change with lead + rows + direct hints + filter + scrim + unbound keys.
    seq += 1;
    apply_frame(
        &mut model,
        &mut chrome,
        seq,
        seq - 1,
        vec![Command::GuiActMenu(minga_change_menu())],
    );
    act_menu.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    settle(&window);
    assert!(panel.has_css_class("minga-act-role-minga"));
    let bounds_grid = act_menu.panel_bounds().expect("panel laid out");
    assert_eq!(bounds_grid.0, 40 + 12 * 9);
    assert_eq!(bounds_grid.1, 20 + (4 + 1) * 18 + 4);
    assert_eq!(bounds_grid.2, 420);

    // Render Frappe Minga's change PNG.
    let frappe_minga_png = render_png(&window, &overlay.clone().upcast::<gtk::Widget>(), 820, 620);
    maybe_save(
        capture_dir.as_deref(),
        "act_menu_frappe_minga.png",
        &frappe_minga_png,
    );

    // Click row 3 ("Show diff"), filter button, and scrim.
    let mut all_btns = Vec::new();
    collect_descendants(&act_menu.widget(), &mut all_btns);
    let show_diff_btn = all_btns
        .iter()
        .find(|b: &&gtk::Button| {
            find_descendant(*b, &|l: &gtk::Label| l.text() == "Show diff").is_some()
        })
        .expect("Show diff button")
        .clone();
    let filter_btn = all_btns
        .iter()
        .find(|b: &&gtk::Button| b.has_css_class("minga-act-filter"))
        .expect("filter button")
        .clone();

    sent.borrow_mut().clear();
    show_diff_btn.emit_clicked();
    filter_btn.emit_clicked();
    let scrim = act_menu
        .widget()
        .first_child()
        .expect("scrim is first child of host");
    let scrim_click = find_gesture_click(&scrim, 1).expect("scrim has click");
    scrim_click.emit_by_name::<()>("released", &[&1i32, &4.0f64, &4.0f64]);
    let handled_unbound: bool = host_key_ctrl.emit_by_name(
        "key-pressed",
        &[&gdk::Key::j.into_glib(), &0u32, &gdk::ModifierType::empty()],
    );
    assert!(handled_unbound);
    assert_eq!(
        sent.borrow().as_slice(),
        &[
            Outbound::GuiAction(GuiAction::ActMenuAction(ActMenuAction::Pointer {
                offer_id: 77,
                action_id: 3,
            })),
            Outbound::GuiAction(GuiAction::ActMenuAction(ActMenuAction::Pointer {
                offer_id: 77,
                action_id: u16::MAX,
            })),
            Outbound::GuiAction(GuiAction::ActMenuAction(ActMenuAction::Pointer {
                offer_id: 77,
                action_id: 0,
            })),
            Outbound::KeyPress(minga_wire::outbound::KeyPress {
                codepoint: 'j',
                modifiers: 0,
                seq: 1,
                offer: None,
            }),
        ]
    );

    // BEAM updates selection -> surface redraws selection following BEAM.
    let mut updated_sel = minga_change_menu();
    updated_sel.selected = 4;
    updated_sel.query = b"op".to_vec();
    seq += 1;
    apply_frame(
        &mut model,
        &mut chrome,
        seq,
        seq - 1,
        vec![Command::GuiActMenu(updated_sel)],
    );
    act_menu.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    settle(&window);
    let open_agent_btn = find_descendant(&panel, &|b: &gtk::Button| {
        b.accessible_role() == gtk::AccessibleRole::MenuItem
            && find_descendant(b, &|l: &gtk::Label| l.text() == "Open agent").is_some()
    })
    .expect("Open agent button");
    assert!(open_agent_btn.has_css_class("minga-act-selected"));
    let filter_lbl = find_descendant(&panel, &|b: &gtk::Button| {
        b.has_css_class("minga-act-filter-active")
    });
    assert!(filter_lbl.is_some());

    // 6. Edge clamping (AC 2): Grid anchor near bottom-right clamps inside 8 px inset and flips above anchor.
    let mut edge_menu = minga_change_menu();
    edge_menu.anchor_row = 31;
    edge_menu.anchor_column = 82;
    seq += 1;
    apply_frame(
        &mut model,
        &mut chrome,
        seq,
        seq - 1,
        vec![Command::GuiActMenu(edge_menu)],
    );
    act_menu.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    settle(&window);
    let edge_bounds = act_menu.panel_bounds().expect("edge panel laid out");
    assert!(edge_bounds.0 >= 8);
    assert!(edge_bounds.0 + edge_bounds.2 <= 820 - 8);
    assert!(edge_bounds.1 >= 8);
    assert!(edge_bounds.1 + edge_bounds.3 <= 620 - 8);
    assert!(
        edge_bounds.1 + edge_bounds.3 < 20 + 31 * 18,
        "panel near bottom edge must flip above anchor: {edge_bounds:?}"
    );

    // 7. All states drawn (AC 3): no actions, filter with no matches, disabled item, and list longer than window.
    // 7a. No actions.
    let no_actions = GuiActMenu {
        visible: 1,
        offer_id: 95,
        role: 0,
        bound_keys: 0,
        anchor_row: 0xFFFF,
        anchor_column: 0xFFFF,
        selected: 0,
        title: b"Empty target".to_vec(),
        query: Vec::new(),
        lead: Vec::new(),
        rows: Vec::new(),
    };
    seq += 1;
    apply_frame(
        &mut model,
        &mut chrome,
        seq,
        seq - 1,
        vec![Command::GuiActMenu(no_actions)],
    );
    act_menu.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    settle(&window);
    assert!(find_descendant(&panel, &|l: &gtk::Label| l.text() == "No actions").is_some());
    let empty_png = render_png(&window, &overlay.clone().upcast::<gtk::Widget>(), 820, 620);

    // 7b. Filter with no matches.
    let no_match = GuiActMenu {
        visible: 1,
        offer_id: 96,
        role: 0,
        bound_keys: 0,
        anchor_row: 0xFFFF,
        anchor_column: 0xFFFF,
        selected: 0,
        title: "Minga\u{2019}s change".as_bytes().to_vec(),
        query: b"zzz".to_vec(),
        lead: Vec::new(),
        rows: Vec::new(),
    };
    seq += 1;
    apply_frame(
        &mut model,
        &mut chrome,
        seq,
        seq - 1,
        vec![Command::GuiActMenu(no_match)],
    );
    act_menu.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    settle(&window);
    assert!(find_descendant(&panel, &|l: &gtk::Label| l.text() == "No matching actions").is_some());
    let no_match_png = render_png(&window, &overlay.clone().upcast::<gtk::Widget>(), 820, 620);
    assert_ne!(empty_png, no_match_png);
    maybe_save(
        capture_dir.as_deref(),
        "act_menu_no_match.png",
        &no_match_png,
    );

    // 7c. Disabled item (id == 0): insensitive and emits nothing when clicked.
    let disabled_menu = GuiActMenu {
        visible: 1,
        offer_id: 97,
        role: 0,
        bound_keys: 0,
        anchor_row: 0xFFFF,
        anchor_column: 0xFFFF,
        selected: 1,
        title: b"retry.ex".to_vec(),
        query: Vec::new(),
        lead: vec![row(1, "↩", "Open", "↩", "", "This file", false)],
        rows: vec![row(
            0,
            "b",
            "Blame this line",
            "",
            "Repository has no git history",
            "This file",
            false,
        )],
    };
    seq += 1;
    apply_frame(
        &mut model,
        &mut chrome,
        seq,
        seq - 1,
        vec![Command::GuiActMenu(disabled_menu)],
    );
    act_menu.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    settle(&window);
    let disabled_btn = find_descendant(&panel, &|b: &gtk::Button| {
        b.accessible_role() == gtk::AccessibleRole::MenuItem
            && find_descendant(b, &|l: &gtk::Label| l.text() == "Blame this line").is_some()
    })
    .expect("disabled row button");
    assert!(!disabled_btn.is_sensitive());
    sent.borrow_mut().clear();
    disabled_btn.emit_clicked();
    assert!(sent.borrow().is_empty());
    let disabled_png = render_png(&window, &overlay.clone().upcast::<gtk::Widget>(), 820, 620);
    maybe_save(
        capture_dir.as_deref(),
        "act_menu_disabled.png",
        &disabled_png,
    );

    // 7d. List longer than window + bound_keys clipped title check (`target_visible == false` when window short).
    let long_rows: Vec<ActMenuRow> = (1..=25)
        .map(|i| {
            row(
                i,
                "a",
                &format!("Action item {i}"),
                "",
                "Consequence detail line",
                if i <= 12 { "Group One" } else { "Group Two" },
                false,
            )
        })
        .collect();
    let long_menu = GuiActMenu {
        visible: 1,
        offer_id: 98,
        role: 1,
        bound_keys: 1,
        anchor_row: 0xFFFF,
        anchor_column: 0xFFFF,
        selected: 24,
        title: "Needs you \u{00b7} Tool approval".as_bytes().to_vec(),
        query: Vec::new(),
        lead: Vec::new(),
        rows: long_rows,
    };
    let short_overlay = gtk::Overlay::builder().hexpand(true).vexpand(true).build();
    let short_bg = gtk::Box::builder()
        .hexpand(true)
        .vexpand(true)
        .css_classes(["minga-surface"])
        .build();
    short_overlay.set_child(Some(&short_bg));
    let short_menu = ActMenu::new(sink.clone());
    short_overlay.add_overlay(&short_menu.widget());
    let short_win = gtk::Window::builder()
        .default_width(520)
        .default_height(260)
        .child(&short_overlay)
        .build();
    short_win.present();
    settle(&short_win);
    seq += 1;
    apply_frame(
        &mut model,
        &mut chrome,
        seq,
        seq - 1,
        vec![Command::GuiActMenu(long_menu)],
    );
    short_menu.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    settle(&short_win);
    let long_bounds = short_menu.panel_bounds().expect("long panel laid out");
    assert!(
        long_bounds.3 <= 260 - 16,
        "long list must stay clamped inside 260 px window: {long_bounds:?}"
    );
    let long_panel = short_menu.panel_widget();
    let scrolled = find_descendant(&long_panel, &|_: &gtk::ScrolledWindow| true)
        .expect("long list uses ScrolledWindow");
    assert!(scrolled.vadjustment().upper() > scrolled.vadjustment().page_size());
    assert!(
        scrolled.vadjustment().value() > 0.0,
        "selected row 24 must scroll into view: value={}",
        scrolled.vadjustment().value()
    );
    let long_png = render_png(
        &short_win,
        &short_overlay.clone().upcast::<gtk::Widget>(),
        520,
        260,
    );
    maybe_save(
        capture_dir.as_deref(),
        "act_menu_long_scroll.png",
        &long_png,
    );

    // Clipped bound_keys title in a very short window (`max_label_height` exceeded) -> target_visible == false.
    let clipped_title =
        "Needs you: approve running a very long command with many arguments ".repeat(6);
    let clipped_menu = GuiActMenu {
        visible: 1,
        offer_id: 99,
        role: 1,
        bound_keys: 1,
        anchor_row: 0xFFFF,
        anchor_column: 0xFFFF,
        selected: 1,
        title: clipped_title.into_bytes(),
        query: Vec::new(),
        lead: vec![row(1, "y", "Allow once", "y", "", "This request", false)],
        rows: Vec::new(),
    };
    short_win.set_default_size(440, 120);
    short_win.set_size_request(440, 120);
    seq += 1;
    apply_frame(
        &mut model,
        &mut chrome,
        seq,
        seq - 1,
        vec![Command::GuiActMenu(clipped_menu)],
    );
    short_menu.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    settle(&short_win);
    assert!(!short_menu.request_visible(99));
    let clipped_btn = find_descendant(&long_panel, &|b: &gtk::Button| {
        b.accessible_role() == gtk::AccessibleRole::MenuItem
    })
    .expect("clipped menu decision button");
    sent.borrow_mut().clear();
    clipped_btn.emit_clicked();
    assert_eq!(
        sent.borrow().as_slice(),
        &[Outbound::GuiAction(GuiAction::ActMenuAction(
            ActMenuAction::PointerBound {
                offer_id: 99,
                action_id: 1,
                target_visible: false,
            }
        ))]
    );
    short_win.close();

    // 8. Instant appearance/dismissal & Reduce Motion (AC 6).
    let settings = gtk::Settings::default().expect("GTK settings");
    settings.set_gtk_enable_animations(false);
    seq += 1;
    apply_frame(
        &mut model,
        &mut chrome,
        seq,
        seq - 1,
        vec![Command::GuiActMenu(GuiActMenu {
            visible: 0,
            ..GuiActMenu::default()
        })],
    );
    act_menu.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    assert!(!act_menu.is_open());
    settings.set_gtk_enable_animations(true);

    // 9. All 3 bundled themes + :backdrop focus-lost render (AC 8).
    seq += 1;
    apply_frame(
        &mut model,
        &mut chrome,
        seq,
        seq - 1,
        vec![Command::GuiActMenu(diagnostic_failure_menu())],
    );
    act_menu.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    settle(&window);
    let frappe_diag_png = render_png(&window, &overlay.clone().upcast::<gtk::Widget>(), 820, 620);
    assert_ne!(frappe_minga_png, frappe_diag_png);
    maybe_save(
        capture_dir.as_deref(),
        "act_menu_frappe_failure.png",
        &frappe_diag_png,
    );

    // Catppuccin Latte
    let latte = themes
        .iter()
        .find(|t| t.id == "catppuccin_latte")
        .expect("catppuccin_latte exists");
    stylesheet.set_roles(&latte.roles);
    seq += 1;
    apply_frame(
        &mut model,
        &mut chrome,
        seq,
        seq - 1,
        vec![Command::GuiActMenu(minga_change_menu())],
    );
    act_menu.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    let latte_png = render_png(&window, &overlay.clone().upcast::<gtk::Widget>(), 820, 620);
    assert_ne!(frappe_minga_png, latte_png);
    maybe_save(capture_dir.as_deref(), "act_menu_latte.png", &latte_png);

    // Astrodark
    let astro = themes
        .iter()
        .find(|t| t.id == "astrodark")
        .expect("astrodark exists");
    stylesheet.set_roles(&astro.roles);
    let astro_png = render_png(&window, &overlay.clone().upcast::<gtk::Widget>(), 820, 620);
    assert_ne!(frappe_minga_png, astro_png);
    assert_ne!(latte_png, astro_png);
    maybe_save(capture_dir.as_deref(), "act_menu_astrodark.png", &astro_png);

    // Backdrop (unfocused window)
    let unfocused = gtk::Window::builder()
        .default_width(820)
        .default_height(620)
        .build();
    let active_snapshot = render_png(&window, &overlay.clone().upcast::<gtk::Widget>(), 820, 620);
    unfocused.present();
    settle(&unfocused);
    // Simulate backdrop on the panel tree (GTK propagates GTK_STATE_FLAG_BACKDROP on unfocused windows).
    set_backdrop_recursive(&panel, true);
    let backdrop_png = render_png(&window, &overlay.clone().upcast::<gtk::Widget>(), 820, 620);
    assert_ne!(active_snapshot, backdrop_png);
    maybe_save(
        capture_dir.as_deref(),
        "act_menu_backdrop.png",
        &backdrop_png,
    );
    set_backdrop_recursive(&panel, false);
    unfocused.close();

    // Asymmetric 2-button decision bar: when only one button has detail, both stay multi-line
    // with bottom shortcuts so GTK matches macOS ActMenuOverlay.swift.
    let asymmetric_menu = GuiActMenu {
        visible: 1,
        offer_id: 909,
        role: 1,
        anchor_row: 0xFFFF,
        anchor_column: 0xFFFF,
        selected: 1,
        title: b"Asymmetric decisions".to_vec(),
        query: Vec::new(),
        lead: vec![
            ActMenuRow {
                id: 1,
                key: b"y".to_vec(),
                label: b"Keep".to_vec(),
                hint: b"SPC a y".to_vec(),
                detail: b"Accept 1 line".to_vec(),
                section: Vec::new(),
                destructive: 0,
            },
            ActMenuRow {
                id: 2,
                key: b"n".to_vec(),
                label: b"Reject".to_vec(),
                hint: b"SPC a d".to_vec(),
                detail: Vec::new(),
                section: Vec::new(),
                destructive: 1,
            },
        ],
        rows: Vec::new(),
        bound_keys: 0,
    };
    seq += 1;
    apply_frame(
        &mut model,
        &mut chrome,
        seq,
        seq - 1,
        vec![Command::GuiActMenu(asymmetric_menu)],
    );
    act_menu.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    settle(&window);
    let mut decisions = Vec::new();
    collect_by_class(&panel, "minga-act-decision", &mut decisions);
    assert_eq!(decisions.len(), 2);
    for (idx, btn) in decisions.iter().enumerate() {
        assert!(
            !btn.has_css_class("minga-act-decision-compact"),
            "asymmetric decision {idx} must not be marked compact"
        );
        let content = btn
            .first_child()
            .expect("decision button has vertical content box");
        let top = content
            .first_child()
            .expect("content box starts with top row");
        let mut top_shortcuts = Vec::new();
        collect_by_class(&top, "minga-act-shortcut", &mut top_shortcuts);
        assert!(
            top_shortcuts.is_empty(),
            "asymmetric decision {idx} must place its shortcut in the bottom row, not inline"
        );
        let mut all_shortcuts = Vec::new();
        collect_by_class(&content, "minga-act-shortcut", &mut all_shortcuts);
        assert_eq!(
            all_shortcuts.len(),
            1,
            "asymmetric decision {idx} must show one bottom shortcut label"
        );
        let mut details = Vec::new();
        collect_by_class(&content, "minga-act-detail", &mut details);
        assert_eq!(
            details.len(),
            usize::from(idx == 0),
            "only the descriptive decision should render a detail label"
        );
    }

    window.close();
}

fn collect_by_class(root: &gtk::Widget, class_name: &str, out: &mut Vec<gtk::Widget>) {
    if root.has_css_class(class_name) {
        out.push(root.clone());
    }
    let mut child = root.first_child();
    while let Some(widget) = child {
        collect_by_class(&widget, class_name, out);
        child = widget.next_sibling();
    }
}
