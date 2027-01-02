//! Renders and exercises `AgentApprovalCard` and `AgentQuestionCard` inside a real GTK4 window on a private Xvfb server with Cairo.
//!
//! Covers diff approval card, shell command approval card, approval cards with non-zero status and empty actions across all protocol statuses, tool cards across all protocol tool statuses, single-choice recommended question card (with `"Recommended"` pill glued to final word and hanging indent), multi-select 4-step question card with checkboxes and typed answer (growing up to 6 lines then scrolling inside itself), `:backdrop` focus-lost styling, and all 3 bundled themes (`catppuccin_frappe`, `catppuccin_latte`, `astrodark`).
//!
//! When `MINGA_CAPTURE_DIR` is set, writes PNG renders of every state for visual inspection.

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
use minga_gtk::shell::composition::Ime;
use minga_gtk::shell::intents::IntentSink;
use minga_gtk::shell::keys::{self, Commit, KeyRoute};
use minga_gtk::style::{Stylesheet, bundled_themes};
use minga_gtk::surface::agent::AgentSurface;
use minga_gtk::surface::agent::tool_card::{ToolParts, render_tool_card};
use minga_gtk::surface::agent_approval_card::AgentApprovalCard;
use minga_gtk::surface::agent_question_card::{AgentQuestionCard, action_id};
use minga_gtk::surface::{Presented, Surface, SurfaceKind};
use minga_model::design_tokens::{ColorRole, SpineState};
use minga_model::{Frame, FrameEnd, Model};
use minga_reference::build::theme_slots;
use minga_reference::frame::Frame as ReferenceFrame;
use minga_wire::Command;
use minga_wire::generated::enums::AgentApprovalDecision;
use minga_wire::generated::messages::{
    GuiAgentChatConversationTitle, GuiAgentChatHeader, GuiFocusOwner,
};
use minga_wire::hand::agent_conversation::{
    ApprovalAction, ApprovalCard, AutoApproval, MessageBody, PreviewKind, ToolCallFooter,
    ToolCallHeader, ToolStatus, Transcript, TranscriptMessage, TranscriptUpdate,
};
use minga_wire::hand::gui_agent_chat::{
    AgentChatSection, ChatLifecycle, GuiAgentChat, LifecycleKind, LifecycleRemedy, QuestionCard,
    QuestionOption, QuestionStep as WireStep,
};
use minga_wire::hand::gui_theme::GuiTheme;
use minga_wire::outbound::{
    ApprovalDecision, GuiAction, KeyPress, Outbound, QuestionActionId, QuestionIndex, QuestionStep,
};

const CHILD: &str = "MINGA_APPROVAL_QUESTION_CHILD";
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
        "agent_approvals_questions test failed:\n{}",
        String::from_utf8_lossy(&output.stderr)
    );
    println!("test agent_approvals_questions ... ok");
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

fn assert_footer_submit_matches_hints(
    question: &AgentQuestionCard,
    context: &str,
    expect_wrap: bool,
    require_single_row: bool,
) {
    let root = question.widget();
    let submit_btn: gtk::Button = find_descendant(&root, |b: &gtk::Button| {
        b.css_classes().iter().any(|c| c == "minga-question-submit")
    })
    .expect("Submit button exists");
    let mut buttons: Vec<gtk::Button> = Vec::new();
    collect_descendants(&root, &mut buttons);
    let hint_btns: Vec<gtk::Button> = buttons
        .into_iter()
        .filter(|b| b.is_visible() && b.css_classes().iter().any(|c| c == "minga-question-hint"))
        .collect();
    assert!(
        !hint_btns.is_empty(),
        "{context}: expected visible sibling hint buttons"
    );
    let submit_bounds = submit_btn.compute_bounds(&root).expect("submit bounds");
    let submit_h = submit_bounds.height();
    assert!(
        submit_h > 0.0,
        "{context}: Submit button border-box must be allocated (got {submit_bounds:?})"
    );
    let mut min_hint_y = f32::INFINITY;
    let mut max_hint_y = f32::NEG_INFINITY;
    for hint_btn in &hint_btns {
        let hint_bounds = hint_btn.compute_bounds(&root).expect("hint bounds");
        let hint_h = hint_bounds.height();
        assert!(
            (submit_h - hint_h).abs() <= 0.5,
            "{context}: Submit border-box height ({submit_h}px) must match sibling hint border-box height ({hint_h}px): submit={submit_bounds:?}, hint={hint_bounds:?}"
        );
        min_hint_y = min_hint_y.min(hint_bounds.y());
        max_hint_y = max_hint_y.max(hint_bounds.y());
    }
    if expect_wrap {
        assert!(
            max_hint_y - min_hint_y >= submit_h,
            "{context}: expected wrapped footer hints (min_y={min_hint_y}, max_y={max_hint_y}, submit_h={submit_h})"
        );
    } else if require_single_row {
        assert!(
            max_hint_y - min_hint_y <= 1.0,
            "{context}: expected all hints on a single row (min_y={min_hint_y}, max_y={max_hint_y}, submit_h={submit_h})"
        );
        let submit_center_y = submit_bounds.y() + submit_bounds.height() / 2.0;
        for hint_btn in &hint_btns {
            let hint_bounds = hint_btn.compute_bounds(&root).expect("hint bounds");
            let hint_center_y = hint_bounds.y() + hint_bounds.height() / 2.0;
            assert!(
                (submit_center_y - hint_center_y).abs() <= 1.0,
                "{context}: single-row Submit and hint vertical centers must align: submit={submit_bounds:?}, hint={hint_bounds:?}"
            );
        }
    }
}

fn diff_approval_card(status: u8) -> ApprovalCard {
    ApprovalCard {
        status,
        name: b"edit_file".to_vec(),
        summary: b"Allow this edit to lib/minga/retry.ex?".to_vec(),
        tool_call_id: b"call-edit-1".to_vec(),
        session_id: b"sess-1".to_vec(),
        request_id: b"req-1".to_vec(),
        preview_kind: PreviewKind::Diff,
        preview_lines: vec![
            b"--- a/lib/minga/retry.ex".to_vec(),
            b"+++ b/lib/minga/retry.ex".to_vec(),
            b"@@ -12,4 +12,4 @@".to_vec(),
            b"   def delay(attempt) do".to_vec(),
            b"-    attempt * 100".to_vec(),
            b"+    min(100 * Integer.pow(2, attempt), 30_000)".to_vec(),
            b"   end".to_vec(),
        ],
        access_lines: vec![b"Write lib/minga/retry.ex".to_vec()],
        rule_text: Vec::new(),
        actions: vec![
            ApprovalAction {
                key: b"y".to_vec(),
                decision: AgentApprovalDecision::Approve,
                label: b"Allow once".to_vec(),
            },
            ApprovalAction {
                key: b"t".to_vec(),
                decision: AgentApprovalDecision::ApproveTurn,
                label: b"This turn".to_vec(),
            },
            ApprovalAction {
                key: b"a".to_vec(),
                decision: AgentApprovalDecision::ApproveSession,
                label: b"This session".to_vec(),
            },
            ApprovalAction {
                key: b"n".to_vec(),
                decision: AgentApprovalDecision::Reject,
                label: b"Deny".to_vec(),
            },
        ],
        key_hint_keys: Vec::new(),
        key_hint_action: Vec::new(),
    }
}

fn shell_approval_card() -> ApprovalCard {
    ApprovalCard {
        status: 0,
        name: b"shell".to_vec(),
        summary: b"Run `gh pr view 5580 --comments`?".to_vec(),
        tool_call_id: b"call-shell-2".to_vec(),
        session_id: b"sess-2".to_vec(),
        request_id: b"req-2".to_vec(),
        preview_kind: PreviewKind::Command,
        preview_lines: vec![b"$ gh pr view 5580 --comments --json title,body,comments".to_vec()],
        access_lines: vec![
            b"Network access".to_vec(),
            b"Why: read review comments on the open pull request".to_vec(),
        ],
        rule_text: b"`gh pr view` with network".to_vec(),
        actions: vec![
            ApprovalAction {
                key: b"y".to_vec(),
                decision: AgentApprovalDecision::Approve,
                label: b"Allow once".to_vec(),
            },
            ApprovalAction {
                key: b"l".to_vec(),
                decision: AgentApprovalDecision::ApproveRuleSession,
                label: b"Trust `gh pr view` with network for this session".to_vec(),
            },
            ApprovalAction {
                key: b"a".to_vec(),
                decision: AgentApprovalDecision::ApproveRuleProject,
                label: b"Always for this project".to_vec(),
            },
            ApprovalAction {
                key: b"n".to_vec(),
                decision: AgentApprovalDecision::Reject,
                label: b"Deny".to_vec(),
            },
        ],
        key_hint_keys: b"esc esc".to_vec(),
        key_hint_action: b"answer with keys".to_vec(),
    }
}

fn single_choice_recommended_question() -> QuestionCard {
    QuestionCard {
        offer: 101,
        focused: true,
        step: 0,
        steps: vec![WireStep {
            header: b"Reset time".to_vec(),
            answered: false,
        }],
        prompt: b"When the plan limit is reached, how should the modeline say when it resets? The provider sends both a reset timestamp and a retry-after window, and they can disagree by a few minutes.".to_vec(),
        multi_select: false,
        options: vec![
            QuestionOption {
                label: b"Show the clock time from the provider's reset field".to_vec(),
                description: b"\"Resets 14:30\", from the provider's reset timestamp in your time zone. It stays right if you leave Minga open, and it is the time the provider enforces.".to_vec(),
                recommended: true,
                checked: false,
            },
            QuestionOption {
                label: b"Countdown".to_vec(),
                description: b"\"Resets in 40 min\". Uses retry-after and updates every minute, so the modeline changes while you work.".to_vec(),
                recommended: false,
                checked: false,
            },
            QuestionOption {
                label: b"Both, clock first".to_vec(),
                description: b"\"Resets 14:30 \xc2\xb7 40 min\". The most precise, but the segment is wider and drops sooner in a narrow window.".to_vec(),
                recommended: false,
                checked: false,
            },
        ],
        highlight: 0,
        typed: Vec::new(),
        editing: false,
        cursor: 0,
        submit_label: Vec::new(),
        queue_note: Vec::new(),
    }
}

fn multi_select_4step_question(typed: &str, editing: bool) -> QuestionCard {
    QuestionCard {
        offer: 202,
        focused: true,
        step: 1,
        steps: vec![
            WireStep {
                header: b"Reset time".to_vec(),
                answered: true,
            },
            WireStep {
                header: b"Where".to_vec(),
                answered: false,
            },
            WireStep {
                header: b"Retry".to_vec(),
                answered: false,
            },
            WireStep {
                header: b"Tests".to_vec(),
                answered: false,
            },
        ],
        prompt: b"Where else should the limit show, besides the modeline? Choose any.".to_vec(),
        multi_select: true,
        options: vec![
            QuestionOption {
                label: b"Agents drawer row".to_vec(),
                description: b"\"Waiting \xc2\xb7 plan limit, resets 14:30\" on the waiting agent's row, where you already look for why an agent stopped.".to_vec(),
                recommended: true,
                checked: true,
            },
            QuestionOption {
                label: b"Desktop notification".to_vec(),
                description: b"Only while Minga is in the background and an agent was waiting on the limit.".to_vec(),
                recommended: true,
                checked: true,
            },
            QuestionOption {
                label: b"Agent view".to_vec(),
                description: b"A one-line notice under the last step, with Retry once the limit resets.".to_vec(),
                recommended: false,
                checked: false,
            },
        ],
        highlight: if editing { 3 } else { 0 },
        typed: typed.as_bytes().to_vec(),
        editing,
        cursor: typed.chars().count() as u16,
        submit_label: b"Submit \xc2\xb7 1 of 4 answered".to_vec(),
        queue_note: Vec::new(),
    }
}

fn child() {
    gtk::init().expect("GTK starts");
    let display = gdk::Display::default().expect("default display");
    let settings = gtk::Settings::default().expect("settings");
    settings.set_gtk_enable_animations(false);

    // Only the 3 bundled themes: astrodark, catppuccin_frappe, catppuccin_latte.
    let themes = bundled_themes().expect("bundled themes load");
    let theme_ids: Vec<&str> = themes.iter().map(|t| t.id.as_str()).collect();
    assert_eq!(
        theme_ids,
        ["astrodark", "catppuccin_frappe", "catppuccin_latte"]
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

    let approval = AgentApprovalCard::new(sink.clone());
    let question = AgentQuestionCard::new(sink.clone());

    let root = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(12)
        .margin_top(12)
        .margin_bottom(12)
        .margin_start(16)
        .margin_end(16)
        .css_classes(["minga-surface"])
        .build();
    approval.widget().set_valign(gtk::Align::Start);
    root.append(&approval.widget());
    root.append(&question.widget());

    let window = gtk::Window::new();
    window.set_decorated(false);
    window.set_default_size(560, 380);
    window.set_child(Some(&root));
    window.present();
    settle(&window);

    // ── 1. Diff approval card + click decision + theme comparisons ──────────────────────────
    approval.set_card(&diff_approval_card(0));
    question.set_question(None, None);

    let mut approval_btns: Vec<gtk::Button> = Vec::new();
    collect_descendants(&approval.widget(), &mut approval_btns);
    assert_eq!(approval_btns.len(), 4);
    assert!(
        approval_btns[0]
            .css_classes()
            .iter()
            .any(|c| c == "minga-approval-btn-primary"),
        "Allow once must be primary first"
    );
    assert!(
        approval_btns[3]
            .css_classes()
            .iter()
            .any(|c| c == "minga-approval-btn-deny"),
        "Deny must be set apart last"
    );
    approval_btns[0].emit_clicked();
    approval_btns[3].emit_clicked();
    assert_eq!(
        sent.borrow().as_slice(),
        &[
            Outbound::GuiAction(GuiAction::AgentToolApproval {
                session_id: b"sess-1".to_vec(),
                request_id: b"req-1".to_vec(),
                tool_call_id: b"call-edit-1".to_vec(),
                decision: ApprovalDecision::Approve,
            }),
            Outbound::GuiAction(GuiAction::AgentToolApproval {
                session_id: b"sess-1".to_vec(),
                request_id: b"req-1".to_vec(),
                tool_call_id: b"call-edit-1".to_vec(),
                decision: ApprovalDecision::Reject,
            }),
        ]
    );
    sent.borrow_mut().clear();

    let diff_frappe = render_png(&window, root.upcast_ref(), 560, 380);
    maybe_save(
        capture_dir.as_deref(),
        "approval-diff-frappe.png",
        &diff_frappe,
    );

    sheet.set_roles(&latte.roles);
    let diff_latte = render_png(&window, root.upcast_ref(), 560, 380);
    assert_ne!(diff_frappe, diff_latte);
    maybe_save(
        capture_dir.as_deref(),
        "approval-diff-latte.png",
        &diff_latte,
    );

    sheet.set_roles(&astrodark.roles);
    let diff_astro = render_png(&window, root.upcast_ref(), 560, 380);
    assert_ne!(diff_frappe, diff_astro);
    maybe_save(
        capture_dir.as_deref(),
        "approval-diff-astrodark.png",
        &diff_astro,
    );

    // ── 2. Shell command approval card (with key hint & rule trust) ─────────────────────────
    sheet.set_roles(&frappe.roles);
    window.set_default_size(560, 340);
    approval.set_card(&shell_approval_card());
    let mut shell_btns: Vec<gtk::Button> = Vec::new();
    collect_descendants(&approval.widget(), &mut shell_btns);
    assert_eq!(shell_btns.len(), 4);
    let primary_lbl: gtk::Label =
        find_descendant(&shell_btns[0].clone().upcast(), |l: &gtk::Label| {
            l.has_css_class("minga-approval-pill-label")
        })
        .expect("primary pill label exists");
    assert_eq!(primary_lbl.text(), "Allow once");
    assert!(
        find_descendant(&shell_btns[0].clone().upcast(), |l: &gtk::Label| {
            l.has_css_class("minga-approval-pill-key")
                || l.has_css_class("minga-approval-pill-key-primary")
        })
        .is_none(),
        "controls omit trailing key badge when composer hint is present"
    );
    shell_btns[1].emit_clicked();
    assert_eq!(
        sent.borrow().as_slice(),
        &[Outbound::GuiAction(GuiAction::AgentToolApproval {
            session_id: b"sess-2".to_vec(),
            request_id: b"req-2".to_vec(),
            tool_call_id: b"call-shell-2".to_vec(),
            decision: ApprovalDecision::ApproveRuleSession,
        })]
    );
    sent.borrow_mut().clear();

    let shell_png = render_png(&window, root.upcast_ref(), 560, 340);
    maybe_save(
        capture_dir.as_deref(),
        "approval-shell-frappe.png",
        &shell_png,
    );

    // ── 3. Approval card parity with macOS across all protocol statuses & empty actions ─────
    // macOS ignores `status`; AgentApprovalCard.swift always draws
    // `.needsYou` mark/chrome, draws controls iff `!offer.actions.isEmpty`, draws keyHint iff non-nil,
    // never shows `name`, and never invents "Approved" / "Denied" / "Answered" badges.
    window.set_default_size(560, 380);
    let mut non_zero_shell = shell_approval_card();
    non_zero_shell.status = 3;
    approval.set_card(&non_zero_shell);
    let mut non_zero_shell_btns: Vec<gtk::Button> = Vec::new();
    collect_descendants(&approval.widget(), &mut non_zero_shell_btns);
    assert_eq!(
        non_zero_shell_btns.len(),
        4,
        "non-zero status must still draw all BEAM-sent actions"
    );
    let hint_box: gtk::Box = find_descendant(&approval.widget(), |b: &gtk::Box| {
        b.has_css_class("minga-approval-hint")
    })
    .expect("non-zero status must still draw BEAM-sent key hint container");
    assert_eq!(
        hint_box.accessible_role(),
        gtk::AccessibleRole::Group,
        "approval hint container must expose Group role for its combined accessible name"
    );
    let keycaps_box = hint_box
        .first_child()
        .and_then(|w| w.downcast::<gtk::Box>().ok())
        .expect("hint container must start with the keycaps box");
    assert_eq!(
        keycaps_box.accessible_role(),
        gtk::AccessibleRole::Presentation,
        "keycaps wrapper must be Presentation so screen readers announce only the combined hint"
    );
    let mut hint_keycaps: Vec<gtk::Label> = Vec::new();
    collect_descendants(&approval.widget(), &mut hint_keycaps);
    let keycap_labels: Vec<gtk::Label> = hint_keycaps
        .iter()
        .filter(|l| l.has_css_class("minga-approval-hint-key"))
        .cloned()
        .collect();
    assert_eq!(
        keycap_labels
            .iter()
            .map(|l| l.text().to_string())
            .collect::<Vec<_>>(),
        vec!["esc".to_string(), "esc".to_string()],
        "non-zero status must still draw BEAM-sent key hint as individual plain monospaced glyphs"
    );
    for label in &keycap_labels {
        assert_eq!(
            label.accessible_role(),
            gtk::AccessibleRole::Presentation,
            "keycap label must be Presentation so screen readers do not repeat individual tokens"
        );
    }
    let action_label: gtk::Label = hint_keycaps
        .into_iter()
        .find(|l| l.has_css_class("minga-approval-hint-action"))
        .expect("approval hint must draw action label");
    assert_eq!(
        action_label.accessible_role(),
        gtk::AccessibleRole::Presentation,
        "hint action label must be Presentation so screen readers announce only the combined hint"
    );

    let mut all_labels: Vec<gtk::Label> = Vec::new();
    for status in [1u8, 2, 3, 4, 5, 255] {
        let card = diff_approval_card(status);
        approval.set_card(&card);

        assert!(
            !approval.widget().has_css_class("minga-approval-resolved"),
            "status {status} must not apply .minga-approval-resolved"
        );

        let mut btns: Vec<gtk::Button> = Vec::new();
        collect_descendants(&approval.widget(), &mut btns);
        assert_eq!(
            btns.len(),
            4,
            "status {status} with actions must draw all 4 controls"
        );
        btns[0].emit_clicked();
        assert_eq!(
            sent.borrow().as_slice(),
            &[Outbound::GuiAction(GuiAction::AgentToolApproval {
                session_id: b"sess-1".to_vec(),
                request_id: b"req-1".to_vec(),
                tool_call_id: b"call-edit-1".to_vec(),
                decision: ApprovalDecision::Approve,
            })],
            "clicking control on status {status} card must send its BEAM decision"
        );
        sent.borrow_mut().clear();

        let mut dots: Vec<gtk::DrawingArea> = Vec::new();
        collect_descendants(&approval.widget(), &mut dots);
        assert!(
            dots[0].has_css_class("minga-role-needs_you"),
            "header state mark must stay in minga-role-needs_you for status {status}"
        );
        for forbidden in ["minga-role-done", "minga-role-failure", "minga-muted"] {
            assert!(
                !dots[0].has_css_class(forbidden),
                "header state mark must not use {forbidden} for status {status}"
            );
        }

        all_labels.clear();
        collect_descendants(&approval.widget(), &mut all_labels);
        for lbl in &all_labels {
            let text = lbl.text();
            assert!(
                !lbl.has_css_class("minga-approval-badge"),
                "no frontend status badge allowed (status {status})"
            );
            assert!(
                !matches!(text.as_str(), "Approved" | "Denied" | "Answered"),
                "frontend must never invent status word `{text}` (status {status})"
            );
            assert!(
                !text.contains("edit_file"),
                "raw tool name must never appear on card (`{text}`)"
            );
        }

        let status_png = render_png(&window, root.upcast_ref(), 560, 380);
        assert_eq!(
            status_png, diff_frappe,
            "approval card with status {status} and actions must render identically to status 0"
        );
    }

    // Card with no actions (`actions: vec![]`): draws headline, preview, access lines, no buttons, no badge.
    let mut no_actions_zero = diff_approval_card(0);
    no_actions_zero.actions.clear();
    approval.set_card(&no_actions_zero);
    let mut no_action_btns: Vec<gtk::Button> = Vec::new();
    collect_descendants(&approval.widget(), &mut no_action_btns);
    assert!(
        no_action_btns.is_empty(),
        "card with no actions must render zero buttons"
    );
    let summary_lbl = find_descendant(&approval.widget(), |l: &gtk::Label| {
        l.has_css_class("minga-approval-summary")
    })
    .expect("summary headline exists without actions");
    assert_eq!(summary_lbl.text(), "Allow this edit to lib/minga/retry.ex?");
    let no_actions_png = render_png(&window, root.upcast_ref(), 560, 380);
    maybe_save(
        capture_dir.as_deref(),
        "approval-no-actions-frappe.png",
        &no_actions_png,
    );

    for status in [1u8, 2, 3, 4, 5] {
        let mut no_actions = diff_approval_card(status);
        no_actions.actions.clear();
        approval.set_card(&no_actions);
        let mut btns: Vec<gtk::Button> = Vec::new();
        collect_descendants(&approval.widget(), &mut btns);
        assert!(btns.is_empty());
        assert!(
            find_descendant(&approval.widget(), |l: &gtk::Label| {
                l.has_css_class("minga-approval-badge")
                    || matches!(l.text().as_str(), "Approved" | "Denied" | "Answered")
            })
            .is_none(),
            "card with no actions and status {status} must not invent a status badge"
        );
        let png = render_png(&window, root.upcast_ref(), 560, 380);
        assert_eq!(
            png, no_actions_png,
            "card with no actions and status {status} must render identically to status 0"
        );
    }

    // Tool cards across all protocol ToolStatus values (0..=5) render BEAM step words & SpineState mark.
    let tool_cases = [
        (
            ToolStatus::Running,
            1u8,
            SpineState::Working,
            b"Running `mix test`".as_slice(),
        ),
        (
            ToolStatus::Complete,
            6u8,
            SpineState::Done,
            b"Ran `mix test`".as_slice(),
        ),
        (
            ToolStatus::Error,
            5u8,
            SpineState::Failed,
            b"Command failed".as_slice(),
        ),
        (
            ToolStatus::Denied,
            5u8,
            SpineState::Failed,
            b"You denied running `mix test`".as_slice(),
        ),
        (
            ToolStatus::Cancelled,
            4u8,
            SpineState::Stopped,
            b"Stopped while running `mix test`".as_slice(),
        ),
        (
            ToolStatus::ApprovalExpired,
            5u8,
            SpineState::Failed,
            b"Approval expired for running `mix test`".as_slice(),
        ),
    ];
    for (status, state_wire, expected_state, step_bytes) in tool_cases {
        let header = ToolCallHeader {
            status,
            error: false,
            collapsed: true,
            duration_ms: 0,
            name: b"shell".to_vec(),
            summary: Vec::new(),
            state: state_wire,
            step: step_bytes.to_vec(),
        };
        let footer = ToolCallFooter {
            auto_approved: AutoApproval::No,
            preview_kind: PreviewKind::Args,
            preview_lines: Vec::new(),
        };
        let parts = ToolParts {
            header: &header,
            result: None,
            result_lines: None,
            footer: &footer,
            retained_output_offer: None,
            folder_recovery: None,
            source: None,
        };
        let card_box = render_tool_card(42, &parts, true, &sink);
        let expected_role = format!("minga-role-{}", expected_state.token().role.id());
        let mark: gtk::DrawingArea =
            find_descendant(card_box.upcast_ref(), |d: &gtk::DrawingArea| {
                d.has_css_class(&expected_role)
            })
            .unwrap_or_else(|| {
                panic!("tool card for status {status:?} must draw state mark with {expected_role}")
            });
        assert!(mark.has_css_class(&expected_role));
        let mut labels: Vec<gtk::Label> = Vec::new();
        collect_descendants(card_box.upcast_ref(), &mut labels);
        let joined: String = labels
            .iter()
            .map(|l| l.text().to_string())
            .collect::<Vec<_>>()
            .join(" ");
        assert!(
            !matches!(joined.as_str(), "Approved" | "Denied" | "Answered"),
            "tool card must render BEAM sentence `{joined}`, never a numeric-status word"
        );
        let expected_step = std::str::from_utf8(step_bytes).unwrap();
        assert!(
            joined.contains("mix test") || joined == expected_step,
            "tool card must render BEAM step `{expected_step}`, got `{joined}`"
        );
    }

    // ── 4. Single-choice recommended question card ──────────────────────────────────────────
    approval.widget().set_visible(false);
    let single_q = single_choice_recommended_question();
    question.set_question(Some(&single_q), Some(&frappe.roles));

    // Narrow width check: Recommended pill stays glued to final word ("field") on the same baseline.
    window.set_default_size(400, 620);
    let q_single_png = render_png(&window, root.upcast_ref(), 400, 620);
    maybe_save(
        capture_dir.as_deref(),
        "question-single-recommended-frappe.png",
        &q_single_png,
    );

    let field_lbl: gtk::Label = find_descendant(&question.widget(), |l: &gtk::Label| {
        l.text() == "field" && l.css_classes().iter().any(|c| c == "minga-question-label")
    })
    .expect("final word label exists");
    let rec_pill: gtk::Label = find_descendant(&question.widget(), |l: &gtk::Label| {
        l.css_classes()
            .iter()
            .any(|c| c == "minga-question-recommended")
    })
    .expect("Recommended pill exists");
    assert_eq!(rec_pill.text(), "Recommended");
    let field_bounds = field_lbl
        .compute_bounds(&question.widget())
        .expect("field bounds");
    let pill_bounds = rec_pill
        .compute_bounds(&question.widget())
        .expect("pill bounds");
    assert!(
        (field_bounds.y() - pill_bounds.y()).abs() <= 4.0
            && pill_bounds.x() >= field_bounds.x() + field_bounds.width(),
        "Recommended pill must stay glued beside final word: field={field_bounds:?}, pill={pill_bounds:?}"
    );

    // Clicking option row 2 sends Choose(index: 1).
    let mut rows: Vec<gtk::Button> = Vec::new();
    collect_descendants(&question.widget(), &mut rows);
    let option_rows: Vec<&gtk::Button> = rows
        .iter()
        .filter(|b| b.css_classes().iter().any(|c| c == "minga-question-row"))
        .collect();
    assert_eq!(option_rows.len(), 4); // 3 options + 1 typed answer row
    option_rows[1].emit_clicked();
    assert_eq!(
        sent.borrow().as_slice(),
        &[Outbound::GuiAction(GuiAction::AgentQuestionAction {
            offer: 101,
            step: QuestionStep::new(0).unwrap(),
            action: QuestionActionId::new(action_id::CHOOSE).unwrap(),
            index: QuestionIndex::new(1).unwrap(),
        })]
    );
    sent.borrow_mut().clear();

    // ── 5. Multi-select 4-step question card with typed answer growing to 6 lines + scroll ──
    window.set_default_size(460, 720);
    let short_q = multi_select_4step_question("Use the same format as macOS", true);
    question.set_question(Some(&short_q), Some(&frappe.roles));
    settle(&window);
    let (line_h, one_line_h) = question.answer_view().measure_height_for_width(300);

    let six_lines = (1..=6)
        .map(|i| format!("Line {i} of typed answer"))
        .collect::<Vec<_>>()
        .join("\n");
    let twelve_lines = (1..=12)
        .map(|i| format!("Line {i} of typed answer"))
        .collect::<Vec<_>>()
        .join("\n");
    let six_q = multi_select_4step_question(&six_lines, true);
    question.set_question(Some(&six_q), Some(&frappe.roles));
    settle(&window);
    let (_, six_h) = question.answer_view().measure_height_for_width(300);

    let twelve_q = multi_select_4step_question(&twelve_lines, true);
    question.set_question(Some(&twelve_q), Some(&frappe.roles));
    settle(&window);
    let (_, twelve_h) = question.answer_view().measure_height_for_width(300);
    assert!(
        six_h >= line_h * 5 && six_h > one_line_h,
        "typed field must grow up to 6 lines (line_h={line_h}, one={one_line_h}, six={six_h})"
    );
    assert_eq!(
        six_h, twelve_h,
        "typed field must cap at 6 lines and scroll inside itself"
    );
    assert!(
        question.answer_view().scroll_offset() > 0.0,
        "12-line draft with caret at end must scroll internally"
    );

    // Clicking step 3 emits Step(index: 2); clicking Submit emits Submit.
    let step_btn = find_descendant(&question.widget(), |b: &gtk::Button| {
        b.css_classes().iter().any(|c| c == "minga-question-step")
            && find_descendant(b.upcast_ref(), |l: &gtk::Label| l.text() == "Retry").is_some()
    })
    .expect("Retry step button exists");
    step_btn.emit_clicked();
    let submit_btn: gtk::Button = find_descendant(&question.widget(), |b: &gtk::Button| {
        b.css_classes().iter().any(|c| c == "minga-question-submit")
    })
    .expect("Submit button exists");
    submit_btn.emit_clicked();
    assert_eq!(
        sent.borrow().as_slice(),
        &[
            Outbound::GuiAction(GuiAction::AgentQuestionAction {
                offer: 202,
                step: QuestionStep::new(1).unwrap(),
                action: QuestionActionId::new(action_id::STEP).unwrap(),
                index: QuestionIndex::new(2).unwrap(),
            }),
            Outbound::GuiAction(GuiAction::AgentQuestionAction {
                offer: 202,
                step: QuestionStep::new(1).unwrap(),
                action: QuestionActionId::new(action_id::SUBMIT).unwrap(),
                index: QuestionIndex::new(0).unwrap(),
            }),
        ]
    );
    sent.borrow_mut().clear();

    let multi_frappe = render_png(&window, root.upcast_ref(), 460, 720);
    assert_footer_submit_matches_hints(&question, "multi-4step-frappe-460", false, false);
    maybe_save(
        capture_dir.as_deref(),
        "question-multi-4step-frappe.png",
        &multi_frappe,
    );

    window.set_default_size(640, 720);
    let _ = render_png(&window, root.upcast_ref(), 640, 720);
    assert_footer_submit_matches_hints(&question, "multi-4step-frappe-640", false, true);

    window.set_default_size(280, 720);
    let multi_wrapped_frappe = render_png(&window, root.upcast_ref(), 280, 720);
    assert_footer_submit_matches_hints(&question, "multi-4step-frappe-280", true, false);
    maybe_save(
        capture_dir.as_deref(),
        "question-multi-4step-wrapped-frappe.png",
        &multi_wrapped_frappe,
    );
    window.set_default_size(460, 720);

    sheet.set_roles(&latte.roles);
    question.set_question(Some(&twelve_q), Some(&latte.roles));
    let multi_latte = render_png(&window, root.upcast_ref(), 460, 720);
    assert_ne!(multi_frappe, multi_latte);
    maybe_save(
        capture_dir.as_deref(),
        "question-multi-4step-latte.png",
        &multi_latte,
    );

    sheet.set_roles(&astrodark.roles);
    question.set_question(Some(&twelve_q), Some(&astrodark.roles));
    let multi_astro = render_png(&window, root.upcast_ref(), 460, 720);
    assert_ne!(multi_frappe, multi_astro);
    maybe_save(
        capture_dir.as_deref(),
        "question-multi-4step-astrodark.png",
        &multi_astro,
    );

    // ── 6. Backdrop state (both approval and question card) ─────────────────────────────────
    sheet.set_roles(&frappe.roles);
    approval.widget().set_visible(true);
    approval.set_card(&diff_approval_card(0));
    question.set_question(Some(&single_q), Some(&frappe.roles));

    window.set_default_size(560, 820);
    let combined_focus = render_png(&window, root.upcast_ref(), 560, 820);
    root.set_state_flags(gtk::StateFlags::BACKDROP, false);
    let combined_backdrop = render_png(&window, root.upcast_ref(), 560, 820);
    assert_ne!(
        combined_focus, combined_backdrop,
        ":backdrop must visually dim approval and question cards"
    );
    maybe_save(
        capture_dir.as_deref(),
        "cards-backdrop-frappe.png",
        &combined_backdrop,
    );
    root.unset_state_flags(gtk::StateFlags::BACKDROP);

    // ── 7. Overflowing question card scrolls highlighted row into view after allocation ─────
    approval.widget().set_visible(false);
    let mut overflow_q = QuestionCard {
        offer: 303,
        focused: true,
        step: 0,
        steps: vec![WireStep {
            header: b"Overflow".to_vec(),
            answered: false,
        }],
        prompt: b"Pick one of these seven options inside a short card:".to_vec(),
        multi_select: false,
        options: (1..=7)
            .map(|i| QuestionOption {
                label: format!("Option {i}").into_bytes(),
                description: format!("Full explanation for option {i} that wraps nicely.")
                    .into_bytes(),
                recommended: i == 1,
                checked: false,
            })
            .collect(),
        highlight: 0,
        typed: Vec::new(),
        editing: false,
        cursor: 0,
        submit_label: Vec::new(),
        queue_note: Vec::new(),
    };
    window.set_default_size(400, 280);
    question.set_question(Some(&overflow_q), Some(&frappe.roles));
    settle(&window);
    assert_eq!(question.body_vadjustment().value(), 0.0);

    overflow_q.highlight = 6;
    question.set_question(Some(&overflow_q), None);
    settle(&window);
    assert!(
        question.body_vadjustment().value() > 0.0,
        "moving highlight to bottom option in overflowing card must scroll after allocation, got {}",
        question.body_vadjustment().value()
    );

    overflow_q.highlight = 0;
    question.set_question(Some(&overflow_q), None);
    settle(&window);
    assert_eq!(
        question.body_vadjustment().value(),
        0.0,
        "moving highlight back to top option must scroll back to top"
    );

    window.destroy();

    // ── 8. Mounted AgentSurface approval hook + question_slot ──────────────────────────────
    let mounted_sent: Rc<RefCell<Vec<Outbound>>> = Rc::new(RefCell::new(Vec::new()));
    let mounted_sink = {
        let log = Rc::clone(&mounted_sent);
        IntentSink::new(move |msg| {
            log.borrow_mut().push(msg.clone());
            true
        })
    };
    sheet.set_roles(&frappe.roles);
    let surface = AgentSurface::new(SurfaceKind::AgentChat, mounted_sink.clone());
    surface.set_theme(frappe.roles.clone(), EditorTheme::from_roles(&frappe.roles));
    let chat_impl = surface.as_chat().expect("agent chat impl").clone();

    let mounted_window = gtk::Window::builder()
        .default_width(720)
        .default_height(780)
        .build();
    mounted_window.set_child(Some(&surface.widget()));
    mounted_window.present();
    settle(&mounted_window);

    let gdk_surface = mounted_window
        .surface()
        .expect("mapped window has a GDK surface");
    let mounted_display = WidgetExt::display(&mounted_window);
    let keyboard = mounted_display
        .default_seat()
        .and_then(|seat| seat.keyboard())
        .expect("Xvfb has a keyboard");
    let im = gtk::IMContextSimple::new();
    im.set_client_widget(Some(&mounted_window));
    im.focus_in();

    let model = Rc::new(RefCell::new(Model::new()));
    let chrome = Rc::new(RefCell::new(Chrome::default()));
    let ime_chrome = Rc::clone(&chrome);
    let ime_sink = mounted_sink.clone();
    let ime = Ime::connect(
        &im,
        move || ime_chrome.borrow().commit_owner(),
        |_| {},
        move |routed| {
            if let Some(Commit::Keys(chars)) = routed {
                for ch in chars {
                    ime_sink.key(ch, 0);
                }
            }
        },
    );
    let dispatch_key = |keyval: gdk::Key, state: gdk::ModifierType| {
        let code = mounted_display
            .map_keyval(keyval)
            .and_then(|keys| keys.first().map(|k| k.keycode()))
            .unwrap_or_else(|| panic!("US keymap has {keyval:?}"));
        let handled = ime.key_pressed_with(|ctx| {
            ctx.filter_key(true, &gdk_surface, &keyboard, 0, code, state, 0)
        });
        let _ = ime
            .context()
            .filter_key(false, &gdk_surface, &keyboard, 0, code, state, 0);
        if !handled
            && let KeyRoute::Key {
                codepoint,
                modifiers,
            } = keys::route(keyval, Some(keyval), state)
        {
            mounted_sink.key(codepoint, modifiers);
        }
    };

    let publish_chat = |model: &RefCell<Model>,
                        chrome: &RefCell<Chrome>,
                        seq: u32,
                        question: Option<QuestionCard>,
                        lifecycle: Option<ChatLifecycle>,
                        visible: bool| {
        let mut sections = vec![
            AgentChatSection::Header(GuiAgentChatHeader {
                visible: u8::from(visible),
                status: if question.is_some() { 6 } else { 0 },
            }),
            AgentChatSection::ConversationTitle(GuiAgentChatConversationTitle {
                title: b"Approval + Question Integration".to_vec(),
            }),
        ];
        if let Some(q) = question {
            sections.push(AgentChatSection::PendingQuestion(q));
        }
        if let Some(lc) = lifecycle {
            sections.push(AgentChatSection::Lifecycle(lc));
        }
        let frappe_theme_cmd = {
            let mut by_slot: std::collections::HashMap<u8, (u8, u8, u8)> = ColorRole::ALL
                .iter()
                .map(|r| {
                    let c = frappe.roles.get(*r);
                    (r.slot(), (c.0, c.1, c.2))
                })
                .collect();
            let s = frappe.roles.get(ColorRole::Surface);
            let t = frappe.roles.get(ColorRole::Text);
            let f = frappe.roles.get(ColorRole::Focus);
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
        };
        let rf = ReferenceFrame::committed(
            1,
            seq,
            0,
            vec![
                frappe_theme_cmd,
                Command::GuiFocusOwner(GuiFocusOwner {
                    surface: 2,
                    ..GuiFocusOwner::default()
                }),
                Command::GuiAgentChat(GuiAgentChat { sections }),
                Command::GuiAgentTranscript(Transcript {
                    epoch: 1,
                    truncated: false,
                    update: TranscriptUpdate::FullReplace,
                    messages: vec![TranscriptMessage {
                        id: 10,
                        body: MessageBody::ApprovalToolCall(diff_approval_card(0)),
                    }],
                }),
            ],
        );
        let minga_reference::FrameEnd::Commit(commit) = rf.end() else {
            unreachable!()
        };
        let frame = Frame {
            begin: rf.begin(),
            commands: rf.commands(),
            end: FrameEnd::Commit(commit),
        };
        let (status, staged) = model
            .borrow_mut()
            .apply_staged(&frame, |next, f| chrome.borrow().stage(next, f));
        assert!(matches!(status, Some(minga_model::Status::Applied(_))));
        *chrome.borrow_mut() = staged.expect("frame staged").chrome;
        let model_ref = model.borrow();
        let chrome_ref = chrome.borrow();
        surface.present(Presented {
            committed: model_ref.committed(),
            chrome: &chrome_ref,
        });
    };

    publish_chat(&model, &chrome, 1, Some(single_q.clone()), None, true);
    // Keys pressed immediately upon presenting the question card reach the outbound queue with zero local delay.
    assert!(chat_impl.question_slot().is_visible());
    let empty_mods = gdk::ModifierType::empty();
    dispatch_key(gdk::Key::_1, empty_mods);
    dispatch_key(gdk::Key::n, empty_mods);
    dispatch_key(gdk::Key::space, empty_mods);
    dispatch_key(gdk::Key::Return, empty_mods);
    dispatch_key(gdk::Key::Return, gdk::ModifierType::SUPER_MASK);
    let immediate_keys: Vec<(char, u8)> = mounted_sent
        .borrow()
        .iter()
        .map(|msg| match msg {
            Outbound::KeyPress(KeyPress {
                codepoint,
                modifiers,
                ..
            }) => (*codepoint, *modifiers),
            other => panic!("expected immediate KeyPress, got {other:?}"),
        })
        .collect();
    assert_eq!(
        immediate_keys,
        vec![('1', 0), ('n', 0), (' ', 0), ('\r', 0), ('\r', 0x08)],
        "question card keys must reach the outbound queue immediately upon presentation"
    );
    mounted_sent.borrow_mut().clear();

    let mounted_png = render_png(&mounted_window, &surface.widget(), 720, 780);
    maybe_save(
        capture_dir.as_deref(),
        "mounted-agent-surface-frappe.png",
        &mounted_png,
    );

    assert!(chat_impl.question_slot().is_visible());
    assert!(chat_impl.question_slot().is_sensitive());
    assert!(
        find_descendant(
            chat_impl.transcript_view().list_box().upcast_ref(),
            |b: &gtk::Box| { b.css_classes().iter().any(|c| c == "minga-approval-card") }
        )
        .is_some(),
        "mounted AgentSurface must render AgentApprovalCard via transcript hook"
    );
    assert!(
        find_descendant(
            chat_impl.transcript_view().list_box().upcast_ref(),
            |b: &gtk::Box| {
                b.css_classes()
                    .iter()
                    .any(|c| c == "minga-agent-approval-fallback")
            }
        )
        .is_none(),
        "mounted AgentSurface must replace the fallback approval card"
    );
    let mounted_approve: gtk::Button = find_descendant(
        chat_impl.transcript_view().list_box().upcast_ref(),
        |b: &gtk::Button| {
            b.css_classes()
                .iter()
                .any(|c| c == "minga-approval-btn-primary")
        },
    )
    .expect("mounted approval primary button");
    assert!(mounted_approve.is_sensitive());
    mounted_approve.emit_clicked();
    assert!(matches!(
        mounted_sent.borrow().as_slice(),
        [Outbound::GuiAction(GuiAction::AgentToolApproval {
            decision: ApprovalDecision::Approve,
            ..
        })]
    ));
    mounted_sent.borrow_mut().clear();

    // Lifecycle disables interactive actions on both transcript approval card and question_slot.
    publish_chat(
        &model,
        &chrome,
        2,
        Some(single_q),
        Some(ChatLifecycle {
            kind: LifecycleKind::Failed,
            reason: b"Connection lost.".to_vec(),
            remedy: LifecycleRemedy::None,
            action_label: Vec::new(),
            key_hint: Vec::new(),
            headline: b"Agent paused".to_vec(),
            note: Vec::new(),
        }),
        true,
    );
    settle(&mounted_window);
    assert!(!chat_impl.question_slot().is_sensitive());
    let disabled_approve: gtk::Button = find_descendant(
        chat_impl.transcript_view().list_box().upcast_ref(),
        |b: &gtk::Button| {
            b.css_classes()
                .iter()
                .any(|c| c == "minga-approval-btn-primary")
        },
    )
    .expect("mounted approval primary button during lifecycle");
    assert!(!disabled_approve.is_sensitive());

    // Closing chat hides question_slot and clears the question card.
    publish_chat(&model, &chrome, 3, None, None, false);
    settle(&mounted_window);
    assert!(!chat_impl.question_slot().is_visible());

    mounted_window.destroy();

    // Direct AgentApprovalCard check: edit_filename + proposed diff counts beside question.
    let edit_win = gtk::Window::new();
    edit_win.set_decorated(false);
    edit_win.set_default_size(640, 260);
    let edit_card_view = AgentApprovalCard::new(IntentSink::new(|_| true));
    let edit_approval = ApprovalCard {
        status: 0,
        name: b"edit_file".to_vec(),
        summary: b"Apply edit?".to_vec(),
        tool_call_id: b"tc-meta-1".to_vec(),
        session_id: b"sess-meta".to_vec(),
        request_id: b"req-meta".to_vec(),
        preview_kind: PreviewKind::Diff,
        preview_lines: vec![
            b"-before".to_vec(),
            b"+after one".to_vec(),
            b"+after two".to_vec(),
        ],
        access_lines: Vec::new(),
        rule_text: Vec::new(),
        actions: vec![
            ApprovalAction {
                key: b"y".to_vec(),
                decision: AgentApprovalDecision::Approve,
                label: b"Allow once".to_vec(),
            },
            ApprovalAction {
                key: b"n".to_vec(),
                decision: AgentApprovalDecision::Reject,
                label: b"Deny".to_vec(),
            },
        ],
        key_hint_keys: Vec::new(),
        key_hint_action: Vec::new(),
    };
    let edit_details = minga_wire::generated::messages::AgentTranscriptEntryDetails {
        id: 1,
        has_diff: 1,
        lines_added: 2,
        lines_removed: 1,
        edit_filename: b"rust/minga-gtk/src/surface/agent/tool_card.rs".to_vec(),
        ..Default::default()
    };
    edit_card_view.set_card_with_details(&edit_approval, Some(&edit_details), true);
    let edit_root = edit_card_view.widget();
    edit_win.set_child(Some(&edit_root));
    edit_win.present();
    settle(&edit_win);
    assert!(
        find_descendant(&edit_root, |l: &gtk::Label| {
            l.has_css_class("minga-approval-edit-filename")
                && l.text() == "rust/minga-gtk/src/surface/agent/tool_card.rs"
        })
        .is_some(),
        "edit approval card must display edit_filename"
    );
    assert!(
        find_descendant(&edit_root, |l: &gtk::Label| {
            l.has_css_class("minga-agent-diff-added") && l.text() == "+2"
        })
        .is_some()
    );
    assert!(
        find_descendant(&edit_root, |l: &gtk::Label| {
            l.has_css_class("minga-agent-diff-removed") && l.text() == "\u{2212}1"
        })
        .is_some()
    );
    edit_win.destroy();
}
